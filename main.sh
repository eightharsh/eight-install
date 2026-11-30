#!/usr/bin/env bash
# eight-install: Arch Linux, installed the eight way.
#
# Run it from the Arch live ISO, booted in UEFI mode, with a network:
#   bash <(curl -fsSL https://raw.githubusercontent.com/eightharsh/eight-install/main/install.sh)
#
# It erases one disk and installs a system that is safe, bootable,
# recoverable and maintainable on its own: GPT with a 2 GiB EFI partition,
# LUKS2 (Argon2id) with a recovery key, Btrfs subvolumes @ @home @log @pkg
# @snapshots, unified kernel images under systemd-boot (optionally signed for
# Secure Boot), a firewall, key-only SSH, a balanced or hardened security
# profile, chrony with NTS, systemd-networkd with resolved, zram, reflector,
# and snapper with eight-rollback. The desktop comes later from eight's
# desktop installer.
#
# This file is the entry point; lib/ holds the parts and build.sh bundles
# them into install.sh. The screens use gum
# (https://github.com/charmbracelet/gum), installed on the ISO at the start;
# the layout takes after Omarchy's installer. Adapted from easy-arch by
# classy-giraffe (Apache License 2.0); see NOTICE.
set -Eeuo pipefail

# BEGIN SOURCES (build.sh replaces this block with the parts themselves)
eight_root=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
for part in common ui preflight disk encryption filesystem packages network security boot recovery accounts verify prompts; do
    # shellcheck source=/dev/null
    source "$eight_root/lib/$part.sh"
done
eight_asset() { cat "$eight_root/$1"; }
# END SOURCES

steps=(
    'Fastest mirrors and signing keys'
    'Disk, encryption and recovery key'
    'Btrfs subvolumes'
    'Base system'
    'Language, network and pacman'
    'Firewall, security profile, time and swap'
    'Unified kernel images and boot loader'
    'Accounts'
    'Snapshots and rollback'
    'Verifying the installed system'
    'Finishing'
)

# The recovery key, right after it is made: written down and confirmed before
# the install goes on.
# in_progress is read by the terminal-resize trap in lib/ui.sh.
# shellcheck disable=SC2034
show_recovery_key() {
    in_progress=0
    printf '\e[?25h' >/dev/tty
    while :; do
        screen 'Recovery key'
        explain 'If the disk passphrase is ever forgotten, this key unlocks the disk at the same prompt. Write it on paper, dashes included, and keep it away from the computer. It is not saved anywhere and is not shown again.'
        box "$c_warn" '' "$bold$c_text$recovery_key$reset" ''
        blank
        say 'Type its first group to confirm you wrote it down.'
        blank
        [[ $(ask 'the first eight letters') == "${recovery_key%%-*}" ]] && break
        notice='That is not the first group; check what you wrote down.'
    done
    forget recovery_key
    in_progress=1
    progress_draw
}

finish() {
    # Last, because arch-chroot needs the ISO's resolv.conf until here.
    ln -sf ../run/systemd/resolve/stub-resolv.conf "$target/etc/resolv.conf"
    cp "$log" "$target/var/log/eight-install.log"
    chmod 600 "$target/var/log/eight-install.log"
    sync
    run umount -R "$target"
    we_mounted=0
    run cryptsetup close "$mapper"
    we_opened=0
}

# in_progress is read by the terminal-resize trap in lib/ui.sh.
# shellcheck disable=SC2034
done_screen() {
    in_progress=0
    printf '\e[?25h' >/dev/tty
    screen 'Installed and verified'
    show_verification
    blank
    say "${bold}Next${reset}"
    say "1  Remove the USB stick and reboot: ${c_focus}reboot${reset}"
    say "2  Enter the disk passphrase, then log in as $username."
    if ((wifi)); then say "   ${c_muted}Wi-Fi not joined on the ISO: iwctl station wlan0 connect NAME${reset}"; fi
    say '3  Back up the LUKS header to a USB stick (it must live off this disk):'
    say "   ${c_muted}sudo cryptsetup luksHeaderBackup /dev/disk/by-uuid/$luks_uuid \\${reset}"
    say "   ${c_muted}    --header-backup-file /run/media/$username/USB/$hostname-luks-header.img${reset}"
    if ((secure_boot && !sb_enroll)); then
        say "4  Secure Boot: put the firmware in setup mode, boot, run ${c_focus}sudo sbctl enroll-keys -m${reset}, then turn Secure Boot on."
    fi
    if ((ssh_later)); then
        say "   ${c_muted}SSH is off until a key is added: eight-ssh add-key https://github.com/NAME.keys (or a .pub file),${reset}"
        say "   ${c_muted}then sudo eight-ssh on. The first connection must show${reset}"
        say "   ${c_focus}$ssh_host_fp${reset}"
    elif ((ssh)); then
        say "   ${c_muted}SSH: the first connection asks you to trust this computer; it must show${reset}"
        say "   ${c_focus}$ssh_host_fp${reset}"
    fi
    say "$( ((secure_boot && !sb_enroll)) && echo 5 || echo 4)  Get eight's desktop and run its installer:"
    say "   ${c_muted}git clone https://github.com/eightharsh/eight-desktop ~/eight && ~/eight/setup${reset}"
    say "${c_muted}Undo a bad update: eight-rollback list, then eight-rollback NUMBER. SSH later: eight-ssh.${reset}"
    blank
}

main() {
    trap on_exit EXIT
    preflight
    ui_setup
    ask_everything
    progress_start
    task 0 mirrors_and_keyring
    task 1 disk_and_encryption
    show_recovery_key
    task 2 make_btrfs
    task 3 install_base
    task 4 language_and_network
    task 5 security_and_upkeep
    task 6 boot
    task 7 accounts
    task 8 configure_snapshots
    task 9 verify_install
    baseline_snapshot >>"$log" 2>&1
    task 10 finish
    done_screen
}

main "$@"
