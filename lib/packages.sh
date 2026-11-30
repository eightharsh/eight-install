# shellcheck shell=bash
# Mirrors, the signing keys, and the base system.

# Mirrors by quality, from anywhere: HTTPS, fully synced within the last hour,
# the best 50 by the mirror status score, then the 10 fastest from here.
# reflector writes to a scratch file, used only if it lists at least one
# server; otherwise the ISO's list stays. pacstrap copies the list into the
# new system, and reflector's timer there keeps the same rules.
mirrors_and_keyring() {
    local list=/run/eight-install/mirrorlist count
    info 'Choosing the fastest well-kept HTTPS mirrors (about a minute).'
    if run reflector --protocol https --completion-percent 100 --delay 1 \
        --score 50 --fastest 10 --sort rate --download-timeout 5 --save "$list"; then
        count=$(grep -c '^Server' "$list" || true)
        if ((count > 0)); then
            install -m 644 "$list" /etc/pacman.d/mirrorlist
            done_ "Mirrors: $count chosen."
        else
            warn "reflector found no mirror matching the rules; keeping the ISO's list."
        fi
    else
        warn "reflector failed; keeping the ISO's mirror list."
    fi
    grep -q '^Server' /etc/pacman.d/mirrorlist || fail 'No package mirror is configured.'
    # An older ISO may not know the newest packagers' keys.
    info 'Updating the package signing keys.'
    run pacman -Sy --noconfirm --needed archlinux-keyring
}

# Wi-Fi hardware: a wireless PHY the kernel knows, or a PCI network
# controller of the wireless class (0x0280) whose driver did not load.
wifi_hardware() {
    compgen -G '/sys/class/ieee80211/*' >/dev/null && return 0
    grep -qsx '0x0280..' /sys/bus/pci/devices/*/class
}

# Only what the system needs to boot, connect, stay secure and be
# maintained, plus git and python for eight's desktop installer.
base_packages() {
    packages=(base linux-firmware "${kernels[@]}" btrfs-progs sudo nano man-db git python openssh
        chrony nftables reflector pacman-contrib zram-generator kernel-modules-hook snapper snap-pac
        systemd-ukify)
    if grep -q GenuineIntel /proc/cpuinfo; then packages+=(intel-ucode); fi
    if grep -q AuthenticAMD /proc/cpuinfo; then packages+=(amd-ucode); fi
    if wifi_hardware; then wifi=1; packages+=(iwd); else wifi=0; fi
    if [[ -n $font ]]; then packages+=(terminus-font); fi
    if ((secure_boot)); then packages+=(sbctl); fi
    case $(systemd-detect-virt 2>/dev/null || true) in
        kvm|qemu) packages+=(qemu-guest-agent); guest_units=(qemu-guest-agent.service) ;;
        oracle) packages+=(virtualbox-guest-utils-nox); guest_units=(vboxservice.service) ;;
        vmware) packages+=(open-vm-tools); guest_units=(vmtoolsd.service) ;;
        *) guest_units=() ;;
    esac
}

install_base() {
    base_packages
    info "Installing the base system: ${packages[*]}"
    info 'This takes a few minutes.'
    run pacstrap -K "$target" "${packages[@]}"
    write_fstab
    done_ 'Base system installed.'
}

# Host name, language, time zone, console, and pacman's options.
configure_base() {
    printf '%s\n' "$hostname" >"$target/etc/hostname"
    printf '%s\n' '127.0.0.1   localhost' '::1         localhost' "127.0.1.1   $hostname" >"$target/etc/hosts"
    sed -i "s/^#\\(${locale//./\\.} \\)/\\1/" "$target/etc/locale.gen"
    if [[ $locale != en_US.UTF-8 ]]; then sed -i 's/^#\(en_US\.UTF-8 \)/\1/' "$target/etc/locale.gen"; fi
    printf 'LANG=%s\n' "$locale" >"$target/etc/locale.conf"
    printf 'KEYMAP=%s\n' "$keymap" >"$target/etc/vconsole.conf"
    if [[ -n $font ]]; then printf 'FONT=%s\n' "$font" >>"$target/etc/vconsole.conf"; fi
    chroot_run ln -sf "/usr/share/zoneinfo/$timezone" /etc/localtime
    chroot_run hwclock --systohc
    chroot_run locale-gen
    # pacman: colors, a free-space check, five downloads at once, a table of
    # old and new versions before each change, and Pac-Man eating the
    # progress bar (ILoveCandy, added once after ParallelDownloads).
    sed -i -e 's/^#Color$/Color/' -e 's/^#CheckSpace$/CheckSpace/' \
        -e 's/^#VerbosePkgLists$/VerbosePkgLists/' \
        -e 's/^#\?ParallelDownloads.*/ParallelDownloads = 5/' "$target/etc/pacman.conf"
    grep -qx ILoveCandy "$target/etc/pacman.conf" ||
        sed -i '/^ParallelDownloads = 5$/a ILoveCandy' "$target/etc/pacman.conf"
}

language_and_network() {
    configure_base
    configure_network
    done_ 'Host name, language, time zone, pacman and network set.'
}
