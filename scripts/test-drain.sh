#!/bin/sh
# Builds and tests mailbox and direct drain publishers on the two Unix loops,
# send_shared on each, clients that shut their side after a request,
# write_fd to pipes and a file, and on
# Linux the uring_send, uring_sys, and uring_slots fixtures, which need io_uring,
# ring_epoll_send, the emulated ring's inline pass, and ring_shared, the
# rings' gathered sends, on io_uring where it can, and peer_reuse and
# peer_race, a kept peer handed to the next connection on its descriptor.
#
# PREBUILT=1 tests what scripts/build-tests.sh built. PART=beside leaves out
# half-close, which reads the CPU time its server took, and PART=alone runs only
# that, for scripts/test.sh, which runs the rest beside other tests.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
. "$root/scripts/goose.sh"
. "$root/scripts/lanes.sh"
linux=
[ "$(uname -s)" != Linux ] || linux=1
if [ -z "${PREBUILT:-}" ]; then
    "$root/scripts/build-tests.sh" fixture:drain_turns fixture:timeout_live fixture:later_keys \
        fixture:shared_send fixture:worker_mail fixture:write_fd fixture:half_close ${linux:+drain}
fi
fixture() {
    python3 "$root/scripts/test-$1.py" "$root/build/$1"
}
if [ "${PART:-}" = alone ]; then
    fixture half-close
    exit 0
fi

# Each lane's fixtures have ports of their own. Those of one lane share some,
# 27893 and 27894 in the first and 27895 in the second, so they go in turn.
turns_and_mail() {
    fixture drain-turns
    fixture worker-mail
    [ -z "$linux" ] || fixture drain
}
live_and_shared() {
    fixture timeout-live
    fixture shared-send
}
lane "test-drain.sh: drain-turns, worker-mail${linux:+, drain}" turns_and_mail
lane "test-drain.sh: timeout-live, shared-send" live_and_shared
lane "test-drain.sh: later-keys" fixture later-keys
lane "test-drain.sh: write-fd" fixture write-fd
lanes_end
if [ -n "$linux" ]; then
    # shim/shared.c's goose.h is the fixtures' stand-in.
    "${CC:-gcc}" -Wall -Werror -I "$root/scripts/fixtures" -o "$root/build/uring-send" \
        "$root/scripts/fixtures/uring_send.c" "$root/shim/ring_epoll.c" "$root/shim/net.c" \
        "$root/shim/mail.c" "$root/shim/shared.c" -lpthread
    "$root/build/uring-send"
    "${CC:-gcc}" -Wall -Werror -I "$root/scripts/fixtures" -o "$root/build/uring-sys" \
        "$root/scripts/fixtures/uring_sys.c" "$root/shim/ring_epoll.c" "$root/shim/net.c" \
        "$root/shim/mail.c" "$root/shim/shared.c" -lpthread
    "$root/build/uring-sys"
    "${CC:-gcc}" -Wall -Werror -I "$root/scripts/fixtures" -o "$root/build/ring-epoll-send" \
        "$root/scripts/fixtures/ring_epoll_send.c" "$root/shim/net.c" "$root/shim/mail.c" \
        "$root/shim/shared.c" -lpthread
    "$root/build/ring-epoll-send"
    "${CC:-gcc}" -Wall -Werror -I "$root/scripts/fixtures" -o "$root/build/uring-slots" \
        "$root/scripts/fixtures/uring_slots.c" "$root/shim/ring_epoll.c" "$root/shim/net.c" \
        "$root/shim/mail.c" "$root/shim/shared.c" -lpthread
    "$root/build/uring-slots"
    "${CC:-gcc}" -Wall -Werror -I "$root/scripts/fixtures" -o "$root/build/ring-shared" \
        "$root/scripts/fixtures/ring_shared.c" "$root/shim/uring.c" "$root/shim/ring_epoll.c" \
        "$root/shim/net.c" "$root/shim/mail.c" "$root/shim/shared.c" -lpthread
    "$root/build/ring-shared"
    "${CC:-gcc}" -Wall -Werror -I "$root/scripts/fixtures" -o "$root/build/peer-reuse" \
        "$root/scripts/fixtures/peer_reuse.c" "$root/shim/mail.c" "$root/shim/shared.c" -lpthread
    "$root/build/peer-reuse"
    "${CC:-gcc}" -Wall -Werror -I "$root/scripts/fixtures" -o "$root/build/peer-race" \
        "$root/scripts/fixtures/peer_race.c" "$root/shim/mail.c" "$root/shim/shared.c" -lpthread
    "$root/build/peer-race"
fi
if [ -z "${PART:-}" ]; then fixture half-close; fi
