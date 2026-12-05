# 069: Bound outbound operation retries

Status: in-progress (2026-12-04); implementation passes Linux checks.

`send_all` must use one time limit even when every send makes partial progress.
Interrupted send/receive calls and address retries must not extend the limit.

## Acceptance criteria

- [x] Check the deadline between attempts, including partial writes and `EINTR`.
- [x] Keep a zero timeout's immediate attempt and negative timeouts' unlimited retries.
- [x] Saturate a large positive deadline instead of overflowing into a negative value.
- [x] Use a deterministic syscall/clock fixture that fails on unchanged `socket.goose`.
- [x] Run the existing real-socket outbound tests on Linux at O0 and O2.
- [ ] Run the changed calls on macOS and Windows.

## Evidence

`test/outbound/deadline_retries.goose` imports only `socket`, so its sidecar supplies
controlled syscalls without changing the package's production shim. A syscall
advances the clock ten milliseconds. A five-millisecond call must stop before its
second attempt even when the first returned a byte or `EINTR`. The unchanged code
fails this fixture at both optimization levels. The fixture also checks unlimited
completion, immediate/empty sends, saturated deadlines, and address retries.

The existing outbound tests cover actual loopback connections, partial sends,
timeouts, EOF, refused connections, and exchange wakeups. No throughput improvement
is claimed.
