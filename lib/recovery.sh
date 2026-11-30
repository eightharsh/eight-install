# shellcheck shell=bash
# Snapper on the @snapshots subvolume, the boot-file copy that makes a
# rollback consistent, and the first snapshot.

configure_snapshots() {
    install_file etc/snapper/config-templates/eight 644
    # snapper creates its own .snapshots subvolume inside @; that one is
    # replaced by the @snapshots mount, so snapshots stay when @ is replaced.
    run umount "$target/.snapshots"
    rmdir "$target/.snapshots"
    chroot_run snapper --no-dbus -c root create-config -t eight /
    chroot_run btrfs subvolume delete /.snapshots
    install -d -m 750 "$target/.snapshots"
    run mount -o "$mount_options,subvol=@snapshots" "$btrfs_dev" "$target/.snapshots"
    chmod 750 "$target/.snapshots"

    install_file usr/local/bin/eight-esp-backup 755
    install_file usr/local/bin/eight-rollback 755
    install_file etc/pacman.d/hooks/zz-eight-esp-backup.hook 644
    done_ 'Snapshots on @snapshots, with boot files kept for rollback.'
}

# The first snapshot, of the verified fresh system, marked important so the
# number cleanup keeps it.
baseline_snapshot() {
    chroot_run /usr/local/bin/eight-esp-backup
    chroot_run snapper --no-dbus -c root create --description 'eight-install: fresh system' --userdata important=yes
}
