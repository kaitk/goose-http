#!/bin/sh
# Fails unless the parts of test/run_tests.py that CI ran on one system add up to
# every test there, each once. PARTS holds a directory for each job's part,
# tests-SYSTEM-K, with ran.txt, the tests it ran, and all.txt, those there are.
#
#   scripts/every-test.sh PARTS SYSTEM
set -eu

all=$(mktemp)
ran=$(mktemp)
trap 'rm -f "$all" "$ran"' EXIT
cat "$1/tests-$2-"*/all.txt | sort -u >"$all"
cat "$1/tests-$2-"*/ran.txt | sort >"$ran"
[ -s "$all" ] || { echo "no tests listed for $2"; exit 1; }
diff "$all" "$ran" || { echo "FAIL: on $2 the parts, >, aren't every test once, <"; exit 1; }
echo "$2: all $(wc -l <"$all" | tr -d ' ') tests ran, each once"
