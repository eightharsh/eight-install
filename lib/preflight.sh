# shellcheck shell=bash
# What must hold before anything is asked or changed.

efivar() {  # efivar NAME-GUID: the variable's last byte, or nothing
    od -An -t u1 "/sys/firmware/efi/efivars/$1" 2>/dev/null | awk '{ print $NF }' || true
}

preflight() {
    ((EUID == 0)) || fail 'Run this as root from the Arch live ISO.'
    [[ $(uname -m) == x86_64 ]] || fail 'Only x86-64 is supported.'
    [[ -d /sys/firmware/efi/efivars ]] ||
        fail 'Boot the ISO in UEFI mode; this script installs systemd-boot.'
    # systemd-boot's x64 build cannot start from 32-bit UEFI (some tablets).
    [[ $(cat /sys/firmware/efi/fw_platform_size 2>/dev/null) == 64 ]] ||
        fail 'This firmware is 32-bit UEFI; systemd-boot needs 64-bit UEFI.'
    [[ -d /run/archiso ]] || fail 'This is not the Arch live ISO; refusing to erase disks here.'

    # Secure Boot: its variables exist only where the firmware supports it.
    # Enforcing with the vendor's keys, nothing this installer signs would
    # start; in setup mode, eight's own keys can be enrolled.
    local secure_boot setup_mode
    secure_boot=$(efivar SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c)
    setup_mode=$(efivar SetupMode-8be4df61-93ca-11d2-aa0d-00e098032b8c)
    sb_supported=0 sb_setup_mode=0
    [[ -n $secure_boot ]] && sb_supported=1
    [[ $setup_mode == 1 ]] && sb_setup_mode=1
    if [[ $secure_boot == 1 && $setup_mode != 1 ]]; then
        fail 'Secure Boot is on with the vendor keys. Turn it off in the firmware settings (or reset to setup mode), then rerun.'
    fi

    local tool
    for tool in pacstrap arch-chroot genfstab sgdisk wipefs partprobe cryptsetup systemd-cryptenroll \
        mkfs.btrfs mkfs.fat bootctl reflector jq lsblk nft python3 ssh-keygen; do
        command -v "$tool" >/dev/null || fail "Missing $tool on this ISO."
    done

    # Nothing of ours may already exist: an earlier run cleans up after itself,
    # and anything else under these names belongs to the user.
    if mountpoint -q "$target"; then fail "$target is mounted; unmount it or reboot the ISO."; fi
    if [[ -e /dev/mapper/$mapper ]]; then fail "/dev/mapper/$mapper is open; close it or reboot the ISO."; fi
    mkdir -p "$target"

    curl -fsS --max-time 10 -o /dev/null https://archlinux.org ||
        fail 'No network. Connect first (iwctl for Wi-Fi), then rerun.'
    timedatectl set-ntp true >>"$log" 2>&1 || true
    iso_services_settled
    console_font
}

# The ISO initializes pacman's keyring and ranks mirrors in the background
# after boot. Using pacman before the keyring is ready fails, and a late
# reflector run would replace the mirror list chosen here, so both are
# waited for (reflector at most two minutes, then stopped).
iso_services_settled() {
    local state i
    for i in $(seq 120); do
        state=$(systemctl show -P ActiveState pacman-init.service 2>/dev/null || true)
        [[ $state == activating ]] || break
        ((i == 1)) && printf '  %s\n' 'Waiting for the ISO to set up the package keyring...' >/dev/tty
        sleep 1
    done
    for i in $(seq 120); do
        state=$(systemctl show -P ActiveState reflector.service 2>/dev/null || true)
        [[ $state == activating ]] || return 0
        ((i == 1)) && printf '  %s\n' 'Waiting for the ISO to finish ranking mirrors...' >/dev/tty
        sleep 1
    done
    run systemctl stop reflector.service || true
}

# A large console font on high-resolution screens, for the ISO now and for
# the installed system.
console_font() {
    local size width=0
    size=$(cat /sys/class/graphics/fb0/virtual_size 2>/dev/null || true)
    if [[ $size =~ ^([0-9]+), ]]; then width=${BASH_REMATCH[1]}; fi
    if ((width >= 2560)); then
        font=ter-132b
        setfont "$font" 2>/dev/null || true
    else
        font=
    fi
}
