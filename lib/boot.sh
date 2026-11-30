# shellcheck shell=bash
# The initramfs, unified kernel images, systemd-boot, and Secure Boot.

esp_dir=EFI/eight

# Each kernel becomes a unified kernel image (UKI): kernel, initramfs with
# early CPU microcode, and the command line from /etc/kernel/cmdline in one
# EFI file, rebuilt by mkinitcpio whenever the kernel or initramfs changes.
# A fallback image with every driver is the recovery entry for changed
# hardware. The images live in /EFI/eight rather than /EFI/Linux, so
# systemd-boot shows exactly eight's entries, with clear names; the entries
# follow the images through eight-boot-entries.
write_presets() {
    local kernel
    for kernel in "${kernels[@]}"; do
        cat >"$target/etc/mkinitcpio.d/$kernel.preset" <<EOF
# eight: unified kernel images for $kernel on the EFI partition.
ALL_kver="/boot/vmlinuz-$kernel"
PRESETS=('default' 'fallback')
default_uki="/boot/$esp_dir/$kernel.efi"
fallback_uki="/boot/$esp_dir/$kernel-fallback.efi"
fallback_options="-S autodetect"
EOF
    done
}

write_loader() {
    # Neither the menu's editor setting nor anything else here protects the
    # EFI partition itself: someone with the disk can replace what boots.
    # Only Secure Boot with enrolled keys verifies that; the disk encryption
    # protects the data, not the boot chain.
    cat >"$target/boot/loader/loader.conf" <<EOF
default eight-${kernels[0]}.conf
timeout 3
console-mode max
editor no
EOF
    rm -f "$target"/boot/loader/entries/*.conf
    # One entry per image, kept in step with the installed kernels by the
    # same command after every pacman transaction.
    install_file usr/local/bin/eight-boot-entries 755
    chroot_run /usr/local/bin/eight-boot-entries
}

# Secure Boot with eight's own keys (sbctl): signed systemd-boot and images,
# re-signed automatically after updates by sbctl's pacman and mkinitcpio
# hooks. Keys are enrolled into the firmware only when it is in setup mode
# and the user said so; otherwise the final screen explains how.
secure_boot_keys() {
    chroot_run sbctl create-keys
    # bootctl installs the .signed copy of systemd-boot when it exists, so
    # systemd-boot-update keeps a signed boot manager.
    chroot_run sbctl sign -s -o /usr/lib/systemd/boot/efi/systemd-bootx64.efi.signed \
        /usr/lib/systemd/boot/efi/systemd-bootx64.efi
}
secure_boot_sign() {
    local file
    for file in "$target"/boot/EFI/systemd/systemd-bootx64.efi "$target"/boot/EFI/BOOT/BOOTX64.EFI \
        "$target/boot/$esp_dir"/*.efi; do
        [[ -f $file ]] && chroot_run sbctl sign -s "${file#"$target"}"
    done
    if ((sb_enroll)); then
        # -m keeps Microsoft's keys, which firmware drivers of graphics cards
        # and other devices are signed with; without them some machines
        # cannot show a picture or boot.
        chroot_run sbctl enroll-keys -m
    fi
}

boot() {
    info 'Building unified kernel images and installing systemd-boot.'
    local hooks='base systemd autodetect microcode modconf kms keyboard sd-vconsole block sd-encrypt filesystems fsck'
    sed -i "s/^HOOKS=.*/HOOKS=($hooks)/" "$target/etc/mkinitcpio.conf"
    install -d "$target/etc/kernel"
    kernel_cmdline >"$target/etc/kernel/cmdline"
    write_presets
    install -d "$target/boot/$esp_dir"
    ((secure_boot)) && secure_boot_keys
    chroot_run bootctl install --esp-path=/boot
    # Normally well under a minute; a build that stalls is stopped and tried
    # once more, so the install cannot sit on this screen forever.
    if ! chroot_run timeout 900 mkinitcpio -P; then
        warn 'Building the kernel images stalled or failed; trying once more.'
        chroot_run timeout 900 mkinitcpio -P || fail 'The kernel images could not be built.'
    fi
    # pacstrap's first initramfs build left separate images; the UKIs
    # replace them.
    rm -f "$target"/boot/initramfs-*.img
    write_loader
    ((secure_boot)) && secure_boot_sign
    done_ 'Boot loader and unified kernel images installed.'
}
