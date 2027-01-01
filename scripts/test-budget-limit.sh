#!/bin/sh
# Config.memory_budget under a cgroup's limit, on Linux: a loop's budget is the
# memory.max of the cgroup the process is in, or of one above it if that's less.
# Runs build/budget-limit in a cgroup of its own, which systemd-run makes as root,
# by sudo without a password, or for the user.
# CGROUP_LIMIT=BYTES says that the whole run is in a cgroup with that limit
# already, as in a container begun with docker run --memory, and uses that.
# Where neither works it says so, and passes.
# Usage: [PORT=27899] [PREBUILT=1] test-budget-limit.sh
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
fail() { echo "FAIL: budget_limit: $*" >&2; exit 1; }
[ "$(uname)" = Linux ] || { echo "test-budget-limit: not run, only Linux has cgroups"; exit 0; }
[ -n "${PREBUILT:-}" ] || "$root/scripts/build-tests.sh" fixture:budget_limit
export PORT="${PORT:-27899}"
limit=${CGROUP_LIMIT:-268435456}
under=
if [ -z "${CGROUP_LIMIT:-}" ]; then
    for try in "systemd-run" "sudo -n --preserve-env=PORT systemd-run" "systemd-run --user"; do
        if $try --scope -q -p MemoryMax="$limit" true 2>/dev/null; then
            under="$try --scope -q -p MemoryMax=$limit"
            break
        fi
    done
    [ -n "$under" ] || { echo "test-budget-limit: NOT RUN, no systemd-run that can set MemoryMax; see CGROUP_LIMIT"; exit 0; }
fi
got=$($under "$root/build/budget-limit") || fail "build/budget-limit failed: $got"
echo "$got"
echo "$got" | grep -qx "limit $limit" || fail "the cgroup's limit is $limit"
echo "$got" | grep -qx "without a budget -1 -1" || fail "a memory_budget of -1 has a limit"
# Three quarters of the limit, less what the process held as it began.
share=$(echo "$got" | sed -n 's/^share //p')
[ "$share" -gt $((limit / 2)) ] && [ "$share" -lt $((limit / 4 * 3)) ] || fail "a worker's share is $share, of a limit of $limit"
echo "test-budget-limit: passed"
