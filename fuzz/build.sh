#!/bin/sh
# Builds fuzz.goose's targets as libFuzzer binaries with AddressSanitizer and
# UndefinedBehaviorSanitizer, into build/fuzz/: fuzz_request, fuzz_hpack,
# fuzz_h2frame, fuzz_multipart, fuzz_response, fuzz_forwarded, and fuzz_fields.
# The Goose program's C (goose -o, --standalone, --header) and targets.c are
# compiled by CC, a clang with libFuzzer: Apple's has none, so on macOS
# use Homebrew's llvm (CC=$(brew --prefix llvm)/bin/clang). The parsers call no
# shim function.
#
# Run one with a corpus directory of its own, seeded from fuzz/seeds/, such as
#   mkdir -p build/fuzz/corpus-request
#   build/fuzz/fuzz_request -max_total_time=600 build/fuzz/corpus-request fuzz/seeds/request
set -eu

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/.." && pwd)
. "$root/scripts/goose.sh"
out=$root/build/fuzz
mkdir -p "$out"

"$GOOSE" -o "$out/fuzz.c" --standalone --header "$out/fuzz.h" "$here/fuzz.goose" |
    grep -v '^parsed\|^typechecked\|^bce\|^wrote' || :

# The program's C once, and then targets.c for each.
flags="-g -O1 -fno-sanitize-recover=undefined -I$out"
${CC:-clang} $flags -fsanitize=fuzzer-no-link,address,undefined -c -o "$out/fuzz.o" "$out/fuzz.c"
for target in fuzz_request fuzz_hpack fuzz_h2frame fuzz_multipart fuzz_response fuzz_forwarded fuzz_fields; do
    ${CC:-clang} $flags -fsanitize=fuzzer,address,undefined -DTARGET=$target \
        -o "$out/$target" "$out/fuzz.o" "$here/targets.c" -lm -pthread
done
echo "built: $out/fuzz_request $out/fuzz_hpack $out/fuzz_h2frame $out/fuzz_multipart $out/fuzz_response $out/fuzz_forwarded $out/fuzz_fields"
