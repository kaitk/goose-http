# 062: io_uring's request cost since TLS

Status: todo (asked for 2026-10-22)

Since `4324c388`, which serves TLS on the io_uring loop, a plaintext request on io_uring
costs more user instructions on some routes: tier A's `/api/me` +22.9 and `/nothing`
+5.8 on goose-http's REST tier server, with `/api/items/1` and epoll unchanged
(Enkidu, a Ryzen 7 PRO 6850U, WSL2, gcc 15.2, Goose v2026.3, `bench/count.sh` at
N=1,000,000). The loop moved from `http_serve` into `http_ring_loop`, and `flush` now
takes the TLS state and the clock, which changes gcc's register use in `answer`.

`7590b1ff` stopped `take` copying the exchange by value, about 8 instructions under
valgrind on x86-64. Enkidu's v0.4.3 to v0.5.0 count still shows `/api/me` at +22.0,
but its v0.4.3 side was built with Goose v2026.2 (task 059, "v0.4.3 to v0.5.0 on
Linux"). Two alternatives counted worse under valgrind: `flush` given a ROOM of
`{ false }` as on epoll, and a ROOM for plaintext only (+24 to +28).

goose-rest on io_uring shows the same kind of change: +6 to +14 on its rows, and
about +20 on its bare tier F server, where gcc stopped inlining `answer` into `pump`.

Task 071's one-worker profile of a request on io_uring (2026-12-13) covers the same
path: do this task's count with it.

`3d790410`, for [clients that take nothing](../docs/decision-history.md#a-wait-doesnt-keep-a-client-that-takes-nothing),
added about 7 instructions to a request alone on its connection, which runs none of what
it changed (first counted as 4 to 5). The cost is gone since 2026-12-19:

- **Cause.** `sent`, which runs for each send's completion, compared
  `c.x.stream.framing == Framing.RawDrain` before anything else. Goose compiles `==` on
  an enum whose variants carry data to a function. gcc inlined it there until `sweep`,
  which it inlines into the same function, `spin`, got both its new conditions. Either
  condition alone cost nothing, and neither did `resume`'s check. Which of gcc's rules
  decides it wasn't found: raising its limits on function, unit, and stack growth changed
  nothing.
- **Fix.** `sent` tests `c.x.stream.open` first, which is false once a response is whole,
  so such a completion skips the comparison, inlined or not. The count is the same with
  `sweep`'s conditions and without them.
- **Pipelined requests** hardly paid, since one send carries many responses. A route that
  waits once paid twice, for its two sends. It still pays about 10 for the decision's own
  work, in `touch` and `pump`, which the fix outweighs.

User instructions a request, medians (and ranges) of nine runs under callgrind, with one
worker and the two routes of a small server: arm64 Linux in Docker on a Mac, gcc 15.2,
Goose `v2026.6`, 2026-12-19. x86-64 isn't measured.

| Loop, request | `a48ff787`, before `3d790410` | With `3d790410`, before the fix | With the fix |
|---|---|---|---|
| io_uring, alone on its connection | 3,199.3 (3,199.1-3,199.5) | 3,206.5 (3,206.0-3,206.7) | 3,194.6 (3,194.1-3,194.8) |
| io_uring, pipelined by 16 | 1,026.1 (1,024.9-1,028.6) | 1,026.8 (1,025.2-1,027.8) | 1,025.0 (1,024.0-1,028.0) |
| io_uring, h2c | 5,084.5 (5,084.1-5,085.7) | 5,094.1 (5,093.2-5,094.5) | 5,081.3 (5,080.2-5,081.6) |
| io_uring, a route that waits once | 5,326.5 (5,326.1-5,326.7) | 5,349.3 (5,348.8-5,349.8) | 5,325.4 (5,325.0-5,325.9) |
| epoll, alone on its connection | 2,131.4 (2,127.3-2,135.2) | 2,130.1 (2,127.3-2,150.5) | 2,128.3 (2,127.1-2,134.8) |
| epoll, pipelined by 16 | 995.7 (994.5-1,005.0) | 1,008.4 (967.9-1,018.7) | 995.7 (994.5-1,011.7) |
| epoll, h2c | 4,568.7 (4,567.7-4,581.0) | 4,570.7 (4,570.0-4,574.4) | 4,570.7 (4,568.6-4,583.4) |
| epoll, a route that waits once | 3,362.7 (3,359.3-3,369.1) | 3,373.4 (3,370.6-3,386.6) | 3,371.7 (3,369.6-3,376.8) |

The fix doesn't touch epoll's loop. A run counted 8,000 requests on io_uring and 1,000 on
epoll, whose ranges are wider for it.

## Acceptance criteria

- [ ] `7590b1ff`'s saving counted on Linux with one compiler on both sides
- [ ] The +22 on `/api/me` explained from the generated code and machine code, and
      removed, or recorded here with the reason it stays
- [x] What `3d790410` added to a request alone on its connection removed, or recorded
      here with the reason it stays (2026-12-19)
