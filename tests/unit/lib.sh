# shellcheck shell=bash
# Minimal assertions for the unit tests.
here=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck disable=SC2034 # used by the tests that source this file
repo=$(CDPATH='' cd -- "$here/../.." && pwd)
passed=0 failed=0
check() {  # check NAME EXPECTED ACTUAL
    if [[ $2 == "$3" ]]; then passed=$((passed + 1))
    else failed=$((failed + 1)); printf 'FAIL %s\n  expected: %s\n  actual:   %s\n' "$1" "$2" "$3"; fi
}
