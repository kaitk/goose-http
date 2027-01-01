#!/bin/sh
# Fuzzes each of the targets fuzz/build.sh built for SECONDS, four at a time, each
# from its corpus in build/fuzz/ and its seeds. Prints the end of each one's
# output, and for one that finds something all of it, and then fails.
#
#   fuzz/run.sh SECONDS
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
out=$root/build/fuzz
if [ "${ONE:-}" ]; then
    mkdir -p "$out/corpus-$2"
    log=$out/$2.log
    status=0
    "$out/fuzz_$2" -max_total_time="$1" -artifact_prefix="$out/$2-" "$out/corpus-$2" \
        "$root/fuzz/seeds/$2" >"$log" 2>&1 || status=$?
    if [ $status -ne 0 ]; then
        echo "FAIL: fuzz_$2: exit $status
$(cat "$log")"
        exit 1
    fi
    echo "fuzz_$2: $(tail -1 "$log")"
    exit 0
fi
[ $# = 1 ] || { echo "usage: fuzz/run.sh SECONDS"; exit 2; }
printf '%s\n' request hpack h2frame multipart response forwarded fields |
    ONE=1 xargs -n 1 -P 4 sh "$0" "$1"
echo "fuzzed each target for $1 s"
