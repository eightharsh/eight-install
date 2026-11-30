# shellcheck shell=bash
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
