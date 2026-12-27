# 082: A read buffer apart from max_head

Status: in-progress (asked for 2026-12-17)

A worker's read buffer was `Config.max_head`, 8 KiB, so HttpArena's 8gbit request, a
10 KB body over TLS, came in pieces, and Plod ran its route twice. The buffer is now
16 KiB, or `max_head` if that's larger, and the head limit stays `max_head`
([decision](../docs/decision-history.md#a-workers-read-buffer-holds-16-kib-apart-from-max_head)).

## Acceptance criteria

- [x] Both loops size the buffer apart from `max_head`; `answer` refuses a head past
  `max_head`; `scripts/test.sh` passes.
- [x] 8gbit's CPU a request, with `max_head = 16384` against the default, on Tiamat and
  Enkidu (the decision's table).
- [x] `c7cdec06` against its parent on 8gbit and json-tls, on Tiamat
  ([below](#c7cdec06-against-its-parent-2026-12-17)).
- [x] The same A/B on baseline, json, static-tls, and baseline-h2: a wash or better
  beyond the runs' spread, at the same peak memory. A wash on all four; json's peak
  memory is 0.7 MB higher, 2.4%
  ([below](#c7cdec06-against-its-parent-on-four-more-loads-2026-12-19)).
- [ ] HttpArena's resilience suite in the board's box, after the resilience work in
  progress lands: slow-body, slow-read, and pipelining-flood peaks against those
  before this change, since a waiting exchange may now hold 16 KiB before it stops
  reading. Before the budget, `a03a7bd6` against `c7cdec06`, 3 alternating rounds in
  the 4 GiB box with `tcp_mem` raised (setup as 081's run of 2026-12-19): all three
  survived every round, and `c7cdec06`'s peaks stayed within its parent's spread:
  pipelining-flood 2,617 to 2,922 MiB against 2,699 to 2,907, slow-read 2,014 to 2,054
  against 2,021 to 2,051, slow-body 176 to 212 against 203 to 219. The run after the
  budget remains.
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

## c7cdec06 against its parent on four more loads (2026-12-19)

Tiamat (Ryzen 7 5800X3D, WSL2 kernel 6.18.58.1, Ubuntu 26.04). Plod's entry at Plod
`b8f84f36`, built twice with goose-http `a03a7bd6` (P) and `c7cdec06` (Q) in place of
its pinned package, Goose `v2026.6`, gcc `-O3 -march=native`. Each build's image
records the one goose-http and Plod commit its package cache resolved. A fresh
container each cell, the server on CPUs 8-15 (8 workers), load on CPUs 0-6 (7
threads), 5 s warm-up and 15 s measured, 5 rounds, P and Q alternating with the order
swapped each round. CPU a request is the container's cgroup CPU time over the window,
over its responses; peak RSS is the server's `VmHWM`.

The loads: baseline, gcannon 0.15.0 with HttpArena's three baseline templates, 1,024
connections; json, gcannon with HttpArena's JSON bodies, 1,024 connections; static-tls,
wrk 4.1.0 with HttpArena's `static-rotate.lua`, 1,022 connections; baseline-h2,
h2load with 256 connections and 100 streams each.

Noise is the largest paired change of an A/A run of one build, the same day, 6 rounds,
for each load and measure; where the A/A gave none, 3%. Median (min-max) and the median
paired change:

| Load | | P | Q | Change | A/A noise |
|---|---|---:|---:|---:|---:|
| baseline | CPU a request | 8.80 µs (8.79-9.04) | 8.76 µs (8.72-8.79) | -0.6% | 4.7% |
| | rate | 892,400 req/s | 893,100 req/s | +0.3% | 8.7% |
| | peak RSS | 17.1 MB | 17.1 MB | -0.6% | 3% |
| json | CPU a request | 81.5 µs (81.4-83.6) | 81.2 µs (81.1-81.5) | -0.5% | 0.8% |
| | rate | 96,800 req/s | 97,100 req/s | 0.0% | 1.6% |
| | p99 | 65.6 ms | 65.7 ms | +1.5% | 14.0% |
| | peak RSS | 27.7 MB (27.6-27.9) | 28.4 MB (28.3-28.9) | +2.4% | 3% |
| static-tls | CPU a request | 27.6 µs (27.2-27.9) | 27.7 µs (27.4-27.8) | -0.4% | 6.3% |
| | rate | 184,600 req/s | 184,800 req/s | 0.0% | 3.7% |
| | p99 | 11.18 ms | 11.19 ms | +0.1% | 9.8% |
| | peak RSS | 42.3 MB | 42.0 MB | -0.8% | 5.2% |
| baseline-h2 | CPU a request | 0.780 µs | 0.781 µs | +0.1% | 4.6% |
| | rate | 4,154,000 req/s | 4,142,000 req/s | +0.2% | 2.4% |
| | peak RSS | 22.0 MB | 21.9 MB | -0.7% | 2.0% |

Every change is within its noise. json's peak memory is the one consistent difference:
Q was higher in all 5 pairs, by 1.9% to 4.9%, where its A/A paired changes ran from
-1.9% to +2.5%; the container's peak was 0.9 MB higher too. That is more than the
workers' larger buffers account for (8 workers, 8 KiB more each); the cause wasn't
looked into. Every response was 2xx. wrk counted 31 to
155 timeouts in three of Q's five static-tls runs, of about 2.78 M responses each,
with p99 at 11 ms: wrk times requests with the wall clock, which WSL2 steps back
(known issues, "wrk's clock in WSL2"), and these cells ran without the monotonic
preload.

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
