# 095: A slow reader's acknowledgements are progress

Status: in-progress

`Config.write_ms` closed an HTTP/1.1 client that read slowly but steadily: Linux
completes a send that waits only once about a third of the send buffer is free, and
the buffer autotunes to megabytes. The sweep now reads each such connection's
unacknowledged bytes (`SIOCOUTQ`) and moves the deadline once they fall by 16 KiB
([decision](../docs/decision-history.md#a-slow-readers-acknowledgements-are-progress),
2026-12-22).

## Acceptance criteria

- [x] On io_uring (`require_ring`), the emulated ring, and `serve_epoll`,
  `test/http/write_progress`, with `write_ms` at 2 s: a 20 MiB response, copied and
  shared, to a client with a 16 KiB receive buffer that reads at 64 KiB/s for 7.5 s and
  then at full speed, completes, and so does a 6 MiB whole response to `Connection:
  close` read the same way, and one that reads 6 MiB fast and then 160 KiB/s for 6 s. A
  client that reads nothing, that stops reading, that reads 2 KiB/s in 536-byte
  segments with the smallest receive buffer, below the floor (any fall counting kept
  it open), whose paused handler goes on sending, or that takes a slot
  whose last connection was sampled, closes at `write_ms` as the server sees it
  (`CLOSED`). A response the socket took whole stays open past it. Without the
  sampling, the slow, shared, fast-then-slow, and stopping clients fail on all three
  loops.
- [x] `test/http/acked_step`: which connections the sweep samples (open or closing
  HTTP/1.1, not DRAINING or h2), and each step of a sample: a first one, a failed or
  forgotten one, falls that add up to the step, an empty queue, and a rise.
- [x] `slow_readers` and `paused_readers` pass unchanged, and so does
  `scripts/test.sh`.
- [x] Measured: the request path's instruction count, on epoll and io_uring, and one
  run with 10,000 connections blocked on write for the sweep's cost (the decision has
  the numbers).

- [x] 2026-12-30: how slow a client may be at the default `write_ms`, 10 s, for 40 to 60 s
  each (Docker, Linux 7.0, arm64). `serve`, the emulated ring, and `serve_epoll` differ
  little: a client is closed once it acknowledges less than 16 KiB for about 10 s.

  | Client | Closed at | Kept at |
  |---|---|---|
  | On a link shaped to its rate, 80 ms, reading at once | 1 KiB/s | 2 KiB/s |
  | Reads slowly from the start, 128 KiB buffer | 10 KiB/s | 12 KiB/s |
  | Reads 24 MiB fast first, buffer 0.7 to 1.3 MiB | 24 KiB/s, some at 32 | 48 KiB/s |
  | Reads 24 or 48 MiB fast first over 80 ms, buffer mostly 5 to 32 MiB | some at 32 and 64 KiB/s | 128 KiB/s, with gaps up to 9 s; 256 KiB/s |

  Run few such clients at once: with 36, the ones over 80 ms were closed even at 1 MiB/s,
  which three alone never were. The default stays at 10 s.
- [x] 2026-12-30: `write_progress` failed now and then on Linux, in `serve_epoll`'s "fast,
  then slow". A send refilled the socket between two sweeps, and the second took the
  higher count as its baseline, so the 128 KiB the client had acknowledged since the send
  didn't count. `serve` reads the same and has the same fix, but wasn't seen to fail so:
  its sockets held 4.2 MB against 2.6, and refilled only after the slow part. The send now
  raises the baseline (`refilled`). Of 20 runs each, 19 failed with `tcp_rmem`'s maximum
  at 1 MiB and 9 at 32 MiB; with the fix none did (Docker, Linux 7.0,
  arm64). A later eight at 1 MiB failed once, against 6 before, so the case can still fail. A client that
  stops is closed as before, up to 3.8 s after against 3.5. What stays is the client's
  pace: at 160 KiB/s with a receive buffer of 0.4 to 1 MiB, one acknowledged about 330 KB
  every 2 s, which `write_ms` at 2 s closes on every loop.

## Not covered

- At 8 KiB/s the test's client acknowledges every 1 to 3 s, so `write_ms` at 2 s can't
  keep it: the test reads at 64 KiB/s.
- A `write_ms` of 1 s: whether the first sample comes before the deadline depends on
  where the sweep falls, which a golden test can't pin down. One run closed the
  64 KiB/s reader on all three loops.
- The loops' own parts, the reset at close and the TLS handshake's check, are tested
  only by timing, whose bounds a sweep's spread absorbs.
- `Config.ring_direct`, macOS, and Windows don't sample.
