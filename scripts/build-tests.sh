#!/bin/sh
# Builds what the scripts beside it test, a build per processor at once, and fails
# if any fails, naming it: the server (scripts/build.sh, with TLS, which serves
# every loop, but on Windows), each program in examples/ into build/examples/,
# and but on Windows each Goose fixture in scripts/fixtures/ into build/.
# Programs of these that this system doesn't build are typechecked instead.
#
#   scripts/build-tests.sh [TARGET ...]   only these, as the list below names them
#
# GOOSE names the compiler, and CC the C compiler, as for build.sh.
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
. "$root/scripts/goose.sh"
case $(uname -s) in
MINGW* | MSYS*) os=Windows cc=${CC:-msvc} ;;
*) os=$(uname -s) cc=${CC:-gcc} ;;
esac

targets() {
    echo server
    for f in "$root"/examples/*/; do
        name=$(basename "$f")
        case $os-$name in
        # goose-tls isn't set up on Windows yet.
        Windows-tls) echo check:examples/tls/tls.goose ;;
        Windows-h3) ;;
        *) echo "example:$name" ;;
        esac
    done
    if [ "$os" = Windows ]; then
        echo check:server/server_epoll.goose
        echo check:server/server_tls.goose
        return
    fi
    echo check:server/server.goose
    echo check:server/server_epoll.goose
    for f in "$root"/scripts/fixtures/*.goose; do echo "fixture:$(basename "$f" .goose)"; done
    # Its test needs Linux's /proc.
    if [ "$os" = Linux ]; then echo drain; else echo check:examples/drain.goose; fi
}

build() {
    "$GOOSE" build --cc "$cc" --standalone -o "$root/build/$1" "$root/$2"
}

one() {
    case $1 in
    server) if [ "$os" = Windows ]; then sh "$root/scripts/build.sh"; else TLS=1 LOOP=epoll sh "$root/scripts/build.sh"; fi ;;
    check:*) "$GOOSE" --check "$root/${1#check:}" ;;
    drain) build drain examples/drain.goose ;;
    fixture:*) build "$(echo "${1#fixture:}" | tr _ -)" "scripts/fixtures/${1#fixture:}.goose" ;;
    example:*)
        name=${1#example:}
        src=examples/$name/$name.goose
        [ -f "$root/$src" ] || src=examples/$name/app.goose
        build "examples/$name" "$src" ;;
    *) echo "scripts/build-tests.sh: no target $1"; return 2 ;;
    esac
}

if [ "${ONE:-}" ]; then
    out=$(one "$1" 2>&1) || { echo "FAIL: $1 doesn't build:
$out"; exit 1; }
    exit 0
fi
mkdir -p "$root/build/examples"
if [ $# -gt 0 ]; then printf '%s\n' "$@"; else targets; fi |
    ONE=1 xargs -n 1 -P "$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN)" sh "$0"
