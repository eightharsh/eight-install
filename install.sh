#!/usr/bin/env bash
# eight-install: Arch Linux, installed the eight way.
#
# Run it from the Arch live ISO, booted in UEFI mode, with a network:
#   bash <(curl -fsSL https://raw.githubusercontent.com/eightharsh/eight-install/main/install.sh)
#
# It erases one disk and installs a system that is safe, bootable,
# recoverable and maintainable on its own: GPT with a 2 GiB EFI partition,
# LUKS2 (Argon2id) with a recovery key, Btrfs subvolumes @ @home @log @pkg
# @snapshots, unified kernel images under systemd-boot (optionally signed for
# Secure Boot), a firewall, key-only SSH, a balanced or hardened security
# profile, chrony with NTS, systemd-networkd with resolved, zram, reflector,
# and snapper with eight-rollback. The desktop comes later from eight's
# desktop installer.
#
# This file is the entry point; lib/ holds the parts and build.sh bundles
# them into install.sh. The screens use gum
# (https://github.com/charmbracelet/gum), installed on the ISO at the start;
# the layout takes after Omarchy's installer. Adapted from easy-arch by
# classy-giraffe (Apache License 2.0); see NOTICE.
set -Eeuo pipefail

# ---- Bundled by build.sh from lib/, rootfs/ and profiles/; edit those, not this. ----

# ==== lib/common.sh ====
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

# ==== lib/ui.sh ====
# The screens: palette, logo, layout, gum widgets and the progress checklist.

# Text colors by the console's palette index, which ui_palette sets to
# eight's: 0 canvas, 1 error, 2 success, 3 warning, 6 focus, 7 text, 8 muted.
c_text=$'\e[37m' c_muted=$'\e[90m' c_focus=$'\e[36m' c_ok=$'\e[32m'
c_warn=$'\e[33m' c_error=$'\e[31m' bold=$'\e[1m' reset=$'\e[0m'

# eight's colors for the Linux console; terminals over SSH keep their own.
ui_palette() {
    [[ ${TERM:-} == linux ]] || return 0
    local i colors=(101316 f5978c 9dcda7 ebc46f 91c9df b8b0d2 8ab3b2 ebe9e0
        686f75 f5978c 9dcda7 ebc46f 91c9df b8b0d2 8ab3b2 ffffff)
    for i in "${!colors[@]}"; do printf '\e]P%X%s' "$i" "${colors[i]}" >/dev/tty; done
}

