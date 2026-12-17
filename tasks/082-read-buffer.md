# 082: A read buffer apart from max_head

Status: in-progress (asked for 2026-12-17)

A worker's read buffer was `Config.max_head`, 8 KiB, so HttpArena's 8gbit request, a
10 KB body over TLS, came in pieces, and Plod ran its route twice. The buffer is now
16 KiB, or `max_head` if that's larger, and the head limit stays `max_head`
([decision](../docs/decisions.md#a-workers-read-buffer-holds-16-kib-apart-from-max_head)).

## Acceptance criteria

- [x] Both loops size the buffer apart from `max_head`; `answer` refuses a head past
  `max_head`; `scripts/test.sh` passes.
- [x] 8gbit's CPU a request, with `max_head = 16384` against the default, on Tiamat and
  Enkidu (the decision's table).
- [ ] An A/B of this change on baseline, json, json-tls, static-tls, and baseline-h2:
  a wash or better beyond the runs' spread, at the same peak memory.
- [ ] HttpArena's resilience suite in the board's box, after the resilience work in
  progress lands: slow-body, slow-read, and pipelining-flood peaks against those
  before this change, since a waiting exchange may now hold 16 KiB before it stops
  reading.
- [ ] 8gbit on the board, against Plod's earlier row.

## Later, only if a profile shows the limit

The buffer stays a fixed 16 KiB for now (2026-12-17). If a profile shows requests of
16 KB or more paying for coming in pieces, grow it when a request needs more
rather than raise the fixed size. Two ways to weigh:

- Double the worker's buffer when a request fills it, up to a cap, and keep it grown, so
  the worker's buffer settles at the size its traffic needs.
- Once the head gives a Content-Length within a cap, reserve the head and body at once,
  so the body arrives without a grow in between.

With either, the buffer could start at 8 KiB again, as it grows for the requests that
need more. Either keeps an idle connection holding nothing, since the buffer stays the
worker's.
Bound what a waiting connection may hold, which follows the buffer's size, separately
from the buffer.
