# 095: A slow reader's acknowledgements are progress

Status: in-progress

`Config.write_ms` closed an HTTP/1.1 client that read slowly but steadily: Linux
completes a send that waits only once about a third of the send buffer is free, and
the buffer autotunes to megabytes. The sweep now reads each such connection's
unacknowledged bytes (`SIOCOUTQ`) and moves the deadline when they fall
([decision](../docs/decisions.md#a-slow-readers-acknowledgements-are-progress),
2026-12-22).

## Acceptance criteria

- [x] On io_uring, the emulated ring, and `serve_epoll`, `test/http/write_progress`,
  with `write_ms` at 2 s: a 20 MiB response, copied and shared, to a client with a
  16 KiB receive buffer that reads at 64 KiB/s for 7.5 s and then at full speed,
  completes, and so does one that reads 6 MiB fast and then 160 KiB/s for 6 s. A client
  that reads nothing, that stops reading, whose paused handler goes on sending, or that
  takes a slot whose last connection was sampled, closes at `write_ms` as the server
  sees it (`CLOSED`). A response the socket took whole stays open past it. Without the
  sampling, the slow, shared, fast-then-slow, and stopping clients fail on all three
  loops.
- [x] `slow_readers` and `paused_readers` pass unchanged, and so does
  `scripts/test.sh`.
- [ ] Measured: the request path's instruction count is unchanged, on epoll and
  io_uring, and one run with many connections writing shows the sweep's cost.

## Not covered

- At 8 KiB/s the test's client acknowledges every 1 to 3 s, so `write_ms` at 2 s can't
  keep it: the test reads at 64 KiB/s.
- A `write_ms` of 1 s: whether the first sample comes before the deadline depends on
  where the sweep falls, which a golden test can't pin down. One run closed the
  64 KiB/s reader on all three loops.
- A leaked sample on a reused slot could move the new connection's deadline by at most
  one sweep, which the test's bounds can't tell from a sweep's spread.
- `Config.ring_direct`, macOS, and Windows don't sample.
