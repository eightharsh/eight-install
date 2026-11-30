#!/usr/bin/env bash
# Bundle main.sh, lib/, rootfs/ and profiles/ into the single install.sh that
# is fetched from the ISO. Edit the parts, then run this.
#
#   ./build.sh          write install.sh
#   ./build.sh --check  fail if install.sh is not what the parts build
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")"

parts=(common ui preflight disk encryption filesystem packages network security boot recovery accounts verify prompts)
# Every file in rootfs/ (installed at the same path) and profiles/ (fragments).
mapfile -t assets < <(find rootfs profiles -type f ! -name .DS_Store | LC_ALL=C sort)

bundle() {
    local in_sources=0 line part asset
    while IFS= read -r line; do
        if [[ $line == '# BEGIN SOURCES'* ]]; then
            in_sources=1
            printf '%s\n' '# ---- Bundled by build.sh from lib/, rootfs/ and profiles/; edit those, not this. ----'
            for part in "${parts[@]}"; do
                printf '\n# ==== lib/%s.sh ====\n' "$part"
                grep -v '^# shellcheck shell=bash$' "lib/$part.sh"
            done
            printf '\n# ==== rootfs/ and profiles/ ====\n'
            printf '%s\n' 'eight_asset() {' '    case $1 in'
            for asset in "${assets[@]}"; do
                grep -q '^EIGHT_ASSET_EOF$' "$asset" && { printf 'build.sh: %s contains the delimiter\n' "$asset" >&2; exit 1; }
                printf '        %s)\n            cat <<'"'"'EIGHT_ASSET_EOF'"'"'\n' "$asset"
                cat "$asset"
                printf '%s\n' 'EIGHT_ASSET_EOF' '            ;;'
            done
            printf '%s\n' '        *) fail "Missing part of the installer: $1" ;;' '    esac' '}'
            continue
        fi
        if ((in_sources)); then
            [[ $line == '# END SOURCES'* ]] && in_sources=0
            continue
        fi
        printf '%s\n' "$line"
    done <main.sh
}

if [[ ${1-} == --check ]]; then
    diff -q <(bundle) install.sh >/dev/null || { printf '%s\n' 'install.sh is out of date: run ./build.sh' >&2; exit 1; }
    printf '%s\n' 'install.sh matches its parts.'
else
    bundle >install.sh.new
    chmod 755 install.sh.new
    mv install.sh.new install.sh
    printf 'install.sh: %d lines\n' "$(wc -l <install.sh)"
fi
