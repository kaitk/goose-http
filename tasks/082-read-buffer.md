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
- [x] `c7cdec06` against its parent on 8gbit and json-tls, on Tiamat
  ([below](#c7cdec06-against-its-parent-2026-12-17)).
- [ ] The same A/B on baseline, json, static-tls, and baseline-h2: a wash or better
  beyond the runs' spread, at the same peak memory.
- [ ] HttpArena's resilience suite in the board's box, after the resilience work in
  progress lands: slow-body, slow-read, and pipelining-flood peaks against those
  before this change, since a waiting exchange may now hold 16 KiB before it stops
  reading.
- [ ] 8gbit on the board, against Plod's earlier row.

## c7cdec06 against its parent (2026-12-17)

Tiamat (Ryzen 7 5800X3D, WSL2, Linux 6.18). Plod's entry at Plod `5be20f88`,
`server_tls.goose` unchanged, built twice with goose-http `a03a7bd6` (P) and `c7cdec06`
(Q) in place of its pinned package, Goose `v2026.6`, gcc `-O3 -march=native`. A fresh
server each run on CPUs 8-15 (8 workers), load on CPUs 0-7, alternating P and Q, 3
runs each, 5 s warm-up and 15 s measured. CPU a request is the server's user and system
time from `/proc` over the load window, over its responses; `perf stat` task-clock
agreed within 0.1 µs on each difference. Median (min-max):

| Load | | P | Q |
|---|---|---:|---:|
| 8gbit: zrk 2.3.0 paced at 6,250 req/s over 64 conns, `POST /echo`, 10,240 bytes | CPU a request | 65.95 µs (63.72-66.71) | 62.86 µs (62.44-63.18) |
| | p99 | 286 µs | 282 µs |
| | peak RSS | 19.2 MB | 19.0 MB |
| json-tls: wrk, 8 threads, 512 conns, HttpArena's `json-tls-rotate.lua`, unpaced | CPU a request | 17.79 µs (17.73-17.93) | 17.75 µs (17.63-17.96) |
| | rate | 385,727 req/s | 388,964 req/s |
| | p99 | 1.97 ms | 2.06 ms (1.95-2.28) |
| | peak RSS | 25.1 MB | 25.5 MB |

8gbit costs 3.1 µs a request less (4.7%), every Q run below every P run. json-tls is
unchanged within the spread. Every response was 2xx.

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
worker's. Bound what a waiting connection may hold, which follows the buffer's size,
separately from the buffer.
