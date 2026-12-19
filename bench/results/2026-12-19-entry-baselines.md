# Plod's entry before admission changes (2026-12-19)

Reference numbers for task 081's admission work: tails, memory, and idle memory a
connection, on the code that goes into `v0.8.9`.

## Setup

Tiamat: AMD Ryzen 7 5800X3D, WSL2 kernel 6.18.58.1-microsoft-standard-WSL2, Ubuntu
26.04, Docker 29.8.2. Plod's HttpArena entry at Plod `b8f84f36`, with goose-http
`12782241` in place of its pinned package; the image records the one commit of each
that its package cache resolved. Goose `v2026.6`, gcc `-O3 -march=native`. The VM's
default `tcp_mem`.

The server runs in a fresh container per run: a 4 GiB box on CPUs 0-1, 2 workers. The
load runs on CPUs 2-15. Each run has a 5 s warm-up and a 15 s measured window. CPU a
request is the box's cgroup CPU time over the window, over its responses. Peak RSS is
the server's `VmHWM`; the box's peak is the cgroup's `memory.peak`.

## Unpaced loads, 5 runs: median (min-max)

| Load | Rate, req/s | CPU a request | p50 | p99 | Peak RSS | Box peak |
|---|---:|---:|---:|---:|---:|---:|
| baseline: gcannon 0.15.0, 1,024 conns | 244,576 | 8.15 µs | 4.06 ms | 6.50 ms (6.28-6.59) | 11.9 MB | 14.8 MB |
| async: gcannon, 16,000 conns | 199,569 | 9.90 µs | 78.0 ms | 101 ms (92-111) | 19.4 MB | 135 MB |
| json-tls: wrk 4.1.0, 512 conns, `json-tls-rotate.lua` | 131,569 | 15.0 µs | 3.72 ms | 6.11 ms (5.96-12.27) | 15.6 MB | 15.4 MB |
| static-tls: wrk, 1,024 conns, `static-rotate.lua` | 97,180 | 20.0 µs | 10.0 ms | 42.6 ms (30.3-50.8) | 21.1 MB | 38.0 MB |
| baseline-h2: h2load, 256 conns, 100 streams | 3,344,147 | 0.60 µs | | | 15.3 MB | 11.8 MB |

h2load reports no percentiles. These loads are closed-loop: each connection sends its
next request once the last is answered. Their tails show queueing at the offered
concurrency; async's p50 is close to 16,000 connections over 200,000 req/s, 80 ms.

## Paced loads, 3 runs: median (min-max)

zrk (`zrk:local`) sends at a fixed rate, half of the unpaced median, and measures from
each request's scheduled time.

| Load | Rate, req/s | Achieved | CPU a request | p50 | p99 | Peak RSS |
|---|---:|---:|---:|---:|---:|---:|
| async, 16,000 conns, at 99,784 | 97,279 | 97.5% | 16.0 µs (15.9-16.1) | 10.2 ms | 42.0 ms (38.9-68.6) | 19.1 MB |
| json-tls, 512 conns, at 65,784 | 65,085 | 98.9% | 22.4 µs (22.3-23.3) | 0.13 ms | 2.16 ms (1.15-15.8) | 15.0 MB |

At half the rate, a request costs more CPU than unpaced: 16.0 µs against 9.9 µs for
async, 22.4 µs against 15.0 µs for json-tls. Most of the extra is system time: 14.0 µs
of async's 16.0. Fewer requests per wakeup is the likely cause; this wasn't checked.

## Idle memory a connection

Each connection is held open by one client process after one `GET /baseline11`, then
left idle for 10 s. The server's own count of established connections confirms the
count. Each count ran in a fresh box, 3 reps; medians shown.

| Connections | Server VmRSS | Box anon | Box kernel | Box sock |
|---:|---:|---:|---:|---:|
| 0 | 10.7 MB | 2.6 MB | 0.95 MB | 0 |
| 1,000 | 11.6 MB | 3.6 MB | 4.8 MB | 0 |
| 4,000 | 12.7 MB | 4.9 MB | 16.2 MB | 0 |
| 16,000 | 18.4 MB | 10.5 MB | 61.8 MB | 0 |

Per 1,000 idle connections: about 0.5 MB in the process (VmRSS +482 kB, anon +492 kB),
and about 3.8 MB in the kernel, with no socket buffer held.

Two parts of the run can't be read:

- At 32,000 connections, the client took about 110 s to open them all, past `idle_ms`
  (60 s), so the server had already closed the first: it counted 16,020 to 16,500. A
  count that large needs a faster client or a longer `idle_ms`.
- Connections that sent nothing: the server's count of established connections was 0
  at every count, and its memory barely moved. Whether the server had not accepted
  them, or the count missed them, wasn't established.
