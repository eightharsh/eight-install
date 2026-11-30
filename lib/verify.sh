# shellcheck shell=bash
# Checking the installed system before calling it installed.

verify_results=()
verify_failed=0
check() {  # check LABEL COMMAND...
    local label=$1
    shift
    if "$@" >>"$log" 2>&1; then
        verify_results+=("ok	$label")
    else
        verify_results+=("fail	$label")
        verify_failed=1
        printf 'xx verification failed: %s\n' "$label"
    fi
}

v_gpt() {
    sgdisk -v "$disk" | grep -q 'No problems found' &&
        [[ $(lsblk -lnpo PARTN "$disk" | grep -c .) == 2 ]] &&
        [[ $(lsblk -no PARTTYPE "$efi_part") == c12a7328-f81f-11d2-ba4b-00a0c93ec93b ]]
}
v_luks() {
    local dump
    dump=$(cryptsetup luksDump "$root_part")
    grep -q '^Version:[[:space:]]*2' <<<"$dump" &&
        grep -q 'PBKDF:[[:space:]]*argon2id' <<<"$dump" &&
        grep -q 'systemd-recovery' <<<"$dump" &&
        [[ $(grep -cE '^[[:space:]]+[0-9]+: luks2' <<<"$dump") -ge 2 ]]
}
v_subvolumes() {
    local list subvolume
    list=$(btrfs subvolume list "$target")
    for subvolume in "${subvolumes[@]}"; do grep -qE " path $subvolume\$" <<<"$list" || return 1; done
}
v_fstab() {
    # Inside the new system, where its mount points exist.
    arch-chroot "$target" findmnt --verify --tab-file /etc/fstab &&
        ! grep -q subvolid= "$target/etc/fstab" &&
        [[ $(grep -c "compress=zstd:3" "$target/etc/fstab") -ge 5 ]]
}
v_boot() {
    local kernel
    [[ -f $target/boot/EFI/systemd/systemd-bootx64.efi && -f $target/boot/loader/loader.conf ]] || return 1
    for kernel in "${kernels[@]}"; do
        [[ -s $target/boot/$esp_dir/$kernel.efi && -s $target/boot/$esp_dir/$kernel-fallback.efi ]] || return 1
        [[ -f $target/boot/loader/entries/eight-$kernel.conf && -f $target/boot/loader/entries/eight-$kernel-fallback.conf ]] || return 1
        # The image's embedded command line unlocks this disk.
        grep -aq "rd.luks.name=$luks_uuid" "$target/boot/$esp_dir/$kernel.efi" || return 1
    done
    bootctl --esp-path="$target/boot" list 2>/dev/null | grep -q "eight-${kernels[0]}.conf"
}
# The boot chain carries this machine's signature: systemd-boot, the
# fallback boot loader and every kernel image. (The kernels' plain vmlinuz
# files in /boot are never started directly and stay unsigned.)
v_secure_boot() {
    local out file status=0
    out=$(arch-chroot "$target" sbctl verify 2>&1)
    printf '%s\n' "$out"
    for file in /boot/EFI/systemd/systemd-bootx64.efi /boot/EFI/BOOT/BOOTX64.EFI "$target/boot/$esp_dir"/*.efi; do
        file=${file#"$target"}
        grep -qF "$file is signed" <<<"$out" || { printf 'unsigned: %s\n' "$file"; status=1; }
    done
    return "$status"
}
v_network() {
    [[ -f $target/etc/systemd/network/20-wired.network ]] &&
        { ((!wifi)) || [[ -f $target/etc/systemd/network/25-wireless.network ]]; } &&
        { ((!dot)) || [[ -f $target/etc/systemd/resolved.conf.d/eight-dot.conf && -x $target/usr/local/bin/eight-dns ]]; }
}
v_firewall() { nft -c -I "$target/etc" -f "$target/etc/nftables.conf" && [[ -x $target/usr/local/bin/eight-ssh ]]; }
# The configuration sshd will really use: no root, passwords as chosen, and a
# way in (a key, or the password).
v_ssh() {
    local effective
    effective=$(arch-chroot "$target" sshd -T) || return 1
    grep -qix 'permitrootlogin no' <<<"$effective" &&
        grep -qix "passwordauthentication $( ((ssh_password)) && echo yes || echo no)" <<<"$effective" &&
        { ((ssh_password || ssh_later)) || [[ -s $target/home/$username/.ssh/authorized_keys ]]; }
}
v_account() {
    arch-chroot "$target" id -nG "$username" | grep -qw wheel &&
        arch-chroot "$target" visudo -c &&
        [[ $(arch-chroot "$target" passwd -S root | awk '{ print $2 }') == P ]]
}
v_snapper() {
    arch-chroot "$target" snapper --no-dbus -c root list >/dev/null &&
        findmnt -no OPTIONS "$target/.snapshots" | grep -q 'subvol=/@snapshots' &&
        [[ -x $target/usr/local/bin/eight-rollback && -f $target/etc/pacman.d/hooks/zz-eight-esp-backup.hook ]]
}
# Enabled, or static: started by its trigger (such as a VM's guest agent
# by its device) and never enabled itself.
v_units() {
    local unit state status=0
    while IFS= read -r unit; do
        state=$(systemctl --root="$target" is-enabled "$unit" 2>/dev/null || true)
        case $state in
            enabled|static|indirect|alias) ;;
            *) printf 'unit %s is %s\n' "$unit" "${state:-unknown}"; status=1 ;;
        esac
    done < <(system_units)
    return "$status"
}
v_marker() { grep -q '^eight-install ' "$target/etc/eight-base"; }
v_space() { (($(df --output=avail -B1G "$target" | tail -n 1) >= 15)); }

verify_install() {
    info 'Verifying the installation.'
    check 'GPT: EFI and LUKS partitions' v_gpt
    check 'LUKS2 with Argon2id and a recovery key' v_luks
    check 'Btrfs subvolumes' v_subvolumes
    check 'fstab: by name, zstd compression' v_fstab
    check 'Boot loader and kernel images' v_boot
    ((secure_boot)) && check 'Secure Boot signatures' v_secure_boot
    check 'Network and DNS' v_network
    check 'Firewall rules' v_firewall
    ((ssh)) && check 'SSH server and logins' v_ssh
    check 'User, sudo and root password' v_account
    check 'Snapshots and rollback' v_snapper
    check 'Services and timers enabled' v_units
    check "Marker for eight's desktop installer" v_marker
    check 'Free space for the desktop (15 GB)' v_space
    ((verify_failed == 0)) || fail 'The installed system did not pass verification; see the list above.'
    done_ 'The installed system passed verification.'
}

# The final screen's list of checks.
show_verification() {
    local line
    for line in "${verify_results[@]}"; do
        if [[ ${line%%	*} == ok ]]; then say "$c_ok■$reset  ${line#*	}"; else say "$c_error■$reset  ${line#*	}"; fi
    done
}
