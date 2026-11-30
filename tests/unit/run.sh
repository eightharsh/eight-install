#!/usr/bin/env bash
# Run every unit test; needs bash, jq and python3, nothing else.
set -uo pipefail
status=0
for test in "$(dirname -- "${BASH_SOURCE[0]}")"/test_*.sh; do
    bash "$test" || status=1
done
exit "$status"
