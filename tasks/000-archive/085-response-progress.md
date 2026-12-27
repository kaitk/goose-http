# 085: What counts as a client taking its response

Status: done

`write_ms`, and `idle_ms` on h2, close a client that takes none of its response. Two
places still judge that wrongly. Both came up with [a wait doesn't keep a client that
takes nothing](../../docs/decision-history.md#a-wait-doesnt-keep-a-client-that-takes-nothing)
(2026-12-19).

## Acceptance criteria

- [x] On io_uring, a client that keeps reading a large response isn't closed. The ring
  reported a send once all of its bytes had gone (`ur_send` in `shim/uring.c` queues the
  rest itself), so a response handed over in one piece had `write_ms` to go whole, less
  what the socket's buffer takes. Now each part the socket takes completes, as progress,
  on the emulated ring too. A 24 MB response in one piece with `write_ms` at 2 s, one run
  each on Linux 7.0 on arm64 (2026-12-19):

  | Reader | `serve` before | `serve` after | `serve_epoll`, both |
  |---|---|---|---|
  | 80 to 320 KB/s | cut | cut | cut |
  | 640 KB/s to 5 MB/s | cut | whole | whole |

  `test/http/slow_readers.goose` failed on `serve` before, on io_uring and on macOS, and
  passed 12 runs of 12 after on io_uring. User instructions a request on io_uring,
  medians of nine under callgrind, one worker, gcc 15.2, Goose `v2026.6`:

  | Request | Before | After | Spread of the runs |
  |---|---:|---:|---:|
  | pipelined | 1,026.0 | 1,026.0 | 3.2 |
  | keep-alive, one connection | 3,206.4 | 3,206.5 | 0.6 |
  | h2c | 5,093.9 | 5,093.7 | 2.4 |
  | a route that waits once | 5,349.4 | 5,349.5 | 0.9 |

  On Windows a send still completes once, when it's whole: not changed or measured.
- [x] On h2, review which unsent output `idle_ms` bounds while a stream waits, on both
  loops, and record the rule in a decision. A connection is still skipped by the sweep
  while any stream waits with no DATA held.
  Done 2026-12-19: [an h2 response has `idle_ms` for the socket to take some of
  it](../../docs/decision-history.md#an-h2-response-has-idle_ms-for-the-socket-to-take-some-of-it).
  `test/h2/h2_paused_output.goose` runs the closed and the kept connections on both loops,
  over h2c and TLS, `test/h2/h2_moves.goose` the rule alone, and
  `test/tls/notify_waiting.goose` a close_notify during a wait. The first and the last
  failed before, on io_uring and on macOS, and passed 20 runs of 20 after on each.

  User instructions per request under callgrind, arm64 Linux with native io_uring, gcc
  15.2, Goose v2026.6: the median of nine runs, with the lowest and highest, against
  the commit before it.

  | Path | Loop | Before | After |
  |---|---|---|---|
  | Pipelined | io_uring | 1024.9 (1023.7–1026.0) | 1025.1 (1023.0–1025.9) |
  | Pipelined | epoll | 1000.3 (994.8–1012.1) | 996.2 (993.7–1010.0) |
  | Keep-alive | io_uring | 3194.4 (3194.2–3194.8) | 3165.5 (3165.1–3165.8) |
  | Keep-alive | epoll | 2128.3 (2127.1–2130.5) | 2121.0 (2119.7–2165.2) |
  | h2c | io_uring | 5081.2 (5081.0–5082.7) | 5111.5 (5111.0–5112.4) |
  | h2c | epoll | 4570.0 (4569.3–4571.0) | 4606.0 (4605.3–4608.7) |
  | A route that waits | io_uring | 5325.5 (5325.0–5326.0) | 5281.5 (5281.2–5281.7) |
  | A route that waits | epoll | 3371.4 (3369.7–3395.2) | 3360.7 (3359.7–3362.8) |

  The change takes no work off HTTP/1.1's path, so its lower counts are probably gcc's
  layout and inlining.
- [x] Both with tests beside `test/http/paused_readers.goose`, and no more user
  instructions on the plain request path.
