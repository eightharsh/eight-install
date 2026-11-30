#!/usr/bin/env bash
# Run QEMU tests: ./run.sh test_dual_rollback.py [more tests]
# Needs qemu-base, edk2-ovmf, python-pexpect and a verified Arch ISO in
# $EIGHT_VM_WORK (default ~/.cache/eight-vmtest). Only disk images there are
# written; real disks are never touched.
set -euo pipefail
here=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
repo=$(CDPATH='' cd -- "$here/../.." && pwd)
"$repo/build.sh" >/dev/null
# The VMs fetch install.sh from the host at 10.0.2.2:8000 (QEMU's user
# network maps it to this machine's loopback, which nothing else can reach).
python3 -m http.server 8000 --bind 127.0.0.1 --directory "$repo" >/dev/null 2>&1 &
server=$!
trap 'kill $server' EXIT
status=0
for test in "$@"; do
    printf '== %s\n' "$test"
    python3 -u "$here/$test" || status=1
done
exit "$status"
