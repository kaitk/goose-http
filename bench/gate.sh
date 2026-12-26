#!/bin/sh
# Gates a change on what a request costs in instructions: builds the benchmark
# server (scripts/build.sh, LOOP=epoll) at BASE and at HEAD, each with the
# Goose its own scripts/goose.sh pins, and counts each scenario's user
# instructions per request under callgrind, in an ubuntu:26.04 container for
# the host's architecture, seccomp unconfined. Prints a table and exits 1 when
# HEAD costs more than LIMIT percent above BASE in any scenario. Needs Docker
# and git; it runs on macOS too, where bench/count.sh's perf isn't.
#
#   bench/gate.sh BASE HEAD   (N 1000, RUNS 3, LIMIT 1, DATASET HttpArena's
#                              data/dataset.json in the checkout
#                              bench/httparena.sh keeps)
#
# Each scenario starts a server with one worker, sends 200 requests, then
# counts N with h2load, RUNS times at BASE and at HEAD in turn, and compares
# the medians:
#
#   pipelined  /plaintext, 16 connections with 16 requests in flight on each,
#              bench/count.sh's shape at a count valgrind serves
#   keepalive  /plaintext on one keep-alive connection, a request at a time
#   json       /json, likewise
#   gzip       /json/25?m=4 with Accept-Encoding: gzip, HttpArena's json-comp
#   h2c        /plaintext over h2c on one connection, a stream at a time
#
# A server serves one scenario: under valgrind the epoll server runs out of
# address space after a few thousand requests (about 2,100 on one connection
# when built with Goose v2026.4), and the io_uring server can't be stopped
# (docs/known-issues.md). A count includes the connections' setup,
# the same at BASE and HEAD, so compare builds with it, not scenarios.
#
# The server and h2load share CPU 0. On separate CPUs, whether a read finds
# the next request or waits depends on the machine's load, which moved the
# one-connection counts by 10% between runs; on one CPU, by under 1%.
set -eu

[ $# = 2 ] || { echo "usage: bench/gate.sh BASE HEAD" >&2; exit 2; }
root=$(cd "$(dirname "$0")/.." && pwd)
dataset=${DATASET:-$HOME/.cache/goose-http-bench/httparena/data/dataset.json}
[ -r "$dataset" ] || {
    echo "bench/gate.sh: no $dataset; set DATASET to HttpArena's data/dataset.json" >&2
    exit 2
}
base=$(git -C "$root" rev-parse --short "$1^{commit}")
head=$(git -C "$root" rev-parse --short "$2^{commit}")

# liburing-dev is for a BASE up to v0.8.30, which linked it.
docker build -q -t goose-http-gate - >/dev/null <<'EOF'
FROM ubuntu:26.04
RUN apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
    --no-install-recommends gcc g++ libc6-dev cmake ninja-build git ca-certificates curl \
    liburing-dev valgrind nghttp2-client netcat-openbsd >/dev/null
EOF

{
    git -C "$root" archive --prefix=base/ "$base"
    git -C "$root" archive --prefix=head/ "$head"
} | docker run --rm -i --security-opt seccomp=unconfined \
    -v "$dataset:/data/dataset.json:ro" -e N="${N:-1000}" -e RUNS="${RUNS:-3}" \
    -e LIMIT="${LIMIT:-1}" \
    -e BASE="$base" -e HEAD="$head" goose-http-gate sh -c '
set -eu
tar -xi -C /
port=29281
accept="Accept: text/plain,text/html;q=0.9,application/xhtml+xml;q=0.9,application/xml;q=0.8,*/*;q=0.7"
url=http://127.0.0.1:$port

# Sends requests with h2load arguments $@, all of which must answer 2xx.
load() {
    taskset -c 0 h2load "$@" >/tmp/h2load 2>&1
    awk "/^status codes:/ {ok = \$3} /^requests:/ {n = \$2} END {exit !(n > 0 && ok == n)}" \
        /tmp/h2load || { cat /tmp/h2load >&2; exit 2; }
}

# Prints the instructions per request of revision $1 in a scenario, whose
# h2load arguments are the rest.
count() {
    rev=$1
    shift
    out=/tmp/callgrind-$rev
    rm -f "$out".*
    WORKERS=1 taskset -c 0 valgrind --tool=callgrind --callgrind-out-file="$out" \
        "/$rev/build/server" http "$port" </dev/null >/tmp/server 2>&1 &
    pid=$!
    # A server that dies at startup, as under valgrind it can, never listens.
    tries=0
    until nc -z 127.0.0.1 "$port" 2>/dev/null; do
        tries=$((tries + 1))
        [ "$tries" -lt 600 ] || { tail -5 /tmp/server >&2; exit 2; }
        sleep 0.1
    done
    load -n 200 "$@"
    callgrind_control -z "$pid" >/dev/null 2>&1
    load -n "$N" "$@"
    callgrind_control -d "$pid" >/dev/null 2>&1
    kill -9 "$pid"
    wait "$pid" 2>/dev/null || true
    awk -v n="$N" "/^totals:/ {printf \"%.1f\n\", \$2 / n}" "$out".1 >>"/tmp/$rev-runs"
}

median() {
    sort -n "/tmp/$1-runs" | awk "{v[NR] = \$1} END {print v[int((NR + 1) / 2)]}"
}

for rev in base head; do
    echo "building $rev" >&2
    (cd "/$rev" && LOOP=epoll scripts/build.sh >/tmp/build-$rev 2>&1) ||
        { tail -20 /tmp/build-$rev >&2; exit 2; }
done
printf "scenario\tbase %s\thead %s\tchange\n" "$BASE" "$HEAD"
failed=0
while read -r name args; do
    eval "set -- $args"
    rm -f /tmp/base-runs /tmp/head-runs
    for run in $(seq "$RUNS"); do
        count base "$@"
        count head "$@"
    done
    b=$(median base)
    h=$(median head)
    printf "%s\t%s\t%s\t%s\n" "$name" "$b" "$h" \
        "$(awk -v b="$b" -v h="$h" "BEGIN {printf \"%+.2f%%\", (h - b) * 100 / b}")"
    awk -v b="$b" -v h="$h" -v l="$LIMIT" "BEGIN {exit !(h > b * (1 + l / 100))}" && failed=1
done <<SCENARIOS
pipelined --h1 -c 16 -m 16 -H "$accept" $url/plaintext
keepalive --h1 -c 1 -m 1 -H "$accept" $url/plaintext
json --h1 -c 1 -m 1 $url/json
gzip --h1 -c 1 -m 1 -H "Accept-Encoding: gzip" "$url/json/25?m=4"
h2c -c 1 -m 1 http://127.0.0.1:$((port + 2))/plaintext
SCENARIOS
if [ "$failed" = 1 ]; then
    echo "head costs more than $LIMIT% above base" >&2
    exit 1
fi
'
