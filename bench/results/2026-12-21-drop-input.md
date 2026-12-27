# Dropping a request's body, against v0.8.13 (2026-12-21)

What `drop_input`
([decision](../../docs/decision-history.md#a-handler-may-drop-a-requests-body)) costs a program
that doesn't call it: `v0.8.13` (`7fe2ae30`) against `v0.8.13` with the change, built the
same way.

## Setup

Tiamat: AMD Ryzen 7 5800X3D, WSL2 kernel 6.18.58.1-microsoft-standard-WSL2, Ubuntu
26.04, gcc 15.2.0, Goose `v2026.6`, h2load nghttp2 1.68.0. Each server from
`scripts/build.sh`, with `LOOP=epoll` for `serve_epoll`, and `TLS=1 LOOP=epoll` for TLS;
`bench/rest.sh build`.

## Instructions a request

`perf stat -e instructions:u` on the server's process, one worker on CPU 0, h2load on
CPUs 4-15: `h1-pipelined` 4 M plaintext requests, 256 connections, 16 in flight each;
`h1-keepalive` 200,000 on one connection, one at a time; `h1-json` 2 M of `/json`, as
pipelined; `h1-upload` 200,000 POSTs of 4 KiB, or 50,000 of 64 KiB, to `/upload`, 16
connections, one at a time; `h1-stream` 100,000 of `/stream?n=100000`, 16 connections;
`h2c-many` 2 M, 256 connections, 16 streams each; `h2c-upload` 50,000 POSTs of 64 KiB,
16 connections, 4 streams each; `tls-keepalive` 100,000 over TLS, 16 connections, on
`serve_epoll`. Two rounds, the builds alternating; every count repeated to within 0.1%.

| Scenario | Loop | v0.8.13 | With the change | Change |
|---|---|---:|---:|---:|
| h1-pipelined | io_uring | 785.7 | 791.0 | +0.7% |
| h1-pipelined | epoll | 746.4 | 745.4 | -0.1% |
| h1-keepalive | io_uring | 3,058.0 | 3,033.0 | -0.8% |
| h1-keepalive | epoll | 2,298.8 | 2,311.9 | +0.6% |
| h1-json | io_uring | 958.0 | 963.3 | +0.6% |
| h1-json | epoll | 919.6 | 920.5 | +0.1% |
| h1-upload 4 KiB | io_uring | 29,626 | 29,575 | -0.2% |
| h1-upload 4 KiB | epoll | 26,539 | 26,568 | +0.1% |
| h1-upload 64 KiB | io_uring | 420,248 | 419,678 | -0.1% |
| h1-upload 64 KiB | epoll | 400,541 | 400,703 | +0.04% |
| h1-stream | io_uring | 28,724 | 28,632 | -0.3% |
| h1-stream | epoll | 17,539 | 17,589 | +0.3% |
| h2c-many | io_uring | 2,200.7 | 2,207.7 | +0.3% |
| h2c-many | epoll | 2,183.7 | 2,194.4 | +0.5% |
| h2c-upload 64 KiB | io_uring | 431,794 | 431,527 | -0.1% |
| h2c-upload 64 KiB | epoll | 407,161 | 407,515 | +0.1% |
| tls-keepalive | epoll | 10,246 | 10,272 | +0.3% |

A first version put the test server's `/upload?drop=N` check in `route_rest`, which
every request's path inlines: plaintext then cost 36 more instructions a request on
io_uring (+4.6%), JSON 39 (+4.1%), and on epoll 14 (+1.9%) and 18 (+2.0%), with the
library unchanged. The same library built with v0.8.13's `server/` measured 788.7 and
962.0 on io_uring and 744.3 and 919.4 on epoll. The check moved into a function of its
own, `upload_start`, which isn't inlined, gave the counts above. A program's handler is
its own; the library's part is what the control shows.

## REST tiers

`SERVERS="goose-uring-base goose-uring-l" STEPS="1 2" RUNS=3 bench/rest.sh run`: 4
workers on CPUs 0-3, wrk on CPUs 4-15 with 8 threads, 15 s after 5 s of warm-up, the
builds alternating each round. Medians and ranges of 3 runs, req/s:

| Tier | JSON | v0.8.13 | With the change | Change |
|---|---|---:|---:|---:|
| A | serialize | 571.5K (569.3-572.6K) | 571.6K (565.4-572.7K) | 0 |
| A | template | 575.1K (572.8-576.0K) | 576.3K (575.5-577.1K) | +0.2% |
| B | serialize | 310.2K (309.4-313.0K) | 313.2K (309.2-313.3K) | +1.0% |
| B | template | 390.3K (388.5-393.1K) | 395.5K (390.1-402.0K) | +1.3% |
| C | serialize | 59.2K (59.1-59.8K) | 59.4K (59.3-59.5K) | +0.3% |
| C | template | 152.9K (152.2-153.4K) | 154.8K (153.6-155.1K) | +1.2% |

CPU a request and peak RSS were the same to within 2% in every cell. Tier D: 1.1K
uploads/s alone for both; beside the forms role, 164-176 and 172-178 uploads/s, and
7.1-7.4K and 7.1-7.2K forms a second; peak RSS 35 MB alone for both, 81 and 83 MB beside
the forms.

## Attacks

HttpArena's resilience attacker on CPUs 2-15 against `serve` with 2 workers on CPUs
0-1, 1,024 connections for 15 s, HTTP/1.1 attacks on its port and h2c ones on the h2c
port, a `curl` GET of `/plaintext` each half second. One run each; none of these
handlers calls `drop_input`, so they show the paths a client can reach without it.

| Attack | Peak RSS, v0.8.13 | With the change | Worker CPU, both | Probes |
|---|---:|---:|---:|---|
| large-upload | 5.0 MiB | 5.1 MiB | 0.1-0.2 s | all answered, both |
| slow-body | 5.1 MiB | 5.1 MiB | 0 | all answered, both |
| tiny-chunk-flood | 5.3 MiB | 5.4 MiB | 34.2-34.3 s | all answered, both |
| chunk-extension-flood | 18.5 MiB | 18.4 MiB | 0.2 s | all answered, both |
| content-length-prealloc | 5.1 MiB | 5.2 MiB | 0 | all answered, both |
| expect-100-continue | 5.2 MiB | 5.2 MiB | 0 | all answered, both |
| pipelining-flood | 163.5 MiB | 162.9 MiB | 0.5 s | all answered, both |
| slow-read | 5.2 MiB | 5.1 MiB | 0 | all answered, both |
| window-stall (h2c) | 34.9 MiB | 35.0 MiB | 0.1 s | all answered, both |
| rapid-reset (h2c) | 8.3 MiB | 8.3 MiB | 2.7-2.8 s | all answered, both |

The slowest probe was 35 ms. A client that sends a dropped upload without reading is
`scripts/http_client.py`'s `drop` check: each loop stopped taking it after 2.7-3.0 MiB
(an allowance of 64 KiB, and the socket buffers), and its response went on.
