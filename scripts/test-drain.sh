#!/bin/sh
# Builds and tests mailbox and direct drain publishers on the two Unix loops,
# send_shared on each, clients that shut their side after a request,
# write_fd to pipes and a file, and on
# Linux the uring_send, uring_sys, and uring_slots fixtures, which need io_uring,
# ring_epoll_send, the emulated ring's inline pass, and ring_shared, the
# rings' gathered sends, on io_uring where it can, and peer_reuse and
# peer_race, a kept peer handed to the next connection on its descriptor.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
. "$root/scripts/goose.sh"
"$GOOSE" build --cc "${CC:-gcc}" --standalone -o "$root/build/drain-turns" \
    "$root/scripts/fixtures/drain_turns.goose"
python3 "$root/scripts/test-drain-turns.py" "$root/build/drain-turns"
"$GOOSE" build --cc "${CC:-gcc}" --standalone -o "$root/build/timeout-live" \
    "$root/scripts/fixtures/timeout_live.goose"
python3 "$root/scripts/test-timeout-live.py" "$root/build/timeout-live"
"$GOOSE" build --cc "${CC:-gcc}" --standalone -o "$root/build/later-keys" \
    "$root/scripts/fixtures/later_keys.goose"
python3 "$root/scripts/test-later-keys.py" "$root/build/later-keys"
"$GOOSE" build --cc "${CC:-gcc}" --standalone -o "$root/build/shared-send" \
    "$root/scripts/fixtures/shared_send.goose"
python3 "$root/scripts/test-shared-send.py" "$root/build/shared-send"
"$GOOSE" build --cc "${CC:-gcc}" --standalone -o "$root/build/worker-mail" \
    "$root/scripts/fixtures/worker_mail.goose"
python3 "$root/scripts/test-worker-mail.py" "$root/build/worker-mail"
"$GOOSE" build --cc "${CC:-gcc}" --standalone -o "$root/build/write-fd" \
    "$root/scripts/fixtures/write_fd.goose"
python3 "$root/scripts/test-write-fd.py" "$root/build/write-fd"
"$GOOSE" build --cc "${CC:-gcc}" --standalone -o "$root/build/half-close" \
    "$root/scripts/fixtures/half_close.goose"
python3 "$root/scripts/test-half-close.py" "$root/build/half-close"
if [ "$(uname -s)" = Linux ]; then
    "$GOOSE" build --cc "${CC:-gcc}" --standalone -o "$root/build/drain" "$root/examples/drain.goose"
    python3 "$root/scripts/test-drain.py" "$root/build/drain"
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