# The terminal's size, and the layout that follows from it. Called again
# when the terminal is resized.
ui_measure() {
    local size
    size=$(stty size </dev/tty 2>/dev/null || true)
    rows=${size%% *} cols=${size##* }
    # Serial consoles can report no size at all.
    [[ $rows =~ ^[0-9]+$ && $cols =~ ^[0-9]+$ ]] || { rows=25 cols=80; }
    ((cols >= 40)) || cols=80
    ((rows >= 15)) || rows=25
    if ((rows >= 40 && cols >= 60)); then big_logo=1; else big_logo=0; fi
    logo_w=$(logo | awk '{ if (length > w) w = length } END { print w }')
    logo_h=$(logo | wc -l)
    # Everything lines up with the logo's left edge.
    pad=$(((cols - logo_w) / 2))
    ((pad < 2)) && pad=2
    # Room above the logo on tall screens, as on a boot splash.
    top=$((rows >= 40 ? rows / 8 : 1))
    local padding="0 0 0 $pad"
    export GUM_INPUT_PADDING=$padding GUM_CHOOSE_PADDING=$padding GUM_FILTER_PADDING=$padding
    export GUM_CONFIRM_PADDING=$padding
}

# gum, from the ISO's repositories, and its colors by palette index.
ui_setup() {
    ui_palette
    printf '\e[2J\e[H\n  %s\n' "${c_focus}eight-install${reset} ${c_muted}preparing the installer${reset}" >/dev/tty
    if ! command -v gum >/dev/null; then
        run pacman -Sy --noconfirm --needed gum || fail 'Could not install gum on the ISO; check the network.'
    fi
    export GUM_INPUT_PROMPT_FOREGROUND=6 GUM_INPUT_CURSOR_FOREGROUND=7
    export GUM_INPUT_PLACEHOLDER_FOREGROUND=8 GUM_INPUT_HEADER_FOREGROUND=7
    export GUM_CHOOSE_CURSOR_FOREGROUND=6 GUM_CHOOSE_HEADER_FOREGROUND=7
    export GUM_CHOOSE_ITEM_FOREGROUND=7 GUM_CHOOSE_SELECTED_FOREGROUND=6
    export GUM_FILTER_PROMPT_FOREGROUND=6 GUM_FILTER_INDICATOR_FOREGROUND=6
    export GUM_FILTER_MATCH_FOREGROUND=6 GUM_FILTER_HEADER_FOREGROUND=7
    export GUM_FILTER_TEXT_FOREGROUND=7 GUM_FILTER_PLACEHOLDER_FOREGROUND=8
    export GUM_CONFIRM_PROMPT_FOREGROUND=7 GUM_CONFIRM_SELECTED_FOREGROUND=0
    export GUM_CONFIRM_SELECTED_BACKGROUND=6 GUM_CONFIRM_UNSELECTED_FOREGROUND=7
    export GUM_CONFIRM_UNSELECTED_BACKGROUND=0
    ui_measure
    trap 'ui_measure; if ((in_progress)); then progress_draw; fi' WINCH
}

# The "eight" logo by eightharsh: lowercase pixel letters. The big one is the
# small one at twice the size; small consoles get the small one.
logo_big() {
    cat <<'EOF'
            ██              ██
                            ██          ██
  ████    ████      ██████  ██████    ██████
██    ██    ██    ██    ██  ██    ██    ██
████████    ██    ██    ██  ██    ██    ██
██          ██    ██    ██  ██    ██    ██
  ██████  ██████    ██████  ██    ██    ████
                        ██
                  ████████

EOF
}
logo_small() {
    cat <<'EOF'
      ▀       █     ▄
▄▀▀▄ ▀█  ▄▀▀█ █▀▀▄ ▀█▀
█▀▀▀  █  █  █ █  █  █
 ▀▀▀ ▀▀▀  ▀▀█ ▀  ▀  ▀▀
         ▀▀▀▀
EOF
}
logo() { if ((${big_logo:-1})); then logo_big; else logo_small; fi; }

# A line indented to the logo's left edge.
say() { printf '%*s%s\n' "$pad" '' "$1" >/dev/tty; }
blank() { printf '\n' >/dev/tty; }

# A fresh screen: the logo, the byline, and where in the install this is.
# Every screen has the same top + logo + 6 lines above its body.
screen() {
    local title=$1 step=${2-} line
    printf '\e[2J\e[H' >/dev/tty
    printf '\n%.0s' $(seq "$top") >/dev/tty
    while IFS= read -r line; do say "$c_focus$line$reset"; done < <(logo)
    blank
    printf '%*s%s\n' $((pad + (logo_w - 13) / 2)) '' "${c_muted}by eightharsh${reset}" >/dev/tty
    blank
    if [[ -n $step ]]; then
        say "${c_muted}step $step of $total_steps${reset}  ${bold}$title${reset}"
    else
        say "${bold}$title${reset}"
    fi
    blank
    body_row=$((top + logo_h + 6))
    if [[ -n ${notice:-} ]]; then
        say "$c_warn■$reset $notice"
        blank
        notice=
    fi
}

text_width() { local w=$((cols - pad - 2)); ((w > 72)) && w=72; printf '%d' "$w"; }

# Indented, wrapped explanation under a step's title.
explain() {
    fold -s -w "$(text_width)" <<<"$1" | while IFS= read -r line; do say "$c_muted$line$reset"; done
    blank
}

# gum widgets read the terminal, so `curl ... | bash` works as well.
ask() {  # ask PLACEHOLDER [VALUE]
    gum input --prompt '> ' --placeholder "$1" --value "${2-}" --width $((cols - pad - 4)) </dev/tty
}
ask_secret() {
    gum input --password --prompt '> ' --placeholder "$1" --width $((cols - pad - 4)) </dev/tty
}
choose() {  # choose ITEM...
    gum choose --cursor '► ' --header '' --height 12 "$@" </dev/tty
}
filter() {  # filter VALUE, items on stdin
    gum filter --value "$1" --prompt '> ' --indicator '►' --header '' --height 12 --width $((cols - pad - 4))
}
yes_no() {  # yes_no QUESTION DEFAULT(true|false)
    gum confirm --default="$2" --affirmative Yes --negative No "$1" </dev/tty
}
stopped() { fail 'Stopped; nothing was changed.'; }

# Ask for a secret twice, at least min_secret long and, when given, not
# equal to another one; mismatches start the step's screen again. The result
# is left in $secret for the caller to move and forget.
new_secret() {  # new_secret TITLE STEP TEXT [DIFFERENT_FROM]
    local first again
    while :; do
        screen "$1" "$2"
        explain "$3"
        first=$(ask_secret "$min_secret characters or more") || stopped
        if ((${#first} < min_secret)); then notice='Too short; use 8 characters or more.'; continue; fi
        if [[ -n ${4-} && $first == "$4" ]]; then notice='It must differ from the user password.'; continue; fi
        say "${c_muted}again, to be sure${reset}"
        again=$(ask_secret 'the same again') || stopped
        if [[ $again == "$first" ]]; then
            secret=$first
            forget first again
            return
        fi
        notice='The two entries differ.'
    done
}

# A sharp-cornered box of lines. Widths are measured without color codes,
# which sed strips.
# shellcheck disable=SC2001
box() {  # box BORDER_COLOR LINE...
    local color=$1 width=0 line plain
    shift
    for line in "$@"; do
        plain=$(sed 's/\x1b\[[0-9;]*m//g' <<<"$line")
        ((${#plain} > width)) && width=${#plain}
    done
    say "$color┌$(printf '─%.0s' $(seq $((width + 4))))┐$reset"
    for line in "$@"; do
        plain=$(sed 's/\x1b\[[0-9;]*m//g' <<<"$line")
        say "$color│$reset  $line$(printf '%*s' $((width - ${#plain})) '')  $color│$reset"
    done
    say "$color└$(printf '─%.0s' $(seq $((width + 4))))┘$reset"
}

# A summary line: the label grey, the value in the text color.
row() { printf '%s%-10s%s %s' "$c_muted" "$1" "$reset" "$2"; }

# ---------------------------------------------------------------- progress

# The install as a checklist: pending steps dim, the running one pulsing with
# the log's last line under the list, finished ones marked. Each step runs in
# this shell, so the variables it sets stay set; its output goes to the log.
# step_state holds pending, running, done or failed for each step.
in_progress=0
spinner_pid=
current_step=
progress_start() {
    local i
    step_state=()
    for i in "${!steps[@]}"; do step_state[i]=pending; done
    in_progress=1
    progress_draw
}
progress_draw() {
    local i mark color
    printf '\e[?25l' >/dev/tty
    screen 'Installing'
    for i in "${!steps[@]}"; do
        case ${step_state[i]} in
            done) mark="$c_ok■$reset" color=$c_text ;;
            failed) mark="$c_error■$reset" color=$c_text ;;
            running) mark="$c_focus█$reset" color="$bold" ;;
            *) mark="$c_muted·$reset" color=$c_muted ;;
        esac
        say "$mark  $color${steps[i]}$reset"
    done
    blank
}
progress_mark() {  # progress_mark INDEX STATE
    local color=$c_ok
    step_state[$1]=$2
    [[ $2 == failed ]] && color=$c_error
    printf '\e[%d;1H\e[2K%*s%s■%s  %s' "$((body_row + $1))" "$pad" '' "$color" "$reset" "${steps[$1]}" >/dev/tty
    printf '\e[%d;1H\e[2K' "$((body_row + ${#steps[@]} + 1))" >/dev/tty
}
task() {  # task INDEX FUNCTION
    local index=$1 title=${steps[$1]}
    current_step=$index
    step_state[index]=running
    (
        # Killed at any moment when the step ends, maybe mid-pipeline: that
        # is not an installer error, so none of its error handling applies.
        trap - ERR
        set +eE
        frames=(░ ▒ ▓ █ ▓ ▒) i=0 width=$((cols - pad - 4 < 76 ? cols - pad - 4 : 76))
        while :; do
            line=$(tail -n 1 "$log" 2>/dev/null | tr -d '\r' | cut -c1-"$width")
            printf '\e7\e[%d;%dH%s%s%s  %s%s%s\e[%d;1H\e[2K%*s%s%s\e8' \
                "$((body_row + index))" "$((pad + 1))" "$c_focus" "${frames[i % 6]}" "$reset" "$bold" "$title" "$reset" \
                "$((body_row + ${#steps[@]} + 1))" "$pad" '' "$c_muted$line" "$reset" >/dev/tty
            i=$((i + 1))
            sleep 0.12
        done
    ) &
    spinner_pid=$!
    "$2" >>"$log" 2>&1
    kill "$spinner_pid" 2>/dev/null
    wait "$spinner_pid" 2>/dev/null || true
    spinner_pid=
    step_state[index]='done'
    # A step can reset the console (its colours or its size): paint it again.
    ui_palette
    ui_measure
    progress_draw
    current_step=
}

# Always: stop the spinner and give the terminal back. After a failure or
# Ctrl+C: mark the step, show the log's end, and undo what this run mounted
# or opened.
on_exit() {  # on_exit [STATUS], called from an EXIT trap
    local status=${1:-$?}
    if [[ -n $spinner_pid ]]; then kill "$spinner_pid" 2>/dev/null || true; fi
    if ((status != 0)); then
        if [[ -n $current_step ]]; then
            progress_mark "$current_step" failed
            printf '\e[%d;1H\e[J\n' "$((body_row + ${#steps[@]} + 1))" >/dev/tty
            say "${c_error}This step failed.${reset} The end of $log:"
            blank
            tail -n 12 "$log" | cut -c1-$((cols - pad - 2)) | while IFS= read -r line; do say "$c_muted$line$reset"; done
            blank
        fi
        cleanup_resources
        if ((${disk_touched:-0})); then
            say "${c_warn}■${reset} $disk was partly written and needs a new install; nothing else was changed."
        fi
    fi
    printf '\e[0m\e[?25h' >/dev/tty 2>/dev/null || true
}

# ==== lib/preflight.sh ====
# What must hold before anything is asked or changed.

efivar() {  # efivar NAME-GUID: the variable's last byte, or nothing
    od -An -t u1 "/sys/firmware/efi/efivars/$1" 2>/dev/null | awk '{ print $NF }' || true
}

preflight() {
    ((EUID == 0)) || fail 'Run this as root from the Arch live ISO.'
    [[ $(uname -m) == x86_64 ]] || fail 'Only x86-64 is supported.'
    [[ -d /sys/firmware/efi/efivars ]] ||
        fail 'Boot the ISO in UEFI mode; this script installs systemd-boot.'
    # systemd-boot's x64 build cannot start from 32-bit UEFI (some tablets).
    [[ $(cat /sys/firmware/efi/fw_platform_size 2>/dev/null) == 64 ]] ||
        fail 'This firmware is 32-bit UEFI; systemd-boot needs 64-bit UEFI.'
    [[ -d /run/archiso ]] || fail 'This is not the Arch live ISO; refusing to erase disks here.'

    # Secure Boot: its variables exist only where the firmware supports it.
    # Enforcing with the vendor's keys, nothing this installer signs would
    # start; in setup mode, eight's own keys can be enrolled.
    local secure_boot setup_mode
    secure_boot=$(efivar SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c)
    setup_mode=$(efivar SetupMode-8be4df61-93ca-11d2-aa0d-00e098032b8c)
    sb_supported=0 sb_setup_mode=0
    [[ -n $secure_boot ]] && sb_supported=1
    [[ $setup_mode == 1 ]] && sb_setup_mode=1
    if [[ $secure_boot == 1 && $setup_mode != 1 ]]; then
        fail 'Secure Boot is on with the vendor keys. Turn it off in the firmware settings (or reset to setup mode), then rerun.'
    fi

    local tool
    for tool in pacstrap arch-chroot genfstab sgdisk wipefs partprobe cryptsetup systemd-cryptenroll \
        mkfs.btrfs mkfs.fat bootctl reflector jq lsblk nft python3 ssh-keygen; do
        command -v "$tool" >/dev/null || fail "Missing $tool on this ISO."
    done

    # Nothing of ours may already exist: an earlier run cleans up after itself,
    # and anything else under these names belongs to the user.
    if mountpoint -q "$target"; then fail "$target is mounted; unmount it or reboot the ISO."; fi
    if [[ -e /dev/mapper/$mapper ]]; then fail "/dev/mapper/$mapper is open; close it or reboot the ISO."; fi
    mkdir -p "$target"

    curl -fsS --max-time 10 -o /dev/null https://archlinux.org ||
        fail 'No network. Connect first (iwctl for Wi-Fi), then rerun.'
    timedatectl set-ntp true >>"$log" 2>&1 || true
    iso_services_settled
    console_font
}

# The ISO initializes pacman's keyring and ranks mirrors in the background
# after boot. Using pacman before the keyring is ready fails, and a late
# reflector run would replace the mirror list chosen here, so both are
# waited for (reflector at most two minutes, then stopped).
iso_services_settled() {
    local state i
    for i in $(seq 120); do
        state=$(systemctl show -P ActiveState pacman-init.service 2>/dev/null || true)
        [[ $state == activating ]] || break
        ((i == 1)) && printf '  %s\n' 'Waiting for the ISO to set up the package keyring...' >/dev/tty
        sleep 1
    done
    for i in $(seq 120); do
        state=$(systemctl show -P ActiveState reflector.service 2>/dev/null || true)
        [[ $state == activating ]] || return 0
        ((i == 1)) && printf '  %s\n' 'Waiting for the ISO to finish ranking mirrors...' >/dev/tty
        sleep 1
    done
    run systemctl stop reflector.service || true
}

# A large console font on high-resolution screens, for the ISO now and for
# the installed system.
console_font() {
    local size width=0
    size=$(cat /sys/class/graphics/fb0/virtual_size 2>/dev/null || true)
    if [[ $size =~ ^([0-9]+), ]]; then width=${BASH_REMATCH[1]}; fi
    if ((width >= 2560)); then
        font=ter-132b
        setfont "$font" 2>/dev/null || true
    else
        font=
    fi
}

# ==== lib/disk.sh ====
# Finding a disk that is safe to erase, checking it again just before, and
# partitioning it.

# lsblk's full device tree, including what sits on each disk (partitions,
# mappings, RAID), as JSON.
disk_inventory_json() {
    lsblk -J -b -p -o NAME,TYPE,SIZE,RO,RM,TRAN,MODEL,SERIAL,WWN,FSTYPE,LABEL,MOUNTPOINTS
}

# Disks that the running ISO comes from: the boot medium, also when it sits
# behind Ventoy's device-mapper or a loop device.
live_media_disks() {
    local mnt src file
    for mnt in /run/archiso/bootmnt /run/archiso/airootfs; do
        src=$(findmnt -no SOURCE "$mnt" 2>/dev/null) || continue
        if [[ $src == /dev/loop* ]]; then
            file=$(losetup -nO BACK-FILE "$src" 2>/dev/null) || continue
            src=$(findmnt -no SOURCE -T "$file" 2>/dev/null) || continue
        fi
        [[ $src == /dev/* ]] || continue
        lsblk -nsrpo NAME,TYPE "$src" 2>/dev/null | awk '$2 == "disk" { print $1 }'
    done | sort -u
}

# One line per disk, tab-separated: path, size in bytes, model, serial, WWN,
# transport, and why it cannot be installed to (empty when it can). A pure
# function of its input, so tests give it recorded or invented trees.
disk_classify() {  # disk_classify JSON MIN_BYTES [LIVE_DISK...]
    local json=$1 min=$2
    shift 2
    jq -r --argjson min "$min" '
        ($ARGS.positional) as $live
        | .blockdevices[] | select(.type == "disk")
        | [.. | objects] as $all
        | [$all[] | (.mountpoints // [])[] | select(. != null) | if . == "[SWAP]" then "swap" else . end] as $mounts
        | [$all[1:][] | .type] as $below
        | [$all[] | .fstype // empty] as $fstypes
        | [$all[] | .label // empty] as $labels
        | (if (.name | test("^/dev/(zram|loop|ram|sr|fd)")) then "not a disk to install to"
           elif (.ro == true or .ro == "1") then "read-only"
           elif ([.name] | inside($live)) then "the USB stick this installer runs from"
           elif (($fstypes | index("iso9660")) != null)
                or ($labels | map(test("^(ARCH_[0-9]{6}|Ventoy|VTOYEFI)$")) | any) then "installation media"
           elif ($mounts | length) > 0 then "in use: " + ($mounts | join(", "))
           elif ($below | map(select(test("^(crypt|lvm|dm|raid|md|mpath)"))) | length) > 0
                then "in use: an open encrypted volume, LVM or RAID"
           elif ((.size | tonumber) < $min) then "smaller than 32 GiB"
           else "" end) as $reason
        | [.name, (.size | tostring), ((.model // "") | gsub("^\\s+|\\s+$"; "")),
           (.serial // ""), (.wwn // ""), (.tran // ""), $reason] | @tsv
    ' --args "$@" <<<"$json"
}

# The disks as this machine has them now.
disk_scan() {
    local -a live=()
    mapfile -t live < <(live_media_disks)
    disk_classify "$(disk_inventory_json)" "$min_disk" "${live[@]}"
}

human_size() { numfmt --to=iec --suffix=B --format='%.1f' "$1" 2>/dev/null || printf '%s bytes' "$1"; }

# How a disk is shown and recorded: path, size, model, serial.
disk_describe() {  # disk_describe PATH SIZE MODEL SERIAL
    printf '%-14s %8s  %s  %s' "$1" "$(human_size "$2")" "${3:-unknown model}" "${4:+S/N $4}"
}

# Called right before anything is written: the chosen disk must still be the
# same device (size, serial, WWN, model) and still unused.
disk_revalidate() {
    local path size model serial wwn reason found=0
    while IFS=$'\t' read -r path size model serial wwn _ reason; do
        [[ $path == "$disk" ]] || continue
        found=1
        [[ $size == "$disk_size" && $serial == "$disk_serial" && $wwn == "$disk_wwn" && $model == "$disk_model" ]] ||
            fail "$disk is no longer the disk that was chosen (size, serial or model changed); nothing was written."
        [[ -z $reason ]] || fail "$disk cannot be erased now: $reason. Nothing was written."
    done < <(disk_scan)
    ((found)) || fail "$disk is gone; nothing was written."
}

disk_is_ssd() { [[ $(cat "/sys/block/${disk##*/}/queue/rotational" 2>/dev/null) == 0 ]]; }

# GPT with a 2 GiB EFI partition (room for two kernels' unified images and
# their fallbacks) and the rest for LUKS2.
partition() {
    local part
    disk_revalidate
    info "Partitioning $disk."
    disk_touched=1
    # Old signatures on the partitions first, then on the disk itself.
    while IFS= read -r part; do
        [[ -n $part ]] && run wipefs -af "$part"
    done < <(lsblk -lnpo NAME,TYPE "$disk" | awk '$2 == "part" { print $1 }')
    run wipefs -af "$disk"
    run sgdisk --zap-all "$disk"
    run sgdisk -n "1:0:+$esp_size" -t 1:ef00 -c 1:EFI -n 2:0:0 -t 2:8309 -c 2:cryptroot "$disk"
    run partprobe "$disk"
    run udevadm settle
    efi_part=$(lsblk -lnpo NAME,PARTN "$disk" | awk '$2 == 1 { print $1 }')
    root_part=$(lsblk -lnpo NAME,PARTN "$disk" | awk '$2 == 2 { print $1 }')
    [[ -b $efi_part && -b $root_part ]] || fail "The new partitions on $disk did not appear."
    run mkfs.fat -F 32 -n EFI "$efi_part"
    done_ 'Partitions ready.'
}

# ==== lib/encryption.sh ====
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

# ==== lib/filesystem.sh ====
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

# ==== lib/packages.sh ====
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

# ==== lib/network.sh ====
# Network, DNS, the firewall and what SSH accepts.

# The IPv4 network of the interface with the default route, such as
# 10.0.0.0/24, to suggest for SSH.
local_network() {
    local dev cidr
    dev=$(ip -4 route show default 2>/dev/null | awk '{ print $5; exit }')
    [[ -n $dev ]] || return 0
    cidr=$(ip -4 -o addr show dev "$dev" 2>/dev/null | awk '{ print $4; exit }')
    [[ -n $cidr ]] && cidr_normalize "$cidr"
}

# Networks, separated by commas or spaces, parsed by Python's ipaddress
# module: each is printed in its normal form (host bits cleared), or the
# function fails. A /0 network, the whole internet, is refused.
cidr_normalize() {  # cidr_normalize "10.0.0.7/24, fd00::/64"
    python3 -I - "$1" <<'EOF'
import ipaddress, sys
nets = [n for n in sys.argv[1].replace(",", " ").split() if n]
if not nets:
    sys.exit(1)
for n in nets:
    if "/" not in n:
        sys.exit(1)
    try:
        net = ipaddress.ip_network(n, strict=False)
    except ValueError:
        sys.exit(1)
    if net.prefixlen == 0:
        sys.exit(1)
    print(net)
EOF
}

# Public keys as OpenSSH reads them: every line must parse, and each one's
# fingerprint is printed. The keys are public, so a scratch file is fine.
ssh_fingerprints() {  # ssh_fingerprints KEYS
    local file=/run/eight-install/keys line out
    install -m 600 /dev/null "$file"
    while IFS= read -r line; do
        [[ -z $line || $line == \#* ]] && continue
        printf '%s\n' "$line" >"$file"
        out=$(ssh-keygen -lf "$file" 2>/dev/null) || { rm -f "$file"; return 1; }
        printf '%s\n' "$out"
    done <<<"$1"
    rm -f "$file"
}

configure_network() {
    # Wired and Wi-Fi by DHCP and IPv6 router advertisements through
    # systemd-networkd; wired is preferred when both are up.
    install_file etc/systemd/network/20-wired.network 644
    network_units=(systemd-networkd.service systemd-resolved.service)
    if ((wifi)); then
        install_file etc/systemd/network/25-wireless.network 644
        network_units+=(iwd.service)
        # Wi-Fi networks joined on the ISO with iwctl carry over, readable
        # by root only, as iwd keeps them.
        local file
        install -d -m 700 "$target/var/lib/iwd"
        for file in /var/lib/iwd/*.psk /var/lib/iwd/*.8021x /var/lib/iwd/*.open; do
            [[ -f $file ]] && install -m 600 "$file" "$target/var/lib/iwd/"
        done
    fi
    configure_dns
}

# resolved never answers LLMNR or multicast DNS on the network. With
# DNS-over-TLS, every lookup goes encrypted to Quad9 and Cloudflare, and the
# network's own DNS servers are ignored; `eight-dns portal` lifts that for a
# Wi-Fi login page, and `eight-dns strict` restores it.
configure_dns() {
    install_file etc/systemd/resolved.conf.d/eight.conf 644
    ((dot)) || return 0
    install_file etc/systemd/resolved.conf.d/eight-dot.conf 644
    local network
    for network in "$target"/etc/systemd/network/*.network; do
        mkdir -p "$network.d"
        cat >"$network.d/eight-dns.conf" <<'EOF'
# eight: ignore DNS servers from DHCP and router advertisements; all names
# resolve through systemd-resolved's DNS-over-TLS servers.
[DHCPv4]
UseDNS=no

[DHCPv6]
UseDNS=no

[IPv6AcceptRA]
UseDNS=no
EOF
    done
    install_file usr/local/bin/eight-dns 755
}

# Nothing comes in except replies, ping and IPv6 neighbor discovery, DHCPv6
# replies, and SSH from the chosen networks; everything may go out. DHCPv4
# uses raw sockets, which the firewall does not see. The rules are fixed
# (rootfs/etc/nftables.conf); the networks that may reach SSH are the
# members of its ssh_v4 and ssh_v6 sets, in the file eight-ssh also writes.
# The whole is checked with nft, as the new system will read it.
configure_firewall() {
    local net
    install_file etc/nftables.conf 644
    install -d "$target/etc/nftables.d"
    {
        printf '%s\n' '# Networks that may reach SSH; written by eight-ssh (sudo eight-ssh allow/deny).'
        if ((ssh)); then
            while IFS= read -r net; do
                printf 'add element inet filter %s { %s }\n' "$([[ $net == *:* ]] && echo ssh_v6 || echo ssh_v4)" "$net"
            done <<<"$ssh_from"
        fi
    } >"$target/etc/nftables.d/eight-ssh.nft"
    nft -c -I "$target/etc" -f "$target/etc/nftables.conf" >>"$log" 2>&1 || fail 'The firewall rules do not parse.'
}

# SSH: keys only, never root. sshd keeps the first value it reads, and this
# file sorts before 99-archlinux.conf. sshd itself checks the result, with
# host keys made now so the check is real. The server is enabled only if SSH
# was chosen; eight-ssh turns it on or off later.
configure_ssh() {
    install_file etc/ssh/sshd_config.d/30-eight.conf 644
    if ((ssh_password)); then install_file etc/ssh/sshd_config.d/20-eight-password.conf 644; fi
    install_file usr/local/bin/eight-ssh 755
    chroot_run ssh-keygen -A
    chroot_run sshd -t || fail 'The SSH server configuration does not pass sshd -t.'
    # What the first connection from another computer shows, for the last screen.
    ssh_host_fp=$(ssh-keygen -lf "$target/etc/ssh/ssh_host_ed25519_key.pub" | awk '{ print $2 }')
}

# ==== lib/security.sh ====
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

# ==== lib/boot.sh ====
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

# ==== lib/recovery.sh ====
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

# ==== lib/accounts.sh ====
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

# ==== lib/verify.sh ====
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

# ==== lib/prompts.sh ====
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

# ==== rootfs/ and profiles/ ====
eight_asset() {
    case $1 in
        profiles/balanced/cmdline.conf)
            cat <<'EIGHT_ASSET_EOF'
# eight balanced profile: no extra kernel parameters. The kernel's standard
# CPU vulnerability mitigations (mitigations=auto) stay on, and
# init_on_alloc is already the default.
EIGHT_ASSET_EOF
            ;;
        profiles/hardened/cmdline.conf)
            cat <<'EIGHT_ASSET_EOF'
# eight hardened profile: kernel parameters, one per line.

# Memory is wiped when freed, so leftover data cannot be read by a later
# user of the page. Trade-off: about 3 to 5% slower in memory-heavy work.
init_on_free=1

# Kernel object caches are not merged, so one cache overflow cannot reach
# another kind of object. Trade-off: slightly more memory.
slab_nomerge

# Free memory handed out in random order, making heap layouts harder to
# predict.
page_alloc.shuffle=1

# The legacy vsyscall page removed. Trade-off: programs built against glibc
# older than 2.14 (2011) no longer start.
vsyscall=none

# CPU mitigations forced on beyond the automatic choice. Trade-off: slower
# system calls and context switches on affected CPUs.
spectre_v2=on
spec_store_bypass_disable=on
l1d_flush=on
EIGHT_ASSET_EOF
            ;;
        profiles/hardened/fstab.conf)
            cat <<'EIGHT_ASSET_EOF'
# eight hardened profile: no executables in shared memory. Trade-off: some
# programs that place code there (a few games under Wine, some JIT runtimes)
# fail.
tmpfs /dev/shm tmpfs rw,nosuid,nodev,noexec 0 0
EIGHT_ASSET_EOF
            ;;
        rootfs/etc/chrony.conf)
            cat <<'EIGHT_ASSET_EOF'
# eight: authenticated time (NTS) from three independent operators.
server time.cloudflare.com iburst nts
server nts.netnod.se iburst nts
server ptbtime1.ptb.de iburst nts

# Use only NTS-authenticated sources, and only when two of them agree.
authselectmode require
minsources 2

# NTS cookies survive restarts; after a dead CMOS battery, certificates are
# accepted before the clock is right, or time could never be set.
ntsdumpdir /var/lib/chrony
nocerttimecheck 1

driftfile /var/lib/chrony/drift
leapseclist /usr/share/zoneinfo/leap-seconds.list
# Step the clock if it is off by more than a second during the first updates.
makestep 1.0 3
# Keep the hardware clock in UTC in sync.
rtcsync
EIGHT_ASSET_EOF
            ;;
        rootfs/etc/modprobe.d/90-eight-balanced.conf)
            cat <<'EIGHT_ASSET_EOF'
# eight balanced profile: kernel modules a desktop never uses, which a
# program or a plugged-in device could otherwise make the kernel load, and
# which have a history of security bugs. Only modules that still exist in
# Arch's kernel are listed (DCCP, DECnet, IPX, AppleTalk, X.25 and others are
# gone). hfsplus is not blocked: Mac-formatted drives need it.

# Network protocols: SCTP (telephony; WebRTC uses its own in user space),
# RDS and TIPC (cluster messaging), ATM.
install sctp /bin/false
install rds /bin/false
install tipc /bin/false
install atm /bin/false

# The n_hdlc line discipline (CVE-2017-2636).
install n_hdlc /bin/false

# Filesystems from embedded devices and old Macs, which could be mounted from
# a malicious USB stick: cramfs, JFFS2, and HFS (not HFS+).
install cramfs /bin/false
install jffs2 /bin/false
install hfs /bin/false
EIGHT_ASSET_EOF
            ;;
        rootfs/etc/modprobe.d/91-eight-hardened.conf)
            cat <<'EIGHT_ASSET_EOF'
# eight hardened profile, in addition to the balanced list.

# CAN bus (cars and industrial devices) and the 802.15.4 / IEEE1394 stacks.
install can /bin/false
install ieee802154 /bin/false

# FireWire: an old way into memory over DMA. Trade-off: FireWire audio
# interfaces and camcorders stop working.
install firewire_core /bin/false
install firewire_ohci /bin/false
EIGHT_ASSET_EOF
            ;;
        rootfs/etc/nftables.conf)
            cat <<'EIGHT_ASSET_EOF'
#!/usr/bin/nft -f
# eight firewall: nothing comes in except replies, ping and neighbor
# discovery, DHCPv6 replies, and SSH from the networks in the ssh_v4 and
# ssh_v6 sets; everything may go out. The sets' members are in
# /etc/nftables.d/eight-ssh.nft, written by the installer and by eight-ssh.

destroy table inet filter
table inet filter {
  set ssh_v4 {
    type ipv4_addr
    flags interval
    comment "networks that may reach SSH (eight-ssh allow)"
  }
  set ssh_v6 {
    type ipv6_addr
    flags interval
    comment "networks that may reach SSH (eight-ssh allow)"
  }
  chain input {
    type filter hook input priority filter
    policy drop

    ct state invalid drop comment "early drop of invalid connections"
    ct state {established, related} accept comment "replies to this machine's connections"
    iif lo accept comment "loopback"
    meta l4proto { icmp, icmpv6 } accept comment "ping, path MTU and IPv6 neighbor discovery"
    ip saddr @ssh_v4 tcp dport ssh accept comment "SSH from the allowed networks"
    ip6 saddr @ssh_v6 tcp dport ssh accept comment "SSH from the allowed networks"
    ip6 saddr fe80::/10 udp dport dhcpv6-client accept comment "DHCPv6 replies"
    pkttype host limit rate 5/second counter reject with icmpx type admin-prohibited
    counter
  }
  chain forward {
    type filter hook forward priority filter
    policy drop
  }
}

# Relative to /etc; the installer checks the new system's with -I.
include "nftables.d/*.nft"
EIGHT_ASSET_EOF
            ;;
        rootfs/etc/pacman.d/hooks/zz-eight-esp-backup.hook)
            cat <<'EIGHT_ASSET_EOF'
# eight: after every transaction, after mkinitcpio's images (90-...) and
# before snap-pac's snapshot (zz-snap-pac-post): boot entries for the images
# that now exist, then a copy of the EFI partition into /, so each snapshot
# holds boot files matching its kernel modules.
[Trigger]
Operation = Install
Operation = Upgrade
Operation = Remove
Type = Package
Target = *

[Action]
Description = Updating boot entries and copying the boot files into / (eight)...
When = PostTransaction
Exec = /bin/sh -c '/usr/local/bin/eight-boot-entries && /usr/local/bin/eight-esp-backup'
EIGHT_ASSET_EOF
            ;;
        rootfs/etc/snapper/config-templates/eight)
            cat <<'EIGHT_ASSET_EOF'
# eight snapper template, based on snapper's default. snap-pac takes a
# snapshot before and after every pacman transaction; there is no hourly
# timeline. Snapshots live in the @snapshots subvolume, outside @.
SUBVOLUME="/"
FSTYPE="btrfs"
QGROUP=""
SPACE_LIMIT="0.5"
FREE_LIMIT="0.2"
UNIQUE_NUMBERS="yes"

# Members of wheel may list and compare snapshots without sudo.
ALLOW_USERS=""
ALLOW_GROUPS="wheel"
SYNC_ACL="yes"
BACKGROUND_COMPARISON="yes"

# The last ten pacman transactions (a pre and a post snapshot each), and ten
# snapshots marked important, such as the first one; older ones are cleaned
# after an hour.
NUMBER_CLEANUP="yes"
NUMBER_MIN_AGE="3600"
NUMBER_LIMIT="20"
NUMBER_LIMIT_IMPORTANT="10"

TIMELINE_CREATE="no"
TIMELINE_CLEANUP="yes"
TIMELINE_MIN_AGE="3600"
TIMELINE_LIMIT_HOURLY="0"
TIMELINE_LIMIT_DAILY="0"
TIMELINE_LIMIT_WEEKLY="0"
TIMELINE_LIMIT_MONTHLY="0"
TIMELINE_LIMIT_QUARTERLY="0"
TIMELINE_LIMIT_YEARLY="0"

EMPTY_PRE_POST_CLEANUP="yes"
EMPTY_PRE_POST_MIN_AGE="3600"
EIGHT_ASSET_EOF
            ;;
        rootfs/etc/ssh/sshd_config.d/20-eight-password.conf)
            cat <<'EIGHT_ASSET_EOF'
# eight: SSH logins with the user's password as well as keys, chosen at the
# install or with `sudo eight-ssh password on`. sshd keeps the first value it
# reads, so this file sorts before 30-eight.conf and its
# "PasswordAuthentication no". Root still cannot log in, only the allowed
# networks get through the firewall, and pam_faillock locks the account for
# ten minutes after three wrong passwords.
PasswordAuthentication yes
EIGHT_ASSET_EOF
            ;;
        rootfs/etc/ssh/sshd_config.d/30-eight.conf)
            cat <<'EIGHT_ASSET_EOF'
# eight: key-only SSH, no root login.
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
EIGHT_ASSET_EOF
            ;;
        rootfs/etc/sysctl.d/90-eight-balanced.conf)
            cat <<'EIGHT_ASSET_EOF'
# eight balanced security profile (the default): practical protection that
# costs no measurable performance and breaks no desktop software.
#
# Already the default, so not repeated here (checked on Arch's linux kernel
# and systemd's 50-default.conf): kernel.dmesg_restrict=1, unprivileged BPF
# off (kernel.unprivileged_bpf_disabled=2), init_on_alloc, a randomized
# kernel stack offset, loose reverse-path filtering (rp_filter=2, which VPNs
# need), no IPv4 source routing, protected symlinks and hardlinks, and
# kernel.yama.ptrace_scope=1. Unprivileged user namespaces stay on: browser
# and Flatpak sandboxes and bubblewrap need them.

# Kernel addresses hidden from everyone, so exploits cannot read them to get
# around address randomization. Trade-off: perf shows no kernel symbols
# unless this is lowered for a profiling session.
kernel.kptr_restrict = 2

# No new kernel loaded at runtime (kexec); a desktop always reboots instead.
kernel.kexec_load_disabled = 1

# Terminal line disciplines load only for root. Unprivileged users could
# otherwise load rarely used, historically buggy ones (n_hdlc, CVE-2017-2636).
dev.tty.ldisc_autoload = 0

# Stricter than systemd's 1: no opening others' FIFOs and regular files in
# world-writable sticky directories such as /tmp, which blocks file-spoofing
# attacks there.
fs.protected_fifos = 2
fs.protected_regular = 2

# A workstation does not route, so it ignores ICMP redirects, which could
# steer its traffic on a hostile network, and sends none.
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv4.conf.all.secure_redirects = 0
net.ipv4.conf.default.secure_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.default.send_redirects = 0
net.ipv6.conf.all.accept_redirects = 0
net.ipv6.conf.default.accept_redirects = 0

# TIME-WAIT connections cannot be reset by stray packets (RFC 1337).
net.ipv4.tcp_rfc1337 = 1

# The x86-64 maximum of address-space randomization for programs (Arch
# defaults to 28 and 8 bits), at no measurable cost.
vm.mmap_rnd_bits = 32
vm.mmap_rnd_compat_bits = 16
EIGHT_ASSET_EOF
            ;;
        rootfs/etc/sysctl.d/91-eight-hardened.conf)
            cat <<'EIGHT_ASSET_EOF'
# eight hardened security profile: added to the balanced one for people who
# accept compatibility and performance costs for a smaller attack surface.

# io_uring off completely: it has been a large source of kernel bugs.
# Trade-off: programs that use it (some databases, QEMU's io_uring backend,
# newer build tools) fail or fall back to slower paths.
kernel.io_uring_disabled = 2

# BPF: unprivileged use off until the next boot (balanced leaves the kernel's
# default, which root can change), and the JIT hardened for every user.
# Trade-off: BPF-based tracing and some networking tools run slower.
kernel.unprivileged_bpf_disabled = 1
net.core.bpf_jit_harden = 2

# Strict reverse-path filtering: packets must arrive on the interface that
# would be used to reply. Trade-off: breaks asymmetric routing, multi-homed
# setups and some VPNs (such as Tailscale exit nodes).
net.ipv4.conf.all.rp_filter = 1
net.ipv4.conf.default.rp_filter = 1

# No TCP timestamps, which reveal uptime and help fingerprint the machine.
# Trade-off: worse round-trip measurement and no protection against wrapped
# sequence numbers on fast links.
net.ipv4.tcp_timestamps = 0

# Only processes with CAP_SYS_PTRACE may trace others. Trade-off: debuggers
# must start the program they debug, or run as root, to attach.
kernel.yama.ptrace_scope = 2
EIGHT_ASSET_EOF
            ;;
        rootfs/etc/systemd/journald.conf.d/eight.conf)
            cat <<'EIGHT_ASSET_EOF'
# eight: the system journal kept to 200 MB, compressed: several weeks of a
# desktop's logs, enough to trace a problem back.
[Journal]
Compress=yes
SystemMaxUse=200M
EIGHT_ASSET_EOF
            ;;
        rootfs/etc/systemd/network/20-wired.network)
            cat <<'EIGHT_ASSET_EOF'
[Match]
Name=en* eth*

[Network]
DHCP=yes

[DHCPv4]
RouteMetric=100

[IPv6AcceptRA]
RouteMetric=100
EIGHT_ASSET_EOF
            ;;
        rootfs/etc/systemd/network/25-wireless.network)
            cat <<'EIGHT_ASSET_EOF'
[Match]
Name=wl*

[Network]
DHCP=yes
IgnoreCarrierLoss=3s

[DHCPv4]
RouteMetric=600

[IPv6AcceptRA]
RouteMetric=600
EIGHT_ASSET_EOF
            ;;
        rootfs/etc/systemd/resolved.conf.d/eight-dot.conf)
            cat <<'EIGHT_ASSET_EOF'
# eight: every DNS lookup encrypted with DNS-over-TLS, strictly (no plain DNS
# if TLS fails), with the servers' certificate names checked. Quad9 first (no
# IP logging), Cloudflare if it is unreachable: either provider sees the
# names you look up, the network does not. `eight-dns portal` turns this off
# for a Wi-Fi login page; `eight-dns strict` turns it back on.
[Resolve]
DNS=9.9.9.9#dns.quad9.net 149.112.112.112#dns.quad9.net 2620:fe::fe#dns.quad9.net 2620:fe::9#dns.quad9.net
DNS=1.1.1.1#cloudflare-dns.com 1.0.0.1#cloudflare-dns.com 2606:4700:4700::1111#cloudflare-dns.com 2606:4700:4700::1001#cloudflare-dns.com
DNSOverTLS=yes
Domains=~.
FallbackDNS=
EIGHT_ASSET_EOF
            ;;
        rootfs/etc/systemd/resolved.conf.d/eight.conf)
            cat <<'EIGHT_ASSET_EOF'
# eight: no LLMNR or multicast DNS answers on the network (port 5355/5353);
# names resolve through normal DNS only.
[Resolve]
LLMNR=no
MulticastDNS=no
EIGHT_ASSET_EOF
            ;;
        rootfs/etc/systemd/zram-generator.conf)
            cat <<'EIGHT_ASSET_EOF'
# eight: compressed swap in RAM, as large as RAM up to 8 GiB. zswap is off on
# the kernel command line, as it would sit in front of this.
[zram0]
zram-size = min(ram, 8192)
compression-algorithm = zstd
EIGHT_ASSET_EOF
            ;;
        rootfs/etc/xdg/reflector/reflector.conf)
            cat <<'EIGHT_ASSET_EOF'
# eight mirror list, by quality from anywhere: HTTPS mirrors fully synced
# within the last hour, the best 50 by the mirror status score (sync delay and
# reliability), then the 10 fastest from here.
--save /etc/pacman.d/mirrorlist
--protocol https
--completion-percent 100
--delay 1
--score 50
--fastest 10
--sort rate
--download-timeout 5
EIGHT_ASSET_EOF
            ;;
        rootfs/usr/local/bin/eight-boot-entries)
            cat <<'EIGHT_ASSET_EOF'
#!/bin/bash
# eight-boot-entries: one systemd-boot entry per unified kernel image in
# /boot/EFI/eight, so the menu always matches the installed kernels: an
# image added (a new kernel) gets an entry, a removed one loses it. The
# kernels come first, their all-drivers recovery images after them, and the
# default stays on an existing kernel, preferring linux. Runs after every
# pacman transaction, from eight's hook.
set -euo pipefail
boot=/boot images=$boot/EFI/eight entries=$boot/loader/entries
mountpoint -q "$boot" || exit 0
install -d "$entries"

for image in "$images"/*.efi; do
    [[ -f $image ]] || continue
    name=$(basename "$image" .efi)
    if [[ $name == *-fallback ]]; then
        title="eight (${name%-fallback}, recovery: all drivers)" key="eight-2-$name"
    else
        title="eight ($name)" key="eight-1-$name"
    fi
    printf '%s\n' "title    $title" "sort-key $key" "efi      /EFI/eight/$name.efi" >"$entries/eight-$name.conf.new"
    if ! cmp -s "$entries/eight-$name.conf.new" "$entries/eight-$name.conf"; then
        mv "$entries/eight-$name.conf.new" "$entries/eight-$name.conf"
    else
        rm -f "$entries/eight-$name.conf.new"
    fi
done
for entry in "$entries"/eight-*.conf; do
    [[ -f $entry ]] || continue
    name=$(basename "$entry" .conf)
    [[ -f $images/${name#eight-}.efi ]] || rm -f "$entry"
done

# The default entry must exist: linux if present, else the first kernel.
conf=$boot/loader/loader.conf
default=$(sed -n 's/^default[[:space:]]\+//p' "$conf" 2>/dev/null || true)
if [[ -z $default || ! -f $entries/$default ]]; then
    if [[ -f $entries/eight-linux.conf ]]; then
        default=eight-linux.conf
    else
        default=$(find "$entries" -name 'eight-*.conf' ! -name '*-fallback.conf' -printf '%f\n' | sort | head -n 1)
    fi
    [[ -n $default ]] || exit 0
    if grep -q '^default' "$conf" 2>/dev/null; then
        sed -i "s/^default.*/default $default/" "$conf"
    else
        printf 'default %s\n' "$default" >>"$conf"
    fi
fi
EIGHT_ASSET_EOF
            ;;
        rootfs/usr/local/bin/eight-dns)
            cat <<'EIGHT_ASSET_EOF'
#!/bin/bash
# eight-dns: switch between strict DNS-over-TLS and the network's own DNS.
#
#   eight-dns portal   use the network's DNS, unencrypted, for a Wi-Fi login
#                      page (hotels, cafes, trains); the network sees lookups
#   eight-dns strict   back to encrypted DNS only (Quad9, then Cloudflare)
#   eight-dns status   which one is in use
#
# Installed by eight-install. The portal mode is a drop-in sorting after
# eight's own files, so removing it restores them exactly.
set -euo pipefail

resolved=/etc/systemd/resolved.conf.d/zz-eight-portal.conf
networks=(/etc/systemd/network/*.network)

restart() { systemctl restart systemd-networkd.service systemd-resolved.service; }

case ${1:-status} in
    portal)
        ((EUID == 0)) || exec sudo "$0" "$@"
        printf '%s\n' '# eight-dns portal: the network'"'"'s DNS, unencrypted. Remove with: eight-dns strict' \
            '[Resolve]' 'DNSOverTLS=no' 'DNS=' 'Domains=' >"$resolved"
        for network in "${networks[@]}"; do
            mkdir -p "$network.d"
            printf '%s\n' '# eight-dns portal' '[DHCPv4]' 'UseDNS=yes' '' '[DHCPv6]' 'UseDNS=yes' '' \
                '[IPv6AcceptRA]' 'UseDNS=yes' >"$network.d/zz-eight-portal.conf"
        done
        restart
        # networkd asks DHCP for the network's DNS server again; wait for it.
        for _ in $(seq 20); do
            resolvectl dns 2>/dev/null | grep -qE ':[[:space:]]*[0-9a-f]' && break
            sleep 0.5
        done
        printf '%s\n' "DNS now uses the network's servers, unencrypted. Log in to the Wi-Fi page, then run: eight-dns strict"
        ;;
    strict)
        ((EUID == 0)) || exec sudo "$0" "$@"
        rm -f "$resolved"
        for network in "${networks[@]}"; do rm -f "$network.d/zz-eight-portal.conf"; done
        restart
        printf '%s\n' 'DNS is encrypted again (DNS-over-TLS, strict).'
        ;;
    status)
        if [[ -e $resolved ]]; then
            printf '%s\n' "portal: the network's DNS, unencrypted (eight-dns strict to end it)"
        else
            printf '%s\n' 'strict: DNS-over-TLS only'
        fi
        resolvectl status 2>/dev/null | grep -E 'DNSOverTLS|Current DNS Server' | head -n 2 || true
        ;;
    *) printf '%s\n' 'Usage: eight-dns portal|strict|status' >&2; exit 2 ;;
esac
EIGHT_ASSET_EOF
            ;;
        rootfs/usr/local/bin/eight-esp-backup)
            cat <<'EIGHT_ASSET_EOF'
#!/bin/bash
# eight-esp-backup: keep a copy of the EFI partition (/boot) in /.esp-backup,
# inside the root subvolume, so every snapshot of / also holds the boot files
# (kernels, unified kernel images, systemd-boot) matching its kernel modules.
# eight-rollback puts them back. A pacman hook runs this after every
# transaction: after mkinitcpio rebuilds the images (90-...) and before
# snap-pac's snapshot (zz-snap-pac-post); run it by hand after changing
# /boot outside pacman.
set -euo pipefail
src=/boot dst=/.esp-backup
mountpoint -q "$src" || exit 0
install -d -m 700 "$dst"
# Only changed files are written, so unchanged images stay shared between
# snapshots instead of taking space in each.
(cd "$src" && find . -type f -print0) | while IFS= read -r -d '' file; do
    if ! cmp -s "$src/$file" "$dst/$file"; then install -D -m 600 "$src/$file" "$dst/$file"; fi
done
# Files gone from /boot leave the copy too.
(cd "$dst" && find . -type f -print0) | while IFS= read -r -d '' file; do
    [[ -e $src/$file ]] || rm -f "$dst/$file"
done
find "$dst" -mindepth 1 -type d -empty -delete
EIGHT_ASSET_EOF
            ;;
        rootfs/usr/local/bin/eight-rollback)
            cat <<'EIGHT_ASSET_EOF'
#!/bin/bash
# eight-rollback: return the system (the @ subvolume) to a snapper snapshot,
# together with the boot files that match it.
#
#   eight-rollback list       the snapshots: number, type, date, description
#   eight-rollback NUMBER     roll back to snapshot NUMBER, then reboot
#
# From the Arch ISO, when the system no longer starts:
#   cryptsetup open /dev/disk/by-uuid/LUKS-UUID cryptroot
#   mount -o subvolid=5 /dev/mapper/cryptroot /mnt
#   bash /mnt/@/usr/local/bin/eight-rollback --offline /dev/mapper/cryptroot list
#   bash /mnt/@/usr/local/bin/eight-rollback --offline /dev/mapper/cryptroot NUMBER
#
# What happens: the current @ is renamed @.before-rollback-TIME (kept, not
# deleted), a writable copy of the snapshot becomes the new @, and the EFI
# partition gets the boot files saved inside that snapshot (/.esp-backup,
# kept by eight-esp-backup after every pacman transaction), so the kernel,
# its unified images and its modules match again. /home, /var/log and the
# package cache are separate subvolumes and stay as they are. Snapshots are
# not backups: they live on the same disk.
set -euo pipefail

die() { printf 'eight-rollback: %s\n' "$*" >&2; exit 1; }
((EUID == 0)) || exec sudo "$0" "$@"

offline=0 device=
if [[ ${1-} == --offline ]]; then
    offline=1 device=${2-}
    [[ -b $device ]] || die '--offline needs the opened LUKS device, such as /dev/mapper/cryptroot.'
    shift 2
fi
what=${1-}
[[ $what == list || $what =~ ^[0-9]+$ ]] ||
    die 'usage: eight-rollback list | NUMBER   (from the ISO: --offline /dev/mapper/cryptroot list | NUMBER)'

work=$(mktemp -d /run/eight-rollback.XXXXXX)
cleanup() {
    for dir in "$work/root/boot" "$work/root" "$work/esp" "$work/top"; do
        mountpoint -q "$dir" && umount -R "$dir"
    done
    rm -rf --one-file-system "$work"
}
trap cleanup EXIT

btrfs_dev=$device
((offline)) || btrfs_dev=$(findmnt -no SOURCE / | sed 's/\[.*//')
mkdir "$work/top" "$work/esp" "$work/root"
mount -o subvolid=5 "$btrfs_dev" "$work/top"
top=$work/top
[[ -d $top/@ && -d $top/@snapshots ]] || die "$btrfs_dev does not have eight's layout (@ and @snapshots)."

field() { sed -n "s:.*<$1>\\(.*\\)</$1>.*:\\1:p" "$2" | head -n 1; }

if [[ $what == list ]]; then
    printf '%6s  %-6s  %-19s  %s\n' number type date description
    for info in "$top"/@snapshots/*/info.xml; do
        [[ -f $info ]] || continue
        printf '%6s  %-6s  %-19s  %s\n' "$(field num "$info")" "$(field type "$info")" \
            "$(field date "$info")" "$(field description "$info")"
    done | sort -n
    exit 0
fi

snapshot=$top/@snapshots/$what/snapshot
info=$top/@snapshots/$what/info.xml
[[ -d $snapshot && -f $info ]] || die "There is no snapshot $what; see: eight-rollback list"
[[ -d $snapshot/.esp-backup/EFI ]] ||
    die "Snapshot $what holds no copy of the boot files (/.esp-backup), so its kernel could not be matched; choose a later one."

printf 'Roll back to snapshot %s (%s, %s, %s)?\n' "$what" "$(field type "$info")" "$(field date "$info")" "$(field description "$info")"
printf '%s\n' 'The current system is kept as @.before-rollback-TIME. /home is not changed.'
read -r -p 'Type yes to continue: ' answer
[[ $answer == yes ]] || die 'Nothing was changed.'

# The EFI partition: /boot on the running system; from the ISO, the EFI
# partition on the same disk as the LUKS partition.
if ((offline)); then
    disk=$(lsblk -nsrpo NAME,TYPE "$btrfs_dev" | awk '$2 == "disk" { print $1; exit }')
    esp_dev=$(lsblk -lnpo NAME,PARTTYPE "$disk" | awk 'tolower($2) == "c12a7328-f81f-11d2-ba4b-00a0c93ec93b" { print $1; exit }')
    [[ -b $esp_dev ]] || die "No EFI partition found on $disk."
    mount "$esp_dev" "$work/esp"
    esp=$work/esp
else
    mountpoint -q /boot || die '/boot (the EFI partition) is not mounted.'
    esp=/boot
fi

stamp=$(date +%Y%m%d-%H%M%S)
mv "$top/@" "$top/@.before-rollback-$stamp"
btrfs subvolume snapshot "$snapshot" "$top/@" >/dev/null

# eight's boot files on the EFI partition become the snapshot's: its images,
# entries, kernels and systemd-boot. Files of a kernel the snapshot does not
# have are removed.
backup=$top/@/.esp-backup
rm -rf "${esp:?}/EFI/eight" "$esp/loader/entries"
rm -f "$esp"/vmlinuz-* "$esp"/initramfs-*.img
cp -r --no-preserve=mode "$backup/." "$esp/"
sync

# With Secure Boot, the restored images must carry this machine's signature.
if [[ -d $top/@/var/lib/sbctl/keys ]]; then
    if ((offline)); then
        mount -o subvol=@ "$btrfs_dev" "$work/root"
        mount --bind "$esp" "$work/root/boot"
        arch-chroot "$work/root" sbctl sign-all
    else
        sbctl sign-all
    fi
fi

printf '\n%s\n' "Rolled back to snapshot $what. Reboot to start it."
printf '%s\n' "The previous system is kept as @.before-rollback-$stamp. Once the restored one works, remove it:"
printf '%s\n' "  sudo mount -o subvolid=5 $btrfs_dev /mnt && sudo btrfs subvolume delete /mnt/@.before-rollback-$stamp && sudo umount /mnt"
EIGHT_ASSET_EOF
            ;;
        rootfs/usr/local/bin/eight-ssh)
            cat <<'EIGHT_ASSET_EOF'
#!/usr/bin/env bash
# eight-ssh, by eightharsh: SSH logins after the install. Logins stay as the
# installer made them: never root, only from the networks allowed here, and
# with a key (or, if turned on, the user's password).
#
#   eight-ssh                           what is allowed now
#   eight-ssh add-key KEY|FILE|URL      let a public key log in as you
#   eight-ssh remove-key FINGERPRINT    stop it
#   sudo eight-ssh allow [NETWORK...]   let networks reach SSH (none given: this one)
#   sudo eight-ssh deny NETWORK...      stop them
#   sudo eight-ssh password on | off    also accept your password, or keys only
#   sudo eight-ssh on | off             start or stop the SSH server
#
# Keys belong to the user who runs it (with sudo, the user who ran sudo);
# networks are the firewall's ssh_v4 and ssh_v6 sets, kept in one file.
set -Eeuo pipefail

elements=/etc/nftables.d/eight-ssh.nft
password_conf=/etc/ssh/sshd_config.d/20-eight-password.conf
user=${SUDO_USER:-$(id -un)}
home=$(getent passwd "$user" | cut -d: -f6)
keys=$home/.ssh/authorized_keys

fail() { printf 'eight-ssh: %s\n' "$1" >&2; exit 1; }
need_root() { ((EUID == 0)) || fail "run it with sudo: sudo eight-ssh $*"; }

# Networks in their normal form (host bits cleared), one per line, or a
# failure; a /0 network, the whole internet, is refused. The same rules as
# the installer's.
normalize() {
    python3 -I - "$@" <<'EOF'
import ipaddress, sys
nets = [n for a in sys.argv[1:] for n in a.replace(",", " ").split()]
if not nets:
    sys.exit(1)
for n in nets:
    try:
        net = ipaddress.ip_network(n, strict=False)
    except ValueError:
        sys.exit(f"eight-ssh: not a network: {n} (give one such as 192.168.1.0/24)")
    if "/" not in n:
        sys.exit(f"eight-ssh: {n} needs its size, such as {n}/24")
    if net.prefixlen == 0:
        sys.exit("eight-ssh: refusing the whole internet")
    print(net)
EOF
}

# The IPv4 network of the interface with the default route.
this_network() {
    local dev cidr
    dev=$(ip -4 route show default | awk '{ print $5; exit }')
    [[ -n $dev ]] || fail 'no network connection to take the network from; name one.'
    cidr=$(ip -4 -o addr show dev "$dev" | awk '{ print $4; exit }')
    normalize "$cidr"
}

networks() {
    [[ -r $elements ]] || return 0
    sed -n 's/^add element inet filter ssh_v[46] { \(.*\) }$/\1/p' "$elements"
}

# Write the set members, check the whole firewall with them, and load it;
# the old file comes back if the check fails.
write_networks() {  # write_networks NETWORK...
    local new net
    new=$(mktemp "$elements.XXXXXX")
    {
        printf '%s\n' '# Networks that may reach SSH; written by eight-ssh (sudo eight-ssh allow/deny).'
        for net in "$@"; do
            printf 'add element inet filter %s { %s }\n' "$([[ $net == *:* ]] && echo ssh_v6 || echo ssh_v4)" "$net"
        done
    } >"$new"
    chmod 644 "$new"
    [[ -e $elements ]] && cp -p -- "$elements" "$elements.before"
    mv -- "$new" "$elements"
    if ! nft -c -f /etc/nftables.conf; then
        if [[ -e $elements.before ]]; then mv -- "$elements.before" "$elements"; else rm -f -- "$elements"; fi
        fail 'the firewall did not accept that; nothing was changed.'
    fi
    rm -f -- "$elements.before"
    nft -f /etc/nftables.conf
}

# A public key on each line, checked by ssh-keygen; prints the fingerprints.
fingerprints() {  # fingerprints < KEYS
    local line out
    while IFS= read -r line; do
        [[ -z $line || $line == \#* ]] && continue
        out=$(ssh-keygen -lf - <<<"$line" 2>/dev/null) || fail "not an SSH public key: ${line:0:40}..."
        printf '%s\n' "$out"
    done
}

# The connection this command came in on, if it is SSH.
my_address() { [[ -n ${SSH_CONNECTION:-} ]] && printf '%s\n' "${SSH_CONNECTION%% *}"; }

# Whether ADDRESS is inside any of the NETWORKS.
inside() {  # inside ADDRESS NETWORK...
    python3 -I -c 'import ipaddress, sys
a = ipaddress.ip_address(sys.argv[1])
sys.exit(not any(a in ipaddress.ip_network(n) for n in sys.argv[2:]))' "$@"
}

status() {
    local list
    printf 'SSH server: %s, %s at boot\n' "$(systemctl is-active sshd 2>/dev/null || true)" "$(systemctl is-enabled sshd 2>/dev/null || true)"
    list=$(networks)
    printf 'Networks allowed through the firewall: %s\n' "${list:-none}"
    printf 'Keys that may log in as %s:\n' "$user"
    if [[ -s $keys ]]; then fingerprints <"$keys" | sed 's/^/  /'; else printf '  none\n'; fi
    printf 'This computer (what the first connection shows):\n'
    if [[ -r /etc/ssh/ssh_host_ed25519_key.pub ]]; then
        ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub | awk '{ print "  " $2, $NF }'
    fi
    if [[ -e $password_conf ]]; then
        printf 'Logins: a key or the password (three wrong ones lock the account for ten minutes); never root.\n'
    else
        printf 'Logins: a key only, never a password, never root.\n'
    fi
}

add_key() {  # add_key KEY|FILE|URL
    local text found fp answer
    case $1 in
        https://*) text=$(curl -fsS --max-time 15 -- "$1") || fail "could not fetch $1" ;;
        http://*) fail 'fetch keys over https only.' ;;
        ssh-* | ecdsa-* | sk-*) text=$1 ;;
        *) [[ -r $1 ]] || fail "no such key, file or https address: $1"; text=$(<"$1") ;;
    esac
    found=$(fingerprints <<<"$text")
    [[ -n $found ]] || fail 'no public key found there.'
    printf 'These keys will be able to log in as %s:\n' "$user"
    printf '%s\n' "$found" | sed 's/^/  /'
    printf 'Compare with the other computer (ssh-keygen -lf ~/.ssh/id_ed25519.pub). Allow them? [y/N] '
    read -r answer
    [[ $answer == [yY]* ]] || fail 'nothing was changed.'
    install -d -m 700 -o "$user" -g "$(id -gn "$user")" -- "$home/.ssh"
    [[ -e $keys ]] || install -m 600 -o "$user" -g "$(id -gn "$user")" /dev/null "$keys"
    # Each key once: one already in the file is left as it is.
    grep -v '^[[:space:]]*\(#\|$\)' <<<"$text" | while IFS= read -r line; do
        fp=$(ssh-keygen -lf - <<<"$line" | awk '{ print $2 }')
        if [[ -s $keys ]] && fingerprints <"$keys" | awk '{ print $2 }' | grep -qxF -- "$fp"; then
            printf 'Already allowed: %s\n' "$fp"
        else
            printf '%s\n' "$line" >>"$keys"
        fi
    done
    printf 'Keys allowed for %s.\n' "$user"
}

remove_key() {  # remove_key FINGERPRINT
    local kept line removed=0
    [[ -s $keys ]] || fail 'no keys are allowed.'
    kept=$(mktemp "$keys.XXXXXX")
    while IFS= read -r line; do
        if [[ -n $line && $line != \#* ]] && [[ $(ssh-keygen -lf - <<<"$line" 2>/dev/null | awk '{ print $2 }') == "$1" ]]; then
            removed=1
            continue
        fi
        printf '%s\n' "$line"
    done <"$keys" >"$kept"
    ((removed)) || { rm -f -- "$kept"; fail "no allowed key has the fingerprint $1 (see: eight-ssh)."; }
    chmod 600 "$kept"
    chown "$user:$(id -gn "$user")" "$kept"
    mv -- "$kept" "$keys"
    printf 'Removed: %s\n' "$1"
}

allow() {  # allow [NETWORK...]
    need_root allow
    local -a current new
    local given
    mapfile -t current < <(networks)
    if (($#)); then given=$(normalize "$@") || exit 1; else given=$(this_network); fi
    mapfile -t new <<<"$given"
    mapfile -t new < <(printf '%s\n' "${current[@]}" "${new[@]}" | awk 'NF && !seen[$0]++')
    write_networks "${new[@]}"
    printf 'Networks allowed: %s\n' "${new[*]}"
}

deny() {  # deny NETWORK...
    need_root deny
    (($#)) || fail 'name the networks to stop, such as: sudo eight-ssh deny 192.168.1.0/24'
    local -a current gone kept
    local net address answer given
    mapfile -t current < <(networks)
    given=$(normalize "$@") || exit 1
    mapfile -t gone <<<"$given"
    for net in "${current[@]}"; do
        printf '%s\n' "${gone[@]}" | grep -qxF -- "$net" || kept+=("$net")
    done
    ((${#kept[@]} < ${#current[@]})) || fail "not allowed now: ${gone[*]}"
    address=$(my_address || true)
    if [[ -n $address ]] && ! { ((${#kept[@]})) && inside "$address" "${kept[@]}"; }; then
        printf 'You are connected from %s: after this, new SSH logins from there are refused (this one stays). Go on? [y/N] ' "$address"
        read -r answer
        [[ $answer == [yY]* ]] || fail 'nothing was changed.'
    fi
    write_networks "${kept[@]}"
    printf 'Networks allowed: %s\n' "${kept[*]:-none}"
}

# The same file the installer writes; it sorts before 30-eight.conf, and
# sshd keeps the first value it reads.
password() {  # password on|off
    need_root password "$1"
    case $1 in
        on)
            if [[ -e $password_conf ]]; then printf '%s\n' 'Already on: password logins'; return; fi
            # shellcheck disable=SC2016 # the backquotes are text in the file's comment
            printf '%s\n' '# eight: SSH logins with the user'"'"'s password as well as keys, chosen at the' \
                '# install or with `sudo eight-ssh password on`. sshd keeps the first value it' \
                '# reads, so this file sorts before 30-eight.conf and its' \
                '# "PasswordAuthentication no". Root still cannot log in, only the allowed' \
                '# networks get through the firewall, and pam_faillock locks the account for' \
                '# ten minutes after three wrong passwords.' \
                'PasswordAuthentication yes' | install -m 644 /dev/stdin "$password_conf"
            ;;
        off)
            if [[ ! -e $password_conf ]]; then printf '%s\n' 'Already off: password logins'; return; fi
            [[ -s $keys ]] || ! systemctl is-enabled --quiet sshd ||
                fail "no key may log in as $user: with passwords off, nobody could; first: eight-ssh add-key ..."
            rm -- "$password_conf"
            ;;
        *) fail 'usage: sudo eight-ssh password on|off' ;;
    esac
    if ! sshd -t; then
        [[ $1 == on ]] && rm -f -- "$password_conf"
        fail 'the SSH server configuration does not pass sshd -t; nothing was changed.'
    fi
    systemctl try-reload-or-restart sshd
    if [[ $1 == on ]]; then
        printf '%s\n' 'Password logins are on (from the allowed networks; three wrong ones lock the account for ten minutes).'
    else
        printf '%s\n' 'Password logins are off: keys only.'
    fi
}

on() {
    need_root on
    [[ -s $keys || -e $password_conf ]] ||
        fail "no key may log in as $user yet; first: eight-ssh add-key KEY|FILE|URL (or sudo eight-ssh password on)"
    [[ -n $(networks) ]] || fail 'no network may reach SSH yet; first: sudo eight-ssh allow (this network) or allow NETWORK'
    [[ -e /etc/ssh/sshd_config.d/30-eight.conf ]] || fail '/etc/ssh/sshd_config.d/30-eight.conf is missing; logins would not be key-only.'
    sshd -t || fail 'the SSH server configuration does not pass sshd -t.'
    systemctl enable --now sshd
    printf 'SSH is on: from %s, %s, as %s.\n' "$(networks | paste -sd ' ' -)" \
        "$([[ -e $password_conf ]] && echo 'with a key or the password' || echo 'with a key')" "$user"
    ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub | awk '{ print "The first connection should show " $2 }'
}

off() {
    need_root off
    systemctl disable --now sshd
    printf '%s\n' 'SSH is off (connections already open stay until they end).'
}

case ${1-status} in
    status) status ;;
    add-key) (($# == 2)) || fail 'usage: eight-ssh add-key KEY|FILE|URL'; add_key "$2" ;;
    remove-key) (($# == 2)) || fail 'usage: eight-ssh remove-key FINGERPRINT'; remove_key "$2" ;;
    allow) shift; allow "$@" ;;
    deny) shift; deny "$@" ;;
    password) (($# == 2)) || fail 'usage: sudo eight-ssh password on|off'; password "$2" ;;
    on) on ;;
    off) off ;;
    -h | --help | help) sed -n '2,16s/^# \{0,1\}//p' "$0" ;;
    *) fail "unknown command: $1 (see: eight-ssh help)" ;;
esac
EIGHT_ASSET_EOF
            ;;
        *) fail "Missing part of the installer: $1" ;;
    esac
}

steps=(
    'Fastest mirrors and signing keys'
    'Disk, encryption and recovery key'
    'Btrfs subvolumes'
    'Base system'
    'Language, network and pacman'
    'Firewall, security profile, time and swap'
    'Unified kernel images and boot loader'
    'Accounts'
    'Snapshots and rollback'
    'Verifying the installed system'
    'Finishing'
)

# The recovery key, right after it is made: written down and confirmed before
# the install goes on.
# in_progress is read by the terminal-resize trap in lib/ui.sh.
# shellcheck disable=SC2034
show_recovery_key() {
    in_progress=0
    printf '\e[?25h' >/dev/tty
    while :; do
        screen 'Recovery key'
        explain 'If the disk passphrase is ever forgotten, this key unlocks the disk at the same prompt. Write it on paper, dashes included, and keep it away from the computer. It is not saved anywhere and is not shown again.'
        box "$c_warn" '' "$bold$c_text$recovery_key$reset" ''
        blank
        say 'Type its first group to confirm you wrote it down.'
        blank
        [[ $(ask 'the first eight letters') == "${recovery_key%%-*}" ]] && break
        notice='That is not the first group; check what you wrote down.'
    done
    forget recovery_key
    in_progress=1
    progress_draw
}

finish() {
    # Last, because arch-chroot needs the ISO's resolv.conf until here.
    ln -sf ../run/systemd/resolve/stub-resolv.conf "$target/etc/resolv.conf"
    cp "$log" "$target/var/log/eight-install.log"
    chmod 600 "$target/var/log/eight-install.log"
    sync
    run umount -R "$target"
    we_mounted=0
    run cryptsetup close "$mapper"
    we_opened=0
}

# in_progress is read by the terminal-resize trap in lib/ui.sh.
# shellcheck disable=SC2034
done_screen() {
    in_progress=0
    printf '\e[?25h' >/dev/tty
    screen 'Installed and verified'
    show_verification
    blank
    say "${bold}Next${reset}"
    say "1  Remove the USB stick and reboot: ${c_focus}reboot${reset}"
    say "2  Enter the disk passphrase, then log in as $username."
    if ((wifi)); then say "   ${c_muted}Wi-Fi not joined on the ISO: iwctl station wlan0 connect NAME${reset}"; fi
    say '3  Back up the LUKS header to a USB stick (it must live off this disk):'
    say "   ${c_muted}sudo cryptsetup luksHeaderBackup /dev/disk/by-uuid/$luks_uuid \\${reset}"
    say "   ${c_muted}    --header-backup-file /run/media/$username/USB/$hostname-luks-header.img${reset}"
    if ((secure_boot && !sb_enroll)); then
        say "4  Secure Boot: put the firmware in setup mode, boot, run ${c_focus}sudo sbctl enroll-keys -m${reset}, then turn Secure Boot on."
    fi
    if ((ssh_later)); then
        say "   ${c_muted}SSH is off until a key is added: eight-ssh add-key https://github.com/NAME.keys (or a .pub file),${reset}"
        say "   ${c_muted}then sudo eight-ssh on. The first connection must show${reset}"
        say "   ${c_focus}$ssh_host_fp${reset}"
    elif ((ssh)); then
        say "   ${c_muted}SSH: the first connection asks you to trust this computer; it must show${reset}"
        say "   ${c_focus}$ssh_host_fp${reset}"
    fi
    say "$( ((secure_boot && !sb_enroll)) && echo 5 || echo 4)  Get eight's desktop and run its installer:"
    say "   ${c_muted}git clone https://github.com/eightharsh/eight-desktop ~/eight && ~/eight/setup${reset}"
    say "${c_muted}Undo a bad update: eight-rollback list, then eight-rollback NUMBER. SSH later: eight-ssh.${reset}"
    blank
}

main() {
    trap on_exit EXIT
    preflight
    ui_setup
    ask_everything
    progress_start
    task 0 mirrors_and_keyring
    task 1 disk_and_encryption
    show_recovery_key
    task 2 make_btrfs
    task 3 install_base
    task 4 language_and_network
    task 5 security_and_upkeep
    task 6 boot
    task 7 accounts
    task 8 configure_snapshots
    task 9 verify_install
    baseline_snapshot >>"$log" 2>&1
    task 10 finish
    done_screen
}

main "$@"
