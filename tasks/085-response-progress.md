# 085: What counts as a client taking its response

Status: todo

`write_ms`, and `idle_ms` on h2, close a client that takes none of its response. Two
places still judge that wrongly. Both came up with [a wait doesn't keep a client that
takes nothing](../docs/decisions.md#a-wait-doesnt-keep-a-client-that-takes-nothing)
(2026-12-19).

## Acceptance criteria

- [ ] On io_uring, a client that keeps reading a large response isn't closed. The ring
  reports a send once all of its bytes have gone (`ur_send` in `shim/uring.c` queues the
  rest itself), so a response handed over in one piece has `write_ms` to go whole, less
  what the socket's buffer takes. With `write_ms` at 2 s, a 24 MB response was cut for
  readers at 320 KB/s to 2.5 MB/s, where `serve_epoll` cut only the one at 320 KB/s
  (Linux 7.0 on arm64, one run, 2026-12-19). Files go in pieces, each reported.
- [ ] On h2, review which unsent output `idle_ms` bounds while a stream waits, on both
  loops, and record the rule in a decision. A connection is still skipped by the sweep
  while any stream waits with no DATA held.
- [ ] Both with tests beside `test/http/paused_readers.goose`, and no more user
  instructions on the plain request path.
