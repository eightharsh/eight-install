# shellcheck shell=bash
# Shared state, logging, and the resources this run creates.

log=/tmp/eight-install.log
# The new system is assembled here and the disk opened under this name, both
# private to the installer, so nothing the user set up on the ISO (/mnt, a
# mapping called cryptroot) is ever touched. The installed system itself
# unlocks the disk as cryptroot.
target=/run/eight-install/root
mapper=eight-install-root
min_disk=$((32 * 1024 * 1024 * 1024))  # the eight desktop alone needs about 15 GB
min_secret=8
esp_size=2G

: >"$log"
chmod 600 "$log"

# Plain lines for the log and for what runs before the screens are up.
info()  { printf ':: %s\n' "$1"; }
done_() { printf 'ok %s\n' "$1"; }
warn()  { printf '!! %s\n' "$1"; }
error() { printf 'xx %s\n' "$1" >&2; }
fail()  { error "$1"; exit 1; }

# Run a step quietly; its output goes to the log, shown on failure. Secrets
# reach commands only through pipes, never arguments or the environment, so
# they never appear here.
run() { "$@" >>"$log" 2>&1; }
# Inside the new system, user and group lookups use its own files only, not
# systemd's user database: arch-chroot shares the ISO's /run, and the new
# system must not depend on the ISO's services answering.
chroot_run() { run arch-chroot "$target" env SYSTEMD_BYPASS_USERDB=1 "$@"; }
on_error() { error "Failed at line $1: $2"; }
trap 'on_error "$LINENO" "$BASH_COMMAND"' ERR
trap 'exit 130' INT TERM HUP

# What this run has mounted or opened, so a failure or Ctrl+C undoes exactly
# that and nothing else.
we_mounted=0
we_opened=0
cleanup_resources() {
    if ((we_mounted)) && mountpoint -q "$target"; then
        umount -R "$target" >>"$log" 2>&1 || umount -R -l "$target" >>"$log" 2>&1 || true
    fi
    we_mounted=0
    if ((we_opened)) && [[ -e /dev/mapper/$mapper ]]; then
        cryptsetup close "$mapper" >>"$log" 2>&1 || true
    fi
    we_opened=0
}

# Forget secrets as soon as they are no longer needed.
forget() { local name; for name in "$@"; do unset "$name"; done; }

# Write one of eight's bundled files (rootfs/, profiles/) into the new system.
install_asset() {  # install_asset ASSET DEST MODE
    install -d "$(dirname -- "$2")"
    eight_asset "$1" >"$2"
    chmod "$3" "$2"
}
# rootfs/ mirrors the new system: rootfs/PATH is installed at /PATH.
install_file() {  # install_file PATH MODE
    install_asset "rootfs/$1" "$target/$1" "$2"
}
