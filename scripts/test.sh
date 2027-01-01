#!/bin/sh
# Runs every test this repository has, and fails on the first step that fails:
#
# - goose format --check.
# - scripts/build-tests.sh, which builds the server, the examples, and the
#   fixtures at once, and typechecks the programs this system doesn't build. On
#   Windows the typechecks are the Windows compiler's, which no other step runs.
# - The tests in test/ (test/run_tests.py, which reports every failure among
#   them), and one of them through the JIT.
# - Side by side: for each loop scripts/test-http.sh, which tests h2c and TLS too
#   where the loop serves them, and then scripts/test-h2spec.sh where h2spec has a
#   binary; scripts/test-echo.sh; scripts/test-examples.sh, which requests each
#   example's routes; scripts/test-drain.sh; and on Linux
#   scripts/test-budget-limit.sh. Every failure among them is reported.
# - One at a time, as they measure: the rest of test-drain.sh, and each loop's
#   load runs and memory and open files (test-http.sh, PART=alone).
# - With AUTOBAHN=1, scripts/test-autobahn.sh on each loop, and with H3=1,
#   scripts/test-h3.sh on epoll and on serve's ring, which macOS emulates. Both
#   need Docker.
#
# The loops are uring and epoll on Linux and macOS, where uring is an emulation
# on kqueue; on Linux also uring over its emulation on epoll (LOOP=uring-epoll)
# and with direct descriptors (LOOP=uring-direct); and iocp on Windows, in Git
# Bash. One TLS build of the server serves each but iocp.
#
# GOOSE names the compiler, and CC the C compiler, as for build.sh; PORT and
# WORKERS pass through to the test scripts.
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
. "$root/scripts/goose.sh"
. "$root/scripts/lanes.sh"
goose=$GOOSE
os=$(uname -s)
case $os in
MINGW* | MSYS*) loops=iocp ;;
*) loops="uring epoll" ;;
esac

step() {
    echo
    echo "== $*"
}

h2spec() {
    step "test-h2spec.sh, $1 loop"
    if [ "$os" = Darwin ] && ! arch -x86_64 /usr/bin/true 2>/dev/null; then
        echo "skipped: h2spec's macOS build is x86-64, and Rosetta 2 isn't installed"
    elif [ "$os" = Linux ] && [ "$(uname -m)" != x86_64 ]; then
        echo "skipped: h2spec has no build for Linux on $(uname -m)"
    else
        LOOP=$1 "$root/scripts/test-h2spec.sh"
    fi
}

# macOS holds a closed client's port in TIME_WAIT for 30 s, of the 16,384 it has,
# and test-http.sh's 10,000 connections fail with EADDRNOTAVAIL where too few are
# left (docs/known-issues.md, "macOS"). This suite's clients leave some hundreds,
# so it waits, up to 60 s, only for what another program left.
drain() {
    [ "$os" = Darwin ] || return 0
    i=0
    while [ "$(netstat -an -p tcp | grep -c TIME_WAIT)" -gt 4000 ] && [ $i -lt 60 ]; do
        sleep 1
        i=$((i + 1))
    done
}

# Not on Windows, where a checkout's \r\n line breaks would flag every file.
if [ "$loops" != iocp ]; then
    step "goose format --check"
    git -C "$root" ls-files '*.goose' | (cd "$root" && xargs "$goose" format --check)
fi

step "build-tests.sh"
"$root/scripts/build-tests.sh"
export PREBUILT=1

# SKIP_TESTS=1 leaves these to CI's other jobs.
if [ "${SKIP_TESTS:-}" != 1 ]; then
    step "test/run_tests.py"
    python3 "$root/test/run_tests.py"
fi

# A program run through the JIT, as `goose file.goose` runs one, loads the package's
# library once it calls the shim, and the library needs the C of every extern the
# package's sidecar covers: a test's extern with none of its own broke every such
# program (v0.5.14).
if [ "$loops" != iocp ]; then
    step "a test through the JIT"
    "$goose" "$root/test/http/sys_errors.goose" | diff - "$root/test/expected/sys_errors.out"
fi

# Each loop's tests, side by side, each on ports of its own: PORT, which is
# 29080, and 1, 2, and 363 more, and 10 more for each loop after the first, and
# for the echo servers.
# Overrides of the last three would be the same for every loop. The examples
# listen on 8080 and 8443, and the fixtures on 27880 to 27899.
unset H2C_PORT TLS_PORT H2_PORT
base=${PORT:-29080}
case $os in
Linux) variants="uring uring-epoll uring-direct epoll" ;;
*) variants=$loops ;;
esac

loop_tests() {
    PART=beside "$root/scripts/test-http.sh"
    [ "$LOOP" = iocp ] || h2spec "$LOOP"
}
port=$base
for loop in $variants; do
    export LOOP=$loop PORT=$port
    lane "test-http.sh, $loop loop, and test-h2spec.sh" loop_tests
    port=$((port + 10))
done
unset LOOP PORT
lane "test-echo.sh" env PORT="$port" "$root/scripts/test-echo.sh"
lane "test-examples.sh" "$root/scripts/test-examples.sh"
if [ "$loops" != iocp ]; then
    lane "test-drain.sh" env PART=beside "$root/scripts/test-drain.sh"
fi
[ "$os" != Linux ] || lane "test-budget-limit.sh" "$root/scripts/test-budget-limit.sh"
lanes_end

# What needs the machine to itself. The first test-http.sh run has the full
# load runs, and the others short ones (LOAD=short): a loop's failure under
# load shows in either.
export PORT="$base"
if [ "$loops" != iocp ]; then
    step "test-drain.sh, half-close"
    PART=alone "$root/scripts/test-drain.sh"
fi
load=full
for loop in $variants; do
    drain
    step "test-http.sh, $loop loop, load"
    PART=alone LOAD=$load LOOP=$loop "$root/scripts/test-http.sh"
    load=short
done
if [ "${AUTOBAHN:-}" = 1 ]; then
    for loop in $loops; do
        drain
        step "test-autobahn.sh, $loop loop"
        LOOP=$loop "$root/scripts/test-autobahn.sh"
    done
fi

if [ "${H3:-}" = 1 ]; then
    step "test-h3.sh, epoll loop"
    LOOP=epoll "$root/scripts/test-h3.sh"
    step "test-h3.sh, uring loop"
    LOOP=uring "$root/scripts/test-h3.sh"
fi

echo
echo "test.sh: all passed"
