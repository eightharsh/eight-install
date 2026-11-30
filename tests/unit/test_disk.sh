#!/usr/bin/env bash
# disk_classify against an invented machine with every kind of disk that
# must or must not be offered.
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
source "$repo/lib/disk.sh"

json=$(<"$here/fixtures/machine.json")
min=$((32 * 1024 * 1024 * 1024))
out=$(disk_classify "$json" "$min" /dev/sdi)
reason() { awk -F'\t' -v d="$1" '$1 == d { print $7 }' <<<"$out"; }

check 'ventoy stick'          'installation media'                              "$(reason /dev/sda)"
check 'unmounted data disk'   ''                                                "$(reason /dev/sdb)"
check 'swap in use'           'in use: swap'                                    "$(reason /dev/sdc)"
check 'open luks volume'      'in use: an open encrypted volume, LVM or RAID'   "$(reason /dev/sdd)"
check 'raid member'           'in use: an open encrypted volume, LVM or RAID'   "$(reason /dev/sde)"
check 'too small'             'smaller than 32 GiB'                             "$(reason /dev/sdf)"
check 'read-only'             'read-only'                                       "$(reason /dev/sdg)"
check 'iso-hybrid stick'      'installation media'                              "$(reason /dev/sdh)"
check 'live disk by mount'    'the USB stick this installer runs from'          "$(reason /dev/sdi)"
check 'zram is never offered' 'not a disk to install to'                        "$(reason /dev/zram0)"
check 'old system disk'       ''                                                "$(reason /dev/nvme0n1)"
check 'loop devices skipped'  '0'                                               "$(grep -c loop0 <<<"$out" || true)"
check 'model trimmed'         'SanDisk Ultra'                                   "$(awk -F'\t' '$1 == "/dev/sda" { print $3 }' <<<"$out")"
check 'serial kept'           '2311E6'                                          "$(awk -F'\t' '$1 == "/dev/nvme0n1" { print $4 }' <<<"$out")"
check 'usable count'          '2'                                               "$(awk -F'\t' '$7 == ""' <<<"$out" | wc -l | tr -d ' ')"

printf 'disk: %d passed, %d failed\n' "$passed" "$failed"
((failed == 0))
