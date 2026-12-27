# 072: Static files' cost on TLS, h2, and HTTP/3

Status: in-progress

HttpArena's static-tls, static-h2, and static-h3 serve its 20 static files through
`http::serve_cached` (Plod's entry). Plod answers about 920 K requests a second on each,
against 1.2 M to 1.6 M at the top, and static-h2 is its lowest h2 score.

## Profile

Tiamat (Ryzen 7 5800X3D, WSL2 kernel 6.18.58.1, Ubuntu 26.04), 2026-12-11: a server
built from `examples/h3` with `/static/` through `serve_cached` and a 1 MiB budget, 4
workers on io_uring on CPUs 0-3, and h2load on CPUs 4-15 with HttpArena's
`static-h2-uris.txt`, `Accept-Encoding: br;q=1, gzip;q=0.8`, `-c 256 -m 32 -t 8`;
`perf record -g` of the server for 8 s. By shared object: the kernel 45.7%, libcrypto
24.3%, the server 20.7%, libc 9.2%. Inclusive:

| Where | Share of the server's cycles |
|---|---|
| `newfstatat` (`serve_cached`'s stats), of which the path walk 11.2% | 20.7% |
| `sendto` (`tcp_sendmsg`) | 18.0% |
| `h2_head_block` | 5.4% |
| `serve_cached` itself | 2.5% |
| `pread`, `openat`, `close` (`vendor.js.br`, past the cache's 64 KB) | 2.7% |

### HTTP/1.1 over TLS, and sealing from the response's parts (2026-12-12)

Plod's HttpArena entry at Plod `v0.5.19` (this package at `v0.6.4`) on static-tls: wrk
`-t4 -c1024` with HttpArena's `static-rotate.lua` on CPUs 4-15, the server on CPUs 0-3 as
in task 067's round 6, with the same symbol build and `perf record -a -C 0-3 -g`. About
155 K requests a second: per request 36-37 K user cycles and 50-51 K kernel cycles, so the
kernel is 57% of the server's cycles. Of the user cycles: AES-GCM 47.7%, memmove 12.9%
(the file into the reply in `serve_cached`, 2.85 K instructions; the sealed records
drained back into the write buffer, `tls.goose:230`, 1.66 K; the plaintext into
goose-tls's queue, 1.6 K; the queue's growth), EVP's per-call glue 4.8%, memset 4.4%
(`http_pump`'s and `ring_loop`'s buffer growth), allocation 0.7%.

Sealing records from the response's parts into a buffer the loop keeps, rather than
into goose-tls's queue and back, would remove the drain, the queue's growth and its
allocation per response: about a third of the copies and fills, some 5% of user cycles,
about 2% of the server's, less one more EVP update per part. It needs a second public
sealing call in goose-tls. Not proposed (2026-12-12): 2% doesn't justify the API, and on
Tiamat this server already serves static-tls at less CPU a request than the fastest one
measured beside it. Revisit if a profile on a machine where static-tls is the limit shows
the copies far above this.

On static-h3, building each datagram in the send queue removes one of the body's four
copies, but saves 1.4% of user instructions, with no change in cycles or rate. It's not
kept (2026-12-12, [task 067's round 8](067-http3.md#round-8-datagrams-built-in-the-send-queue-2026-12-12)).
Sealing a flush's packets in one call, with goose-tls `v0.0.9`, cuts static-h3's user
cycles a request by 8.2% and adds 6.2% requests a second; sealing the body from where
it lies, rather than copying it into the datagram, cost more instructions than the copy
(2026-12-12, [task 067's round 11](067-http3.md#round-11-one-sealing-call-a-flush-kept-2026-12-12)).

### h2's heads and its scaling, 2026-12-13

Plod's entry at `v0.5.20` on Tiamat: the TLS server on CPUs 0-3, then 0-7, and h2load
1.69 on CPUs 8-15 with 8 threads, 256 connections of 32 streams, HttpArena's encodings
and URI list, two 10 s runs each. All responses were 2xx:

| Server CPUs | Requests a second |
|---|---|
| 0-3 | 347 K, 347 K |
| 0-7 | 481 K, 479 K |

Twice the CPUs gave 38% more, but h2load's eight threads may have been the limit.
After warm-up the server read no files: `rchar` in `/proc/<pid>/io` stayed the same
across 4 s windows. The 20 representations total 325,405 bytes, the largest 67,294
(`vendor.js.br`), so the cache's capacity isn't the limit either.

By share of user samples, 4 and 8 workers: `h2_head_block` 7.05% and 7.19%,
`each_field` 3.08% and 3.03%, `hpack_decode` 2.25% and 2.96%, `field_block` 1.54% and
1.60%, `file_head` 1.50% and 1.52%. `h2_head` reaches `h2_head_block` only when no
kept head matches, so many of static-h2's heads miss; how many isn't measured.

### Kept heads for files (2026-12-13)

Setup for this and the next section: Tiamat (Ryzen 7 5800X3D, WSL2 kernel 6.18.58.1,
Ubuntu 26.04). Plod's entry at Plod `v0.5.20` on goose-http `v0.6.5`, built natively as
its Dockerfile builds it (`-O3 -march=native`), with `/static/` served from HttpArena's
`data/static`. h2load 1.69 with HttpArena's `static-h2-uris.txt`,
`Accept-Encoding: br;q=1, gzip;q=0.8`, `-m 32`, after a 3 s warm-up. `perf stat -a` on
the server's CPUs for 5 s from 2 s into a 10 s run, divided by five times the run's
rate. All responses were 2xx.

Counters in a scratch build of `h2_head`, 4 workers on CPUs 0-3, h2load on 8-15 with 8
threads and 256 connections, one 10 s run (4 M heads): 24.5% took a kept block (4.9%
the last, 19.6% an older one) and 75.5% were encoded. Of the encoded, nearly all were
too long to keep: a file's head is 270 to 280 bytes, with its ETag and Last-Modified,
over the 256-byte limit. Its block, once the table holds the repeated fields, is 55
bytes; only a connection's first heads ran past 64 (121 bytes). The Date's new entry
each second ended the kept blocks for 0.7% of heads. Even with the texts kept, eight
heads can't hold 20 files taken in turn.

Kept: `h2_head` keeps 24 response heads of up to 320 bytes a connection, where it kept 8
of up to 256; the requests' cache in `field_block` stays at 8 of 256. An h2 connection's
state grows by about 6.6 KB. 5 rounds, alternated, the same setup as the counters:

| | `v0.6.5` | 24 heads of 320 bytes |
|---|---|---|
| Requests a second | 358.0, 334.6, 362.1, 355.9, 363.1 K | 375.1, 387.0, 375.8, 368.3, 377.1 K |
| User instructions a request | 69.4, 69.0, 70.3, 68.1, 69.0 K | 63.0, 62.8, 63.0, 62.1, 64.1 K |
| User cycles a request | 34.6, 37.2, 34.7, 35.3, 34.6 K | 32.8, 32.0, 32.9, 33.5, 32.8 K |
| Kernel cycles a request | 11.0, 11.6, 11.0, 11.1, 11.0 K | 11.3, 11.0, 11.2, 11.3, 11.2 K |

The change wins every round: +21.9 K requests a second, paired mean (95%: +0.6 to +43.2
K), +6.2%, or +13.3 K (+3.7%) without round 2, where the baseline ran slow; 8.9% fewer
user instructions a request, and 5.3% fewer cycles in all. Logs: WSL
`~/work/h2-heads/logs/ab-*`.

### CPU per request at 4 and 8 workers (2026-12-13)

`v0.6.5`, as above, two 10 s runs each. h2load's CPU use from `top` over 3 s of each
run; with 8 threads on 8 CPUs it is at its limit near 800%.

| Workers (CPUs) | Connections (a worker) | h2load (threads, CPU) | Requests a second | User cycles a request | User instructions a request | Kernel cycles a request | `io_uring_enter` and inotify `read` a request |
|---|---|---|---|---|---|---|---|
| 4 (0-3) | 256 (64) | 12, 392-396% | 357.4, 362.8 K | 34.8, 34.3 K | 71.6, 69.7 K | 11.2, 11.0 K | 0.001 |
| 4 (0-3) | 32 (8) | 12, 392% | 340.0, 360.7 K | 36.1, 34.0 K | 70.1, 70.3 K | 11.7, 11.2 K | 0.010 |
| 8 (0-7) | 256 (32) | 8, 786-796% | 513.1, 493.6 K | 46.1, 44.5 K | 68.9, 66.3 K | 13.3, 12.9 K | 0.005 |
| 8 (0-7) | 64 (8) | 8, 743-759% | 474.5, 510.4 K | 47.8, 46.8 K | 71.9, 69.9 K | 13.8, 13.3 K | 0.015 |

Instructions a request stay flat from 4 workers to 8, but cycles a request rise by a
third, in user and kernel code alike. `perf record` of one run at each shows the same
profile at both, with no symbol's share growing: AES-GCM in libcrypto 37% and 40%,
`h2_head_block` 5.1% and 5.8%. A line two workers contend for would show as one
function's growth; a slower core shows as every function's. On Tiamat the likely cause
is SMT: CPUs 0-7 are four physical cores, and at 8 workers the server's 8 threads and
h2load's 8 keep all 16 logical CPUs busy, where at 4 workers about 8 were. `perf c2c`
isn't available in WSL2, which exposes no memory-sampling PMU, so contention isn't
ruled out directly; a run on bare metal with spare cores for the load could settle it.

At 8 connections a worker, a loop pass carries about 70 to 100 requests, against about
1,000 at 64, and CPU a request stays within the runs' spread of the 256-connection
case: the watch's `read` and the ring's enter, once a pass each, cost little here. On
a machine where a worker sees fewer requests a pass, they'd weigh more; this doesn't
measure that. Logs: WSL `~/work/h2-heads/logs/b-*` and `p-*`.

### The board's conditions on fewer cores (plan, 2026-12-13)

On the board, static-h2 costs Plod's entry about 5.6 times the CPU a request it costs
on Tiamat, where plaintext baseline costs 2.1 times, which is the machines' difference.
Most of what a board worker sees can be set up on Tiamat without 64 cores: its
connections (4 at 256, 16 at 1,024), their 32 streams, the files and encodings, and
so how many requests a loop pass carries. What only a large machine has is many
workers sharing caches, kernel structures, and memory, and that is what a rise in
CPU a request with the worker count would show. No `perf c2c` is needed to see it:
instructions a request show added work, and a `perf record` per worker count shows a
contended line as one function's growth, where a slower core grows every function.

1. Tiamat, with the server's workers on separate physical cores (CPU 2's sibling is
   CPU 3, so 0, 2, 4, 6) and the load on 8-15: 1, 2, and 4 workers at 4 and 16
   connections a worker, h2load's threads scaled with the workers. Cycles and
   instructions a request, and requests a loop pass. Flat means no cost grows with the
   workers at this scale; a rise names its function.
2. The same with the board's load-generator shape, few connections a thread, in case
   the generator rather than the server sets the per-request cost.
3. If both stay flat, what is left is the board's machine itself (its many cache
   domains, kernel, and Docker's networking): look for it in its own runs, such as a
   run of the plaintext baseline at the same connections a worker as static-h2.

### The board's conditions on fewer cores: results (2026-12-13)

Instructions a request don't grow with the workers. Cycles a request grow at 4 workers
only, in every function alike, and less when the load generator keeps fewer CPUs busy:
a slower core, not a contended line, so nothing here is for the server to fix. Step 3
is what's left: the board's machine.

Setup: Tiamat (Ryzen 7 5800X3D, WSL2 kernel 6.18.58.1, Ubuntu 26.04). Plod's entry at
Plod `v0.5.20` with its goose-http package replaced by `origin/main` at `08fd186d`,
built natively as its Dockerfile builds it (`-O3 -march=native`), `/static/` from
HttpArena's `data/static`. The server on CPU 0, CPUs 0 and 2, or CPUs 0, 2, 4, and 6,
one worker each, and CPUs 1, 3, 5, and 7 idle; h2load 1.69 on CPUs 8-15 with
HttpArena's `static-h2-uris.txt`, `Accept-Encoding: br;q=1, gzip;q=0.8`, `-m 32`, 3 s
of warm-up, then 10 s. `perf stat -a` on the server's CPUs for 5 s from 2 s into the
run, divided by five times the run's rate. Every response was 2xx. The server doesn't
count its loop passes; the inotify watch's `read`, once a pass, stands in for them.

Two rounds, h2load with two threads a worker; each cell lists round 1, then round 2:

| Workers | Connections (a worker) | Requests a second | User cycles a request | User instructions a request | Kernel cycles a request | Requests a pass |
|---|---|---|---|---|---|---|
| 1 | 4 (4) | 121.7, 120.4 K | 25.0, 25.2 K | 62.4, 62.9 K | 9.8, 10.1 K | 64 |
| 2 | 8 (4) | 234.2, 231.2 K | 25.7, 25.9 K | 62.2, 62.5 K | 9.9, 10.0 K | 56 |
| 4 | 16 (4) | 344.5, 344.6 K | 30.3, 29.3 K | 62.9, 63.0 K | 11.3, 11.2 K | 46-52 |
| 1 | 16 (16) | 124.5, 121.5 K | 24.8, 25.2 K | 63.0, 62.7 K | 9.5, 9.8 K | 256 |
| 2 | 32 (16) | 234.2, 239.2 K | 26.2, 25.6 K | 63.9, 63.0 K | 9.8, 9.7 K | 250 |
| 4 | 64 (16) | 384.8, 382.7 K | 32.1, 32.2 K | 62.4, 63.7 K | 10.9, 11.1 K | 240-250 |

Kernel instructions stayed at 4.7-4.9 K a request in every cell. At 4 workers and 4
connections a worker the server wasn't saturated (349-359% of 400), so its 0.009
context switches a request, against 0.0004 elsewhere, are its idle waits.

`perf record -a` on the server's CPUs for 5 s, one run at each worker count, 16
connections a worker, in cycles a request (samples' periods over the window's
requests):

| Where | 1 worker | 2 workers | 4 workers |
|---|---|---|---|
| All | 34.6 K | 35.2 K | 42.1 K |
| libcrypto (AES-GCM) | 13.96 K | 14.11 K | 16.86 K |
| libc (memmove, memset) | 5.07 K | 5.18 K | 5.87 K |
| `_copy_from_iter` | 1.49 K | 1.49 K | 1.66 K |
| `each_field` | 0.80 K | 0.79 K | 1.04 K |
| `hpack_decode` | 0.52 K | 0.50 K | 0.76 K |
| `serve_cached` | 0.43 K | 0.42 K | 0.54 K |

No function carries the 7.5 K rise: libcrypto's 2.9 K is the largest, and AES-GCM
touches no state another worker shares. The growth follows the busy CPUs rather than
the workers. At 4 workers and 16 connections a worker, h2load with 4 threads instead
of 8, two rounds alternated: 395.2 and 407.7 K requests a second, 29.2 and 28.2 K user
cycles a request and 10.4 and 10.2 K kernel, against 385.5 and 386.6 K, 31.9 and 31.8
K, and 10.9 and 11.1 K with 8 threads; user instructions 62.6-63.8 K in all four. One
worker with 4 threads: 25.3 K user cycles. The guest's topology pairs CPU n with n+1,
but WSL2's virtual CPUs aren't pinned to the host's, so with 12 of the 16 busy, the
host likely runs some of them on two threads of a core; this isn't measured.

The board's load shape, one h2load thread a worker (4 connections a thread, as its
256 connections on 64 threads), two rounds: 1 worker 119.7 and 120.5 K requests a
second, 24.9 and 25.0 K user cycles a request, 62.5 and 62.9 K instructions, about 32
requests a pass; 4 workers 382.8 and 360.4 K, 28.6 and 27.5 K cycles, 63.8 and 64.4 K
instructions, 32 and 44 a pass (the server at 336-370%). The 16 connections a thread
case is the 4-thread run above. The generator's shape doesn't change a request's
instructions either. Logs: WSL `~/work/scaling/logs/e1-*`, `e1p-*`, `e1c-*`, and
`e3-*`.

### Loopback segmentation and the send path (2026-12-13)

Setup: Tiamat (Ryzen 7 5800X3D, WSL2 Ubuntu 26.04, kernel 6.18.58.1), each trial in its
own network namespace (`unshare -n`), server on CPUs 0-7 (8 workers, io_uring, OpenSSL
vector mask `OPENSSL_ia32cap=:~0x60000000000`), load on CPUs 8-15 (8 threads), 2 s
warm-up then 5 s measured; `static-h2` with h2load 1.68 (`-c 128 -m 32 -t 8`, HttpArena's
URI list and `Accept-Encoding: br;q=1, gzip;q=0.8`), plaintext with gcannon (`-c 512 -t 8
-p 1`, HttpArena's three mixed GET/POST raw templates). Process CPU µs is `(utime + stime)
* 10000 / requests`, `perf stat -p <pid>` over the 5 s window, and `/proc/net/dev` +
`/proc/net/snmp` deltas across the namespace.

**Loopback TSO separating test** (Plod `v0.5.20` on goose-http `v0.6.5`, 3 alternated
rounds each, 15 runs total; all responses 2xx):

| Condition | CPU µs/req (range) | `lo` pkts/req | `InSegs` | `OutSegs` | User K cyc | Kern K cyc | User K ins | Kern K ins |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| static-h2, MTU 1500, TSO on | 16.28 (15.41-17.04) | 0.38 | 0.38 | 11.44 | 48.3 | 13.7 | 70.7 | 5.0 |
| static-h2, MTU 1500, TSO off | 30.27 (30.15-30.44) | 11.96 | 11.96 | 11.96 | 45.5 | 80.8 | 70.7 | 53.8 |
| static-h2, MTU 65536, TSO off | 15.58 (15.54-15.62) | 0.34 | 0.34 | 0.34 | 46.8 | 13.2 | 69.5 | 4.7 |
| plaintext, MTU 1500, TSO on | 7.47 (7.41-7.52) | 2.03 | 2.03 | 2.03 | 3.6 | 26.7 | 4.7 | 14.7 |
| plaintext, MTU 1500, TSO off | 7.58 (7.51-7.67) | 2.03 | 2.03 | 2.03 | 3.7 | 26.8 | 4.7 | 14.8 |

Disabling TSO on `lo` at MTU 1500 raises `static-h2` delivered packets from 0.38 to 11.96
and kernel instructions from 5.0 K to 53.8 K a request while user instructions stay flat
at 70.7 K and plaintext changes by 1.5%, moving the `static-h2` / plaintext ratio from
2.18× to 3.99×; at MTU 65536 disabling TSO has no effect (15.58 µs, 0.34 packets).
HttpArena's harness (`scripts/lib/system.sh` at `6d965a2ec` and upstream `e5ffc4429`) sets
`ip link set lo mtu 1500` with no `ethtool` offload change, and Linux loopback (verified
on 6.18.58.1; board runs Ubuntu 24.04.4 / Linux 6.17.0-22-generic with Docker `--network
host`) keeps TSO, GSO, and GRO enabled across MTU changes, so whether the board loses
batching remains open until measured on the host. Logs: WSL `~/work/tso/sep/`.

**Send-path telemetry** (`perf stat` + `perf record` of `sock:sock_send_length`,
`sock:sock_recv_length`, `io_uring:io_uring_submit_req`, and `net:net_dev_xmit` on
`v0.6.5`, MTU 1500, 8 workers × 16 connections): `h2_answer` processes all 32 pipelined
`HEADERS` frames from one ~955 B recv before `pump_h2` calls `flush`, which seals 16 KiB
TLS 1.3 records (`s_write`) and sends all ~524 KB in one inline `send(2)` (`UR_INLINE =
65536`; `sock_send_length` min 465 KB, p50 537 KB, mean 524 KB, max 585 KB, 0 small
writes). Per response: 0.0305 `sendto` (1 per 32.8 responses), 0.0069 `io_uring_enter`,
0.0069 inotify `read`, 0.0444 total syscalls, 0 `io_uring_short_write`, and 0.293
`net_dev_xmit` skbs with TSO on vs 11.41 with TSO off. `TCP_NODELAY` is set on listeners,
with no corking needed given user-space batching. The trace also showed that every 524 KB
inline `send(2)` still incremented `c.queued` (`>= max_queued`), causing `pump_h2` to
cancel and re-arm the connection's multishot `RECV` (`0.062` `ASYNC_CANCEL` + `RECV` SQEs
per request, 100% of steady-state SQEs). Logs: WSL `~/work/tso/step3/` and
`~/work/tso/prof/`.

**Dropped: bounding `h2_answer` frame processing to `limit` (64 KB) per flush.** Built on
`v0.6.6` (`73400294`) with Plod's entry (`-O3 -march=native`), screened over 2 alternated
rounds at MTU 1500 (8 workers × 16 connections, TSO on and off, and 8 × 4, TSO on):
flushing every ~85 KB instead of ~524 KB raised `send(2)` calls 6× (0.031 → 0.192/req),
loopback packets +49% (0.37 → 0.55), kernel cycles +36% (14.1 K → 19.2 K), and CPU/req
from 15.20 to 15.96 µs (TSO on, 16c), 13.74 to 16.04 µs (TSO on, 4c), and 30.61 to 32.75
µs (TSO off, 16c). Dropped. Logs: WSL `~/work/tso/ab/`.

**Dropped: inline `ur_send` returning 1 without queuing a completion.** Removing `u->sent`
from `shim/uring.c`, returning 1 when `send(2)` finishes all bytes inline, and deferring
`RawDrain` credits in `uring.goose` eliminated 99.7% of steady-state SQEs (`0.0623 →
0.0002/req`) and cut `io_uring_enter` by 13% (TSO on) to 43% (TSO off). Passed
`scripts/test.sh`. 5 alternated rounds on `v0.6.6` (`73400294`) vs the change, Plod's
entry (`-O3 -march=native`), MTU 1500, 8 workers (same setup as above):

| Workload (MTU 1500) | `v0.6.6` mean | Change mean | Paired diff, mean (95% CI) |
|---|---:|---:|---|
| static-h2, TSO on: K req/s | 507.4 | 506.5 | −0.8 (−27.2 to +25.6), −0.16% |
| static-h2, TSO on: CPU µs/req | 15.26 | 15.26 | −0.00 (−0.83 to +0.83), −0.01% |
| static-h2, TSO on: kernel K ins / SQEs | 5.1 / 0.0623 | 4.9 / 0.0002 | −0.1 K (−2.3%) / −0.0621 (−99.7%) |
| static-h2, TSO off: K req/s | 262.5 | 264.4 | +1.8 (−1.6 to +5.3), +0.70% |
| static-h2, TSO off: CPU µs/req | 29.77 | 29.52 | −0.25 (−0.66 to +0.17), −0.83% |
| plaintext, TSO on: K req/s | 1,041.0 | 1,059.0 | +18.1 (−27.0 to +63.2), +1.74% |
| plaintext, TSO on: user K ins/req | 4.7 | 4.7 | +0.57% (+27 ins/req, 95% CI > 0) |
| plaintext, TSO off: K req/s | 1,049.1 | 1,047.7 | −1.4 (−53.7 to +51.0), −0.13% |
| plaintext, TSO off: user K ins/req | 4.7 | 4.7 | +0.70% (+33 ins/req, 95% CI > 0) |

Throughput and CPU/req on `static-h2` stayed within the runs' spread (0.0% TSO on, −0.8%
TSO off), while the `drained` check in `uring.goose` added ~27-33 user instructions a
request on plaintext. Dropped so it isn't proposed again. Logs: WSL `~/work/tso/ab5/`.

### Passes by worker count (2026-12-17)

For the board's static-h2 at 64 workers, where Plod spent about 60 µs a request against
the leaders' 33-42, 8-13 µs of it in h2's own memory traffic: `Config.h2_pass` 0, the
default, sizes an h2 pass by the workers, 2 MiB over them, from 64 KiB to 1 MiB in whole
64 KiB pieces. Each pass but a burst's last goes with `MSG_MORE`, inside `ur_send` at any
size (`ring_send_pass`)
([decision](../docs/decision-history.md#an-h2-burst-is-sealed-in-pieces-and-sent-whole)).

Enkidu (Ryzen 7 PRO 6850U, 8 cores and 16 threads, adjacent CPUs siblings, 16 MiB of
L3, WSL2, Linux 6.18.58.1), 2026-12-17: Plod's HttpArena entry (Plod `v0.5.28`) built
natively with the Dockerfile's `-O3 -march=native`, against `4cae4aaf` and the change,
which Goose took from its package cache. Before and after alternating, a fresh server
each run, 3 runs of 8 s a cell. static-h2: h2load `-c 256 -m 32 -t 8` with HttpArena's
`static-h2-uris.txt` and `Accept-Encoding: br;q=1, gzip;q=0.8`; static-tls: wrk
`-t8 -c256` with `static-rotate.lua` on 8081; baseline: wrk `-t8 -c256` on
`/baseline11`. The server on CPU 0, on 0 and 2, or for 8 and 16 workers on 8-15 (both
threads of 4 cores, as on the board), the load on 8-15 or 0-7. `perf stat -p` over the
load: user and kernel cycles and instructions, `l2_cache_req_stat.ic_dc_miss_in_l2`,
`ls_any_fills_from_sys.mem_io_local` (fills from DRAM), and the `sock:sock_send_length`
and `syscalls:sys_enter_sendto` tracepoints, whose ratio is the share of sends inside
`ur_send`; peak is VmHWM.

| Profile, workers | Pass | Rate, before | After | K cycles a request, before | After | L2 misses a request, before | After | DRAM fills a request, before | After | Sends a request, before | After | Peak MiB, before | After |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| static-h2, 1 | 1 MiB | 97 K | 95-97 K | 37.4-37.7 | 37.6-37.8 | 837-851 | 823-865 | 31-33 | 31-35 | 0.032 | 0.032 | 18-19 | 19 |
| static-h2, 2 | 1 MiB | 160-163 K | 162-164 K | 39.0-39.7 | 38.6-39.5 | 790-823 | 796-814 | 34-35 | 33-40 | 0.032 | 0.032 | 20-21 | 20 |
| static-h2, 8 | 256 KiB | 226-230 K | 233-235 K | 65.3-65.7 | 65.1-65.5 | 931-937 | 1,056-1,063 | 193-201 | 148-156 | 0.032 | 0.082 | 31 | 30-45 |
| static-h2, 16 | 128 KiB | 219-221 K | 222-228 K | 69.1-70.4 | 67.6-70.9 | 933-943 | 1,169-1,178 | 280-298 | 147-194 | 0.032 | 0.130 | 45-46 | 47-55 |
| static-tls, 8 | - | 115-116 K | 111-117 K | 128.3-132.0 | 129.4-131.7 | 2,544-2,713 | 2,541-2,642 | 307-340 | 309-313 | 1.001 | 1.000-1.001 | 30-31 | 30 |
| baseline, 8 | - | 448-449 K | 442-451 K | 38.8 | 38.7-39.1 | 402-408 | 393-405 | 3.8-4.2 | 4.1-4.2 | 1.000 | 1.000 | 16 | 16 |

Inside `ur_send`, of static-h2's sends: 98.8% before and after at 1 worker, 99.2 at 2,
and at 8 and 16 workers 99.0% before and 99.6-99.7% after.

Kept (2026-12-17): CPU a request holds within the runs' spread everywhere (+0.4% at 1
worker to -0.9% at 2). Where the pass is smaller, at 8 and 16 workers, fills from DRAM
fall by a quarter and nearly a half, and the rate rises 2%, for 2.6 and 4 times the
sends and 13-25% more L2 misses. Peak memory at 8 and 16 workers rose by up to
14 MiB in some runs and not in others; the cause and its fix follow. Next: the board's
numbers, on an HttpArena run.

The peak's rise was a copy of passes no client would take (2026-12-17). RSS stays flat
through the load and rises in the 0.2 s after h2load's deadline, when its connections
reset. A burst over several passes sends them back to back without a read between, so
a pass's inline `send()` can meet the RST and fail with EPIPE. `ur_send` then copied
the whole pass, up to 320 KiB at 8 workers, into a send record for io_uring to fail
again, and the records stayed resident in glibc's chunks and the ring's `big` list. A
1 MiB pass seldom splits a burst, so the copy was older than the change but rare. Each
connection that closes mid-burst gets at most one copy, so the peak grows with
connections: 76-108 MiB at 1,024 against 50-51. The fix: an inline send that fails
with anything but `EAGAIN` completes with its error, uncopied, which the loop takes as
the client gone.

Same machine and entry, base, the change, and the fix from one Plod commit, rotating,
8 s a run, 6 runs a cell at 8 workers and 256 connections, 4 at 16 and 64, and 3 at
1,024; CPU is the server's user and system time at 10 ms ticks, so a few percent is
noise:

| Workers, connections | Peak MiB, `4cae4aaf` | Change | Fix | µs CPU a request, `4cae4aaf` | Change | Fix |
|---|---|---|---|---|---|---|
| 8, 256 | 31-32 | 29-48 | 29-30 | 36.3 | 35.6 | 37.3 |
| 16, 256 | 45-46 | 40-44 | 40-41 | 34.8 | 33.2 | 33.7 |
| 64, 256 | 128-131 | 106-111 | 106-109 | 37.4 | 36.4 | 36.2 |
| 8, 1,024 | 50-51 | 76-108 | 48-49 | 37.0 | 38.1 | 36.6 |

Removing the body's copies in user space was prototyped and parked (2026-12-17): a
cached file's bytes put into h2's DATA frames from its blob, and sealed from the blob
over TLS with a goose-tls call that seals a list of parts (goose-http branch `h2-pass`
at `70de7855` and `c0cc5712`, goose-tls branch `parts-seal` at `a10e08b`, none pushed).
It needed the cache to put off releasing an old blob while ranges of it wait,
`insert_field` to move the recorded ranges, and a `Reply` whose buffer no longer holds
a cached body on those connections: more machinery and risk, a use-after-free above
all, than an estimated 0.3-3 µs a request justifies. Revisit if the board's numbers
after the pass change still show a gap on TLS, with a shape that reuses the references
a ring's gathered sends already hold, rather than putting off releases in the cache.

## Acceptance criteria

- [x] Cache files of up to 128 KB where the loop copies a response's bytes, so
  `vendor.js.br` (67 KB) comes from memory: h2 answers 15% more requests a second, and
  HTTP/1.1 over TLS 6% more
  ([decision](../docs/decision-history.md#a-program-can-keep-small-files-in-a-workers-cache-that-follows-the-disk)).
- [x] Don't look again for a copy found missing until its original changes: 2.25 stats
  a request become 2, and h2 answers 2% more requests a second, HTTP/1.1 over TLS 1.6%
  more (the decision has the runs).
- [ ] HttpArena's static-tls, static-h2, and static-h3 with Plod's entry on a
  goose-http release that has both, against its runs on v0.5.23.
- [x] How often static-h2's responses take a kept head's block on the current release,
  with the board's 20 files and encodings: 24.5% on `v0.6.5`, the rest missing because a
  file's head (270 to 280 bytes) is over the 256-byte limit, and 20 files are more than
  the 8 heads kept. 24 heads of up to 320 bytes: 6.2% more requests a second, 8.9%
  fewer user instructions a request ("Kept heads for files, 2026-12-13").
- [x] The server's CPU per request on static-h2 at 4 and 8 workers: instructions a
  request flat, cycles a request a third higher at 8, with the same profile at both,
  which points to Tiamat's SMT rather than contention; `perf c2c` isn't available in
  WSL2 ("CPU per request at 4 and 8 workers, 2026-12-13").
- [x] Whether CPU per request rises with workers, each on a physical core of its own,
  at the board's connections a worker, and in which function: instructions a request
  flat at 1, 2, and 4 workers, at 4 and 16 connections a worker and with the board's
  load shape; user cycles a request up 10-29% at 4 workers only, in every function
  alike, and less with fewer of the load's CPUs busy, so a slower core, not contention
  ("The board's conditions on fewer cores: results", 2026-12-13).
- [ ] The board's machine, the one cause left: static-h2's CPU a request in its own
  runs, against the plaintext baseline's at the same connections a worker.
- [x] The stats: 23% of the server's cycles on static-h2 after the 128 KB limit.
  Freshness rules out stating less often than once per request (per-pass or
  per-millisecond memos), so what stayed open was how to make each stat cheaper.
  A worker's inotify watch stands in for the stats on Linux (2026-12-11), with one
  `read` a request that finds nothing: static-h2 answers
  15% more requests a second on Enkidu (196.3 K to 202.9 K against 167.6 K to 178.1 K,
  58.1 K cycles a request against 69.7 K), and static-h3 5% more (88.2 K to 91.8 K
  against 83.5 K to 88.7 K). With the review's fixes, static-h2 209.3 K to 213.4 K against
  `v0.6.2`'s 175.4 K to 182.1 K, 3 rounds
  ([decision](../docs/decision-history.md#a-program-can-keep-small-files-in-a-workers-cache-that-follows-the-disk)).
  `test/http/file_watch` checks an edit in place, a replacement by rename, a delete, a
  copy's edit and delete, and a directory renamed away, and on Linux that the watch
  stayed on.
- [x] The watch read once a loop pass, not each request (2026-12-12). Plod's
  HttpArena entry at Plod `main` of 2026-12-12 (on goose-http `v0.6.3`) against the
  same entry with goose-http at this change, through Plod's `bench/httparena.sh` on
  HttpArena `98399a03`. Tiamat (Ryzen 7 5800X3D, WSL2 kernel 6.18.58.1): server on CPUs
  0-3 (4 workers, io_uring; two physical cores), load on 4-15 with 4 threads; one 5 s
  harness run a measurement, cooldowns 3 s, 5 rounds alternated, no other load. On
  static-h3, `perf stat -a -C 0-3` for 2 s from 2 s into the load, divided by twice the
  run's rate. Requests a second, `v0.6.3` against the change, by round:

  | Profile | `v0.6.3` | Change | Paired difference, mean (95%) |
  |---|---|---|---|
  | static-h3, 64 | 137.9, 139.9, 131.2, 141.7, 139.0 K | 146.2, 145.7, 135.1, 144.7, 144.0 K | +5.2 K (+2.7 to +7.7 K), +3.8% |
  | static-h2, 256 | 317.0, 323.6, 279.0, 319.4, 323.1 K | 340.0, 343.6, 271.5, 321.1, 333.5 K | +9.5 K (−6.2 to +25.3 K) |
  | static-h2, 1,024 | 303.1, 301.7, 273.4, 296.7, 296.9 K | 313.2, 313.0, 296.6, 297.4, 318.0 K | +13.3 K (+2.0 to +24.6 K), +4.5% |
  | static-tls, 1,024 | 153.4, 144.3, 141.2, 122.2, 156.1 K | 154.9, 159.1, 156.4, 151.2, 156.1 K | +12.1 K (−2.6 to +26.8 K) |
  | baseline, 4,096 | 560.2, 539.9, 560.0, 544.6, 571.2 K | 561.8, 543.2, 553.0, 529.2, 569.2 K | −3.9 K (−13.3 to +5.5 K); none expected |

  static-h3's syscalls fell from 1.07 a request to 0.07, and its kernel cycles from
  27.3-28.6 K a request to 22.9-24.5 K (kernel instructions 9.8 K to 8.2-8.5 K); user
  cycles and instructions didn't move. The change wins every round on static-h3,
  static-h2 at 1,024, and static-tls (one tie), and loses one of five on static-h2 at
  256. Logs: WSL `~/work/inotify-per-pass/c3/`.
