# shellcheck shell=bash
# The user, root, sudo and the user's SSH keys.

# A name for the new user: valid for useradd, and not one of the system's own
# accounts or groups (the ISO has the same base accounts as the new system),
# which would only fail after the disk has been erased.
valid_username() {  # valid_username NAME [PASSWD_FILE GROUP_FILE]
    local name=$1 passwd=${2:-/etc/passwd} group=${3:-/etc/group}
    [[ $name =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || return 1
    [[ $name == root || $name == systemd-* ]] && return 1
    cut -d: -f1 "$passwd" "$group" | grep -qx -- "$name" && return 1
    return 0
}

# A host name: lowercase letters, digits and inner dashes, at most 63.
valid_hostname() { [[ $1 =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]]; }

accounts() {
    info "Creating $username."
    chroot_run useradd -m -G wheel -s /bin/bash "$username"
    printf '%s:%s\n' "$username" "$user_pass" | chroot_run chpasswd
    printf 'root:%s\n' "$root_pass" | chroot_run chpasswd
    forget user_pass root_pass
    if ((ssh)) && [[ -n $ssh_keys ]]; then
        install -d -m 700 "$target/home/$username/.ssh"
        printf '%s\n' "$ssh_keys" >"$target/home/$username/.ssh/authorized_keys"
        chmod 600 "$target/home/$username/.ssh/authorized_keys"
        chroot_run chown -R "$username:$username" "/home/$username/.ssh"
    fi
    printf '%s\n' '%wheel ALL=(ALL:ALL) ALL' >"$target/etc/sudoers.d/10-wheel"
    chmod 440 "$target/etc/sudoers.d/10-wheel"
    chroot_run visudo -cf /etc/sudoers.d/10-wheel || fail 'The sudoers rule does not pass visudo.'
    done_ "$username can use sudo; root has its own password."
}
