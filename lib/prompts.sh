# shellcheck shell=bash
# The questions, one step per screen. Nothing is written before the summary
# has been confirmed by typing the disk's name.

welcome() {
    screen 'Welcome'
    explain "This installs Arch Linux on one disk, encrypted, with a firewall, hardening and snapshots you can roll back to, ready for eight's desktop. Nothing changes until you confirm the summary at the end of the questions."
    explain 'arrows or type to choose · enter to accept · ctrl+c to quit'
    yes_no 'Begin?' true || stopped
}

choose_keymap() {
    screen 'Keyboard' 1
    explain 'The layout for the console, the disk passphrase prompt at boot, and this installer. Type to narrow the list.'
    keymap=$(localectl list-keymaps 2>/dev/null | filter us) || stopped
    loadkeys "$keymap"
}

# Every disk is listed: the usable ones to choose from, the others dimmed with
# the reason, so a missing disk is never a mystery.
choose_disk() {
    local path size model serial wwn reason choice
    local -a usable=() blocked=()
    while IFS=$'\t' read -r path size model serial wwn _ reason; do
        if [[ -z $reason ]]; then
            usable+=("$(disk_describe "$path" "$size" "$model" "$serial")")
        else
            blocked+=("$(disk_describe "$path" "$size" "$model" "$serial")  ($reason)")
        fi
    done < <(disk_scan)
    screen 'Disk' 2
    explain 'Everything on the disk you choose is erased. Disks in use, the installer stick and installation media are never offered.'
    if ((${#blocked[@]})); then
        say "${c_muted}not offered:${reset}"
        for path in "${blocked[@]}"; do say "${c_muted}  $path${reset}"; done
        blank
    fi
    ((${#usable[@]})) || fail 'No disk can be installed to (see the list above).'
    choice=$(choose "${usable[@]}") || stopped
    disk=${choice%% *}
    # Recorded now and compared again right before anything is written.
    while IFS=$'\t' read -r path size model serial wwn _ reason; do
        [[ $path == "$disk" ]] || continue
        disk_size=$size disk_model=$model disk_serial=$serial disk_wwn=$wwn
    done < <(disk_scan)
}

choose_passphrase() {
    new_secret 'Disk passphrase' 3 'The disk is encrypted with LUKS2, and this passphrase is asked at every boot. A recovery key is made as well, shown once during the install.'
    luks_pass=$secret
    forget secret
    discard=0
    disk_is_ssd || return 0
    screen 'Disk passphrase' 3
    explain 'TRIM through the encryption keeps this SSD fast and long-lived. It also lets someone holding the disk see which parts of it are empty (not what is stored), which can hint at the filesystem and how full it is. Most desktops accept that; turn it off for the strictest privacy.'
    if yes_no 'Use TRIM?' true; then discard=1; fi
}

choose_kernels() {
    screen 'Kernel' 4
    explain 'Two kernels give a second one to boot from if an update breaks the first.'
    local choice
    choice=$(choose 'linux and linux-lts   (recommended)' 'linux' 'linux-lts') || stopped
    case $choice in
        'linux and linux-lts'*) kernels=(linux linux-lts) ;;
        *) kernels=("$choice") ;;
    esac
}

choose_hostname() {
    while :; do
        screen 'Host name' 5
        explain "The machine's name on the network: lowercase letters, digits and dashes."
        hostname=$(ask 'such as littleroot') || stopped
        valid_hostname "$hostname" && return
        notice='Use lowercase letters, digits and dashes, not at the start or end.'
    done
}

# Root gets its own password: it opens emergency mode when the system cannot
# boot normally, and being different keeps the user password from being root's.
choose_user() {
    while :; do
        screen 'Your account' 6
        explain 'Your user, with sudo. Lowercase letters, digits, - and _.'
        username=$(ask 'user name') || stopped
        valid_username "$username" && break
        notice='Use lowercase letters, digits, - and _, starting with a letter, and not a system account name.'
    done
    new_secret "Password for $username" 6 'Used to log in and for sudo.'
    user_pass=$secret
    new_secret 'Root password' 7 "Only for emergency mode, when the system cannot start normally. It must differ from $username's password." "$user_pass"
    root_pass=$secret
    forget secret
}

choose_locale() {
    screen 'Language and time' 8
    explain 'The system language and format. Type to narrow the list.'
    locale=$(sed -nE 's/^#?([a-zA-Z_@.-]+\.UTF-8) UTF-8.*/\1/p' /etc/locale.gen | sort -u | filter en_US.UTF-8) || stopped
    screen 'Language and time' 8
    explain 'The time zone. Type a city to narrow the list.'
    timezone=$(timedatectl list-timezones | filter Asia/Kolkata) || stopped
}

# SSH is off unless asked for. Keys come from a GitHub account's public keys
# or are pasted, each checked by ssh-keygen and shown by fingerprint, or are
# added later with eight-ssh. Key-only logins with no key yet leave SSH
# prepared but off (ssh_later) until eight-ssh add-key and eight-ssh on. Only
# the given networks get through the firewall.
choose_ssh() {
    local source fingerprints default networks how
    ssh=0 ssh_keys='' ssh_from='' ssh_password=0 ssh_later=0
    screen 'Remote login' 9
    explain 'SSH lets you log in from another computer. Leave it off if you will not use it.'
    yes_no 'Allow SSH logins?' false || return 0
    screen 'Remote login' 9
    explain 'A key cannot be guessed; a password can, so it is tried only from the networks you allow, and three wrong ones lock the account for ten minutes. Root never logs in either way.'
    how=$(choose 'With a key (recommended)' 'With a key or my password' 'With my password only') || stopped
    how_ssh=$how
    [[ $how == 'With a key (recommended)' ]] || ssh_password=1
    while [[ $how != 'With my password only' ]]; do
        screen 'Remote login' 9
        explain "Which public keys may log in? A GitHub account's keys are fetched from github.com. A key can also be added after the install, with eight-ssh add-key."
        source=$(choose 'From a GitHub account' 'Paste a key' 'Add a key later') || stopped
        if [[ $source == 'Add a key later' ]]; then
            ssh_keys=''
            ((ssh_password)) || ssh_later=1
            break
        elif [[ $source == 'From a GitHub account' ]]; then
            screen 'Remote login' 9
            source=$(ask 'GitHub user name') || stopped
            if [[ ! $source =~ ^[A-Za-z0-9-]{1,39}$ ]]; then notice='That is not a GitHub user name.'; continue; fi
            ssh_keys=$(curl -fsS --max-time 15 "https://github.com/$source.keys" 2>>"$log" || true)
        else
            screen 'Remote login' 9
            ssh_keys=$(ask 'ssh-ed25519 AAAA...') || stopped
        fi
        if [[ -z ${ssh_keys//[[:space:]]/} ]]; then notice='No public key found; try again.'; continue; fi
        if ! fingerprints=$(ssh_fingerprints "$ssh_keys"); then notice='A key did not parse as an SSH public key; try again.'; continue; fi
        screen 'Remote login' 9
        explain 'These keys may log in. Compare the fingerprints with the ones on your other computer (ssh-keygen -lf ~/.ssh/id_ed25519.pub).'
        while IFS= read -r source; do say "  $source"; done <<<"$fingerprints"
        blank
        yes_no 'Allow these keys?' true && break
    done
    default=$(local_network)
    while :; do
        screen 'Remote login' 9
        explain 'Which networks may reach SSH through the firewall? The one this computer is on is filled in; separate several with commas (IPv4 or IPv6).'
        networks=$(ask '192.168.1.0/24' "$default") || stopped
        if ssh_from=$(cidr_normalize "$networks"); then
            ssh=1
            return
        fi
        notice='Give networks such as 192.168.1.0/24 or fd00::/64 (not the whole internet).'
    done
}

ssh_logins() {
    if ((ssh_later)); then echo 'key only, off until a key is added'
    elif ((!ssh_password)); then echo 'key only'
    elif [[ -n $ssh_keys ]]; then echo 'key or password'
    elif [[ $how_ssh == 'With my password only' ]]; then echo 'password only'
    else echo 'key or password (no key yet)'; fi
}

# DNS-over-TLS sends every lookup encrypted to Quad9 and Cloudflare instead
# of the network's DNS servers.
choose_dns() {
    screen 'Private DNS' 10
    explain "Send every DNS lookup encrypted to Quad9, or Cloudflare when Quad9 is unreachable, instead of the network's servers. The network then cannot see or change the names you look up; Quad9 and Cloudflare can see them. For a Wi-Fi login page (hotels, cafes), run eight-dns portal, then eight-dns strict after logging in."
    if yes_no 'Encrypt DNS?' true; then dot=1; else dot=0; fi
}

choose_profile() {
    screen 'Security profile' 11
    explain 'Balanced protects without costing speed or breaking programs. Hardened adds wiping freed memory, stricter networking, no io_uring and forced CPU mitigations: a few percent slower, and some programs (VPN exit nodes, debuggers attaching to running programs, io_uring users) may break. Each setting and its trade-off is written in /etc/sysctl.d and /etc/modprobe.d.'
    local choice
    choice=$(choose 'balanced   (recommended)' 'hardened') || stopped
    profile=${choice%% *}
}

# Only where the firmware supports Secure Boot. Keys are enrolled only in
# setup mode, and only when confirmed here.
choose_secure_boot() {
    secure_boot=0 sb_enroll=0
    ((sb_supported)) || return 0
    screen 'Secure Boot' 12
    explain "Secure Boot with eight's own keys (sbctl): the firmware then starts only systemd-boot and kernel images signed on this machine, so the boot files cannot be swapped by someone with the disk. They are signed again automatically after every update. Without it, the disk is still encrypted, but the boot chain is not verified."
    yes_no 'Sign the boot files for Secure Boot?' false || return 0
    secure_boot=1
    if ((sb_setup_mode)); then
        screen 'Secure Boot' 12
        explain "The firmware is in setup mode, so eight's keys can be enrolled now, together with Microsoft's keys, which firmware drivers of graphics cards and other devices are signed with. After that the firmware trusts only what is signed with them."
        if yes_no 'Enroll the keys into the firmware now?' false; then sb_enroll=1; fi
    fi
}

confirm() {
    local typed
    while :; do
        screen 'Summary'
        box "$c_muted" \
            "$(row disk "$(disk_describe "$disk" "$disk_size" "$disk_model" "$disk_serial")")" \
            "$(row layout "EFI $esp_size, LUKS2 (Argon2id) with Btrfs @ @home @log @pkg @snapshots")" \
            "$(row trim "$( ((discard)) && echo 'on, through the encryption' || echo off)")" \
            "$(row kernels "${kernels[*]}, as unified kernel images")" \
            "$(row host "$hostname")" \
            "$(row accounts "$username (sudo), root with its own password")" \
            "$(row language "$locale, $timezone, keyboard $keymap")" \
            "$(row ssh "$( ((ssh)) && echo "$(ssh_logins), from $(paste -sd ' ' <<<"$ssh_from")" || echo off)")" \
            "$(row dns "$( ((dot)) && echo 'encrypted, DNS-over-TLS' || echo "the network's servers")")" \
            "$(row security "$profile profile, firewall, NTS time")" \
            "$(row 'boot' "$( ((secure_boot)) && { ((sb_enroll)) && echo 'Secure Boot, keys enrolled now' || echo 'Secure Boot signed, keys enrolled later'; } || echo 'systemd-boot, not verified')")" \
            "$(row snapshots 'before and after every pacman change; eight-rollback')"
        blank
        say "$c_warn■$reset Everything on $bold$disk$reset will be erased. Type its name to install."
        blank
        typed=$(ask "$disk") || stopped
        [[ $typed == "$disk" ]] && return
        [[ -z $typed ]] && stopped
        notice="That is not $disk; type it exactly, or leave it empty to stop."
    done
}

ask_everything() {
    total_steps=$((sb_supported ? 12 : 11))
    welcome
    choose_keymap
    choose_disk
    choose_passphrase
    choose_kernels
    choose_hostname
    choose_user
    choose_locale
    choose_ssh
    choose_dns
    choose_profile
    choose_secure_boot
    confirm
}
