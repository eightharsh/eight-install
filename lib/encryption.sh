# shellcheck shell=bash
# LUKS2 with Argon2id, and a recovery key in a second key slot.

# The passphrase reaches cryptsetup and systemd-cryptenroll only through a
# pipe: never an argument, the environment or a file. cryptsetup benchmarks
# Argon2id's memory and time cost for this machine (up to 1 GiB).
encrypt() {
    info 'Creating the LUKS2 container with Argon2id (this takes a few seconds).'
    printf '%s' "$luks_pass" | run cryptsetup luksFormat --type luks2 --pbkdf argon2id \
        --batch-mode --label cryptroot --key-file - "$root_part"
    local -a open_options=(--key-file -)
    # TRIM through the encryption, when chosen: stored in the LUKS header, so
    # the installed system uses it too.
    if ((discard)); then open_options+=(--allow-discards --persistent); fi
    printf '%s' "$luks_pass" | run cryptsetup open "${open_options[@]}" "$root_part" "$mapper"
    we_opened=1
    btrfs_dev=/dev/mapper/$mapper
    luks_uuid=$(cryptsetup luksUUID "$root_part")

    # A random recovery key in its own slot, for a forgotten passphrase; it
    # is shown right after this step and never written anywhere.
    info 'Adding a recovery key.'
    recovery_key=$(printf '%s' "$luks_pass" |
        systemd-cryptenroll --unlock-key-file=/dev/stdin --recovery-key "$root_part" 2>>"$log")
    [[ $recovery_key =~ ^([a-z]{8}-){7}[a-z]{8}$ ]] || fail 'Could not create the recovery key.'
    forget luks_pass
    done_ 'Encrypted, with a passphrase and a recovery key.'
}

disk_and_encryption() {
    partition
    encrypt
}
