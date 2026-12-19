# 085: What counts as a client taking its response

Status: todo

`write_ms`, and `idle_ms` on h2, close a client that takes none of its response. Two
places still judge that wrongly. Both came up with [a wait doesn't keep a client that
takes nothing](../docs/decisions.md#a-wait-doesnt-keep-a-client-that-takes-nothing)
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
- [ ] On h2, review which unsent output `idle_ms` bounds while a stream waits, on both
  loops, and record the rule in a decision. A connection is still skipped by the sweep
  while any stream waits with no DATA held.
- [ ] Both with tests beside `test/http/paused_readers.goose`, and no more user
  instructions on the plain request path.
