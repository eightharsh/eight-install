#!/usr/bin/env bash
# Networks, names, and the kernel command line built from the profiles.
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
fail() { printf '%s\n' "$1" >&2; return 1; }
source "$repo/lib/network.sh"
source "$repo/lib/accounts.sh"
source "$repo/lib/security.sh"
eight_asset() { cat "$repo/$1"; }

net() { local out; out=$(cidr_normalize "$1" 2>/dev/null) || { printf 'refused'; return; }; paste -sd ' ' - <<<"$out"; }
check 'ipv4 host bits cleared'   '10.0.0.0/24'                  "$(net 10.0.0.104/24)"
check 'two networks, comma'      '192.168.1.0/24 fd00::/64'     "$(net '192.168.1.0/24, fd00::1/64')"
check 'octet out of range'       'refused'                      "$(net 10.0.0.300/24)"
check 'prefix out of range'      'refused'                      "$(net 10.0.0.0/33)"
check 'no prefix'                'refused'                      "$(net 10.0.0.1)"
check 'whole internet'           'refused'                      "$(net 0.0.0.0/0)"
check 'whole ipv6 internet'      'refused'                      "$(net ::/0)"
check 'garbage'                  'refused'                      "$(net 'ssh; rm -rf /')"
check 'empty'                    'refused'                      "$(net '')"

printf 'root:x:0:0::/root:/bin/bash\nbin:x:1:1::/:/usr/bin/nologin\nhttp:x:33:33::/srv/http:/usr/bin/nologin\n' >"$here/.passwd"
printf 'root:x:0:\nwheel:x:998:\naudio:x:995:\n' >"$here/.group"
user() { valid_username "$1" "$here/.passwd" "$here/.group" && echo ok || echo refused; }
check 'normal user'              'ok'      "$(user eightharsh)"
check 'underscore start'         'ok'      "$(user _svc)"
check 'system account bin'       'refused' "$(user bin)"
check 'system account http'      'refused' "$(user http)"
check 'existing group wheel'     'refused' "$(user wheel)"
check 'root'                     'refused' "$(user root)"
check 'systemd- prefix'          'refused' "$(user systemd-x)"
check 'uppercase'                'refused' "$(user Harsh)"
check 'digit start'              'refused' "$(user 8harsh)"
check 'too long'                 'refused' "$(user aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa)"
rm -f "$here/.passwd" "$here/.group"

host() { valid_hostname "$1" && echo ok || echo refused; }
check 'host name'                'ok'      "$(host littleroot)"
check 'host with dash'           'ok'      "$(host little-root)"
check 'single char host'         'ok'      "$(host a)"
check 'trailing dash'            'refused' "$(host littleroot-)"
check 'leading dash'             'refused' "$(host -littleroot)"
check 'uppercase host'           'refused' "$(host Littleroot)"
check 'dot in host'              'refused' "$(host little.root)"

luks_uuid=1111-2222 secure_boot=0
nvidia_gpu() { return 1; }
profile=balanced
check 'balanced cmdline' \
    'rd.luks.name=1111-2222=cryptroot root=/dev/mapper/cryptroot rootflags=subvol=@ rw zswap.enabled=0' \
    "$(kernel_cmdline)"
profile=hardened
check 'hardened, no secure boot: no lockdown' \
    'rd.luks.name=1111-2222=cryptroot root=/dev/mapper/cryptroot rootflags=subvol=@ rw zswap.enabled=0 init_on_free=1 slab_nomerge page_alloc.shuffle=1 vsyscall=none spectre_v2=on spec_store_bypass_disable=on l1d_flush=on' \
    "$(kernel_cmdline)"
secure_boot=1
check 'hardened with secure boot: lockdown' 'yes' "$([[ $(kernel_cmdline) == *' lockdown=integrity' ]] && echo yes || echo no)"
nvidia_gpu() { return 0; }
check 'hardened, secure boot, nvidia: no lockdown' 'no' "$([[ $(kernel_cmdline) == *lockdown* ]] && echo yes || echo no)"

printf 'validation: %d passed, %d failed\n' "$passed" "$failed"
((failed == 0))
