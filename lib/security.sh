# shellcheck shell=bash
# Hardening profiles, authenticated time, swap, the journal, passwords.

# Kernel parameters from a profile's cmdline.conf: one per line, comments
# and blank lines dropped.
profile_params() {  # profile_params CMDLINE_CONF_TEXT
    sed -e 's/#.*//' -e 's/[[:space:]]*$//' -e '/^[[:space:]]*$/d' <<<"$1" | tr '\n' ' ' | sed 's/ $//'
}

nvidia_gpu() { grep -qs 0x10de /sys/class/drm/card*/device/vendor /sys/bus/pci/devices/*/vendor 2>/dev/null; }

# The full kernel command line: unlock the disk, mount @, zswap off (it sits
# in front of zram and keeps it from working), then the profile's
# parameters. Kernel lockdown is added only with Secure Boot, which gives it
# a verified boot chain to protect, and never with NVIDIA, whose externally
# built modules it would refuse.
kernel_cmdline() {
    local cmdline="rd.luks.name=$luks_uuid=cryptroot root=/dev/mapper/cryptroot rootflags=subvol=@ rw zswap.enabled=0"
    local extra
    extra=$(profile_params "$(eight_asset profiles/balanced/cmdline.conf)")
    [[ -n $extra ]] && cmdline+=" $extra"
    if [[ $profile == hardened ]]; then
        extra=$(profile_params "$(eight_asset profiles/hardened/cmdline.conf)")
        [[ -n $extra ]] && cmdline+=" $extra"
        if ((secure_boot)) && ! nvidia_gpu; then cmdline+=' lockdown=integrity'; fi
    fi
    printf '%s' "$cmdline"
}

apply_profile() {
    install_file etc/sysctl.d/90-eight-balanced.conf 644
    install_file etc/modprobe.d/90-eight-balanced.conf 644
    if [[ $profile == hardened ]]; then
        install_file etc/sysctl.d/91-eight-hardened.conf 644
        install_file etc/modprobe.d/91-eight-hardened.conf 644
        eight_asset profiles/hardened/fstab.conf >>"$target/etc/fstab"
    fi
    printf '%s\n' "$profile" >"$target/etc/eight-profile"
}

# Passwords: no empty ones (Arch wiki, Security), and faillock's lockouts
# kept across reboots, so rebooting does not reset the count.
configure_passwords() {
    sed -i 's/[[:space:]]nullok\b//' "$target/etc/pam.d/system-auth"
    sed -i 's|^#\?[[:space:]]*dir[[:space:]]*=.*|dir = /var/lib/faillock|' "$target/etc/security/faillock.conf"
    grep -q '^dir = /var/lib/faillock' "$target/etc/security/faillock.conf" ||
        printf '%s\n' 'dir = /var/lib/faillock' >>"$target/etc/security/faillock.conf"
    install -d -m 755 "$target/var/lib/faillock"
}

configure_time() {
    install_file etc/chrony.conf 644
}

# Swap in RAM, the journal's size, and mirrors kept current by quality.
configure_upkeep() {
    install_file etc/systemd/zram-generator.conf 644
    install_file etc/systemd/journald.conf.d/eight.conf 644
    install_file etc/xdg/reflector/reflector.conf 644
}

system_units() {
    printf '%s\n' chronyd.service nftables.service reflector.timer paccache.timer \
        linux-modules-cleanup.service btrfs-scrub@-.timer snapper-cleanup.timer \
        systemd-boot-update.service "${network_units[@]}" "${guest_units[@]}"
    # Key-only with no key yet: prepared, but off until eight-ssh on.
    if ((ssh && !ssh_later)); then printf '%s\n' sshd.service; fi
}

security_and_upkeep() {
    configure_firewall
    configure_ssh
    configure_time
    configure_passwords
    configure_upkeep
    apply_profile
    local -a units
    mapfile -t units < <(system_units)
    chroot_run systemctl enable "${units[@]}"
    # eight's desktop installer checks for this file: the base it builds on.
    printf 'eight-install %s %s\n' "$(date -u +%Y-%m-%d)" "$profile" >"$target/etc/eight-base"
    done_ "Firewall, $profile profile, NTS time, swap, journal and mirrors set."
}
