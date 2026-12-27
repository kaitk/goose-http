# 075: Small io_uring sends inline

Status: cancelled (2026-12-11): it lost throughput on every closed-loop profile and
saved no CPU on latency-1m.

On HttpArena's async, sends were 76% of the server's CPU, and each request took one
send SQE and two completions. The idea: a response on a connection with nothing
queued goes out with a non-blocking `send(2)` inside `ur_send`, as one of 64 KB or
more already does, so that a send that takes everything needs no SQE and no
completion. The change was one line, `UR_INLINE` from 65536 to 1 in `shim/uring.c`
(`153b6911`), with no setting. It reverses the
[decision](../../docs/decision-history.md#large-io_uring-sends-go-inline) that smaller sends stay
asynchronous, which task 021 measured as a 6-10% loss on 2026-10-12, so it needed a
clear win to keep. It lost again, by more.

## How it was measured

Tiamat (Ryzen 7 5800X3D, 16 logical CPUs), WSL2 kernel 6.18.58.1, Ubuntu 26.04,
2026-12-11. HttpArena at `58f61745` through Plod's `bench/httparena.sh`, with Plod's
entry (Plod `ec905017`) importing goose-http at `cbb5c49c` (before) or `153b6911`
(after): the server on CPUs 0-3 with one worker per CPU on io_uring, the load on CPUs
4-15 with 4 threads, latency-1m at 200,000 requests a second. RUNS=3, best kept, the
after build first.

| Profile | Before | After | Change |
|---|---|---|---|
| baseline, req/s | 563,995 | 469,104 | -16.8% |
| limited-conn, req/s | 307,069 (CPU 231%) | 305,442 (CPU 247%) | -0.5% |
| latency-1m, CPU per request | 11.44 µs | 11.68 µs | +2.1% |
| latency-1m, p99 | 3.5 ms | 2.3 ms | |
| async, req/s | 273,434 | 225,871 | -17.4% |
| echo-ws 512, msg/s | 608,741 | 510,718 | -16.1% |
| echo-ws 4096, msg/s | 590,011 | 494,633 | -16.2% |
| echo-ws 16384, msg/s | 462,353 | 377,938 | -18.3% |

A separate run of each (RUNS=1), with `perf stat -a -C 0-3` for 3 s during the load,
per request:

| | async before | async after | latency-1m before | latency-1m after |
|---|---|---|---|---|
| req/s | 261,203 | 223,232 | 199,179 | 198,985 |
| cycles | 51.6 K | 57.7 K | 54.0 K | 53.5 K |
| instructions | 26.6 K | 26.3 K | 29.0 K | 27.8 K |
| syscalls | 0.05 | 1.05 | 0.84 | 1.82 |
| SQEs submitted | 1.01 | 0.13 | 1.00 | 0 |
| completions | 2.01 | 1.13 | 2.01 | 1.00 |
| harness CPU per request | | | 11.67 µs | 11.65 µs |

Under closed-loop load a pass sends many responses, and the ring sends them all with
one `io_uring_enter`: async made 0.05 syscalls a request. Inline, each response is its
own `send(2)`, a syscall per request. The instructions stay the same; the cycles per
request rise 12%, and the rate falls 17%. The kernel's delivery over loopback, most of
the send's cost, is the same either way. At latency-1m's fixed rate a pass holds few
responses, the ring already made 0.84 syscalls a request, and inline saved nothing in
CPU. The `bench/gate.sh` gate wasn't run: it builds the epoll loop, which doesn't use
`shim/uring.c`.

## Acceptance criteria

- [x] Per-request syscalls, SQEs, and completions before and after, on async and
  latency-1m.
- [x] HttpArena baseline, limited-conn, latency-1m, async, and echo-ws before and
  after, RUNS=3.
- [x] Kept only on a win beyond the spread: dropped, as above.
