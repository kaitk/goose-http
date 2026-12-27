# Resetting an h2 stream that flow control holds, against v0.8.13 (2026-12-21)

What resetting a held stream at `write_ms`
([decision](../../docs/decision-history.md#an-h2-stream-that-flow-control-holds-for-write_ms-is-reset))
costs: `v0.8.13` (`7fe2ae30`) against `v0.8.13` with the late-trailers fix and the change,
built the same way.

## Setup

Tiamat: AMD Ryzen 7 5800X3D, WSL2 kernel 6.18.58.1-microsoft-standard-WSL2, Ubuntu
26.04, gcc 15.2.0, Goose `v2026.6`, h2load nghttp2 1.68.0. Each server from
`scripts/build.sh`, with `LOOP=epoll` for `serve_epoll`, and `bench/rest.sh build`.

## Instructions a request

`perf stat -e instructions:u` on the server's process, one worker on CPU 0, h2load on
CPUs 4-15: `h1-pipelined` 10 M requests, 256 connections, 16 in flight each, over
HTTP/1.1; `h1-keepalive` 200,000 on one connection, one at a time; `h2c-many` 4 M, 256
connections, 16 streams each; `h2c-one` 200,000 on one connection, one stream at a time;
`h2c-window` 400,000 of `/json/25?m=4` (about 4 KB) with 64 connections, 8 streams each,
and a window of 256 bytes (`-w 8`), so every response waits for window. Over 2 runs,
each count repeated to within 0.6 instructions a request, h2c-window's within 6.

| Scenario | Loop | v0.8.13 | With the change | Change |
|---|---|---:|---:|---:|
| h1-pipelined | io_uring | 798.4 | 798.4 | 0 |
| h1-pipelined | epoll | 758.4 | 758.4 | 0 |
| h1-keepalive | io_uring | 3,046.0 | 3,050.0 | +0.1% |
| h1-keepalive | epoll | 2,286.9 | 2,284.0 | -0.1% |
| h2c-many | io_uring | 2,199.2 | 2,211.0 | +0.5% |
| h2c-many | epoll | 2,182.1 | 2,194.0 | +0.5% |
| h2c-one | io_uring | 4,616.9 | 4,629.8 | +0.3% |
| h2c-one | epoll | 4,114.6 | 4,121.7 | +0.2% |
| h2c-window | io_uring | 44,813 | 44,974 | +0.4% |
| h2c-window | epoll | 45,153 | 45,361 | +0.5% |

HTTP/1.1 runs no new code; its counts move by what the sweep's layout gives the inliner.
A first version ran the connection from `serve_epoll`'s sweep with a second call to the
function that runs a connection; gcc then stopped inlining it, which cost a keep-alive
HTTP/1.1 request 244 instructions (+10.7%). Listing the connection for the loop's next
round costs none.

Cycles in the same setup, h2c over `serve_epoll` with 256 connections and 100 streams
each, 3 runs: 1,087-1,097 user cycles a request for v0.8.13, 1,112-1,155 with the change
(about +2.5%), and 1,098-1,109 for v0.8.13 with one unused 8-byte field added to a stream
(+1%). The fix alone measured 1,057-1,068. Kernel cycles and syscalls a request were
the same in every build.

## h2c throughput

`bench/h2c.sh`: 4 workers on CPUs 0-3, h2load on CPUs 4-15 with 12 threads, 5 s after
2 s of warm-up, the two checkouts alternating each round. Medians of 3 rounds, req/s:

| Loop | Profile | Connections | v0.8.13 | With the change | Change |
|---|---|---:|---:|---:|---:|
| epoll | baseline-h2c | 256 | 6.82 M | 6.60 M | -3.3% |
| epoll | baseline-h2c | 1,024 | 6.81 M | 6.62 M | -2.8% |
| epoll | baseline-h2c | 4,096 | 6.46 M | 6.49 M | +0.5% |
| epoll | json-h2c | 1,024 | 1.17 M | 1.21 M | +3.3% |
| epoll | json-h2c | 4,096 | 1.17 M | 1.17 M | 0 |
| io_uring | baseline-h2c | 256 | 7.05 M | 6.90 M | -2.0% |
| io_uring | baseline-h2c | 1,024 | 6.93 M | 6.86 M | -1.0% |
| io_uring | baseline-h2c | 4,096 | 6.46 M | 6.45 M | -0.1% |
| io_uring | json-h2c | 1,024 | 1.20 M | 1.21 M | +0.4% |
| io_uring | json-h2c | 4,096 | 1.16 M | 1.17 M | +1.0% |

Peak RSS was the same to within 1% in every cell. This build put the stream's new
field last; the committed one puts it beside `slot`. Repeated baseline-h2c runs at 256
connections on epoll, alternating builds, didn't settle the difference: -7.1% over 4
rounds, -0.7% over 3 later ones, where v0.8.13 with only an unused field added measured
-3.9%. On this machine the layout of a stream moves this profile by a few percent
either way, more than the change's instructions do.

## REST tiers

`SERVERS="goose-uring-base goose-uring-k" STEPS="1 2" RUNS=3 bench/rest.sh run`: 4
workers on CPUs 0-3, wrk on CPUs 4-15, the builds alternating each round. Medians of 3
runs, req/s:

| Tier | JSON | v0.8.13 | With the change | Change |
|---|---|---:|---:|---:|
| A | serialize | 570.9K | 558.2K | -2.2% |
| A | template | 577.4K | 577.2K | 0 |
| B | serialize | 310.3K | 311.7K | +0.5% |
| B | template | 392.2K | 389.0K | -0.8% |
| C | serialize | 59.6K | 59.4K | -0.3% |
| C | template | 155.3K | 154.6K | -0.5% |

A serialize's ranges overlap (563.2-574.0K and 557.4-567.5K); its p50 was 0.37 ms for
both. Tier D: 1.1K uploads/s alone for both, and peak RSS the same in every tier.

## Attacks on h2c

HttpArena's resilience attacker on CPUs 2-15 against 2 workers on CPUs 0-1, a
`curl` probe over h2c each second.

| Attack | Connections | Peak RSS, v0.8.13 | With the change | Probes |
|---|---:|---:|---:|---|
| window-stall, 30 s, 2 rounds | 1,024 | 554.0-555.1 MiB | 554.5-556.0 MiB | all answered, both |
| rapid-reset, 20 s | 4,096 | 14.1-14.6 MiB | 14.4-15.4 MiB | all answered, both |
| madeyoureset, 20 s | 4,096 | 15.5-16.4 MiB | 11.4-15.4 MiB | all answered, both |
| continuation-flood, 20 s | 4,096 | 17.0-39.0 MiB | 15.5-38.3 MiB | all answered, both |
| hpack-bomb, 20 s | 4,096 | 18.0-42.9 MiB | 17.2-43.0 MiB | all answered, both |

The slowest probe was at most 33 ms but one of v0.8.13's window-stall runs, 410 ms.
window-stall's RSS, at its peak and at the end, didn't change; why the resets free
nothing visible there wasn't examined.
