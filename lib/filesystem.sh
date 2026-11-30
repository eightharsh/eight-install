# shellcheck shell=bash
# Btrfs and its subvolumes.

# @ is the system, rolled back as a whole; @home, @log and @pkg stay as they
# are through a rollback; @snapshots holds snapper's snapshots outside @, so
# they survive replacing it.
subvolumes=(@ @home @log @pkg @snapshots)
mount_options=noatime,compress=zstd:3

make_btrfs() {
    info 'Creating Btrfs and its subvolumes.'
    run mkfs.btrfs -f -L eight "$btrfs_dev"
    run mount "$btrfs_dev" "$target"
    we_mounted=1
    local subvolume
    for subvolume in "${subvolumes[@]}"; do run btrfs subvolume create "$target/$subvolume"; done
    run umount "$target"

    # Btrfs turns on its SSD behavior and asynchronous discard by itself on
    # non-rotational disks.
    run mount -o "$mount_options,subvol=@" "$btrfs_dev" "$target"
    mkdir -p "$target"/{home,var/log,var/cache/pacman/pkg,.snapshots,boot}
    run mount -o "$mount_options,subvol=@home" "$btrfs_dev" "$target/home"
    run mount -o "$mount_options,subvol=@log" "$btrfs_dev" "$target/var/log"
    run mount -o "$mount_options,subvol=@pkg" "$btrfs_dev" "$target/var/cache/pacman/pkg"
    run mount -o "$mount_options,subvol=@snapshots" "$btrfs_dev" "$target/.snapshots"
    run mount -o fmask=0077,dmask=0077 "$efi_part" "$target/boot"
    done_ "Filesystems mounted at $target."
}

# fstab names subvolumes, not their numeric IDs, so a restored @ is found
# again after a rollback.
write_fstab() {
    genfstab -U "$target" | sed 's/,subvolid=[0-9]*//' >>"$target/etc/fstab"
}
