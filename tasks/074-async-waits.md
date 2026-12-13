# 074: HttpArena's async profile: what a request costs, and when its wait ends

Status: in-progress

HttpArena's async profile holds 32,000 connections on `GET /delay/10`, so its rate is
the connections over each request's latency. It's where Plod's entry loses the most
points on the public board: about 2.91M requests a second for the leader, and Plod's
mean latency 16.27 ms against the leaders' 10.8-11.2 ms. Find where the server's
time and the requests' latency go, and cut them, without letting a wait end early
(`test/timers/never_early.goose`).

## Acceptance criteria

- [x] A profile of the server under the async load: CPU by function, calls per request
- [x] Where the latency past the 10 ms wait goes, by loop
- [x] A change that cuts it, measured with HttpArena's async profile, `RUNS=3`
- [ ] Plod's entry on a goose-http release with it, and the board's next run
- [x] HttpArena's async profile through its harness on the current release, `RUNS=3`, as
  in the profile above: whether the board's 14.49 ms mean reproduces here, or only the
  10.3 ms that h2load measures (see "The board's run of 2026-12-13"). If it doesn't
  reproduce, the rest of the gap is the board's 64 workers or its load generator.
  It doesn't reproduce ("The harness here, 2026-12-13").
- [x] A slack on the waits' timers: the loop waits until the next deadline plus S and
  fires every timer then due, so a wait still never ends early. S at 0, 50, 200, and
  500 µs, with mean and p99 latency, context switches, and CPU for each. Dropped
  ("Dropped: a slack on the timers' wait").
- [ ] io_uring's sends submitted as each pass's timers fire them, not at the pass's end,
  so one wave's sends don't delay the next; measured as above.
- [ ] CPU a request and latency at 1, 2, and 4 workers, each on a physical core of its
  own, at 500 connections a worker, with wakeups and context switches a request: the
  board's conditions on fewer cores, as task 072 plans them (2026-12-13). The harness
  here measured 7.8 µs a request at 4 workers and 11.7 µs at 8, where 8 share cores.

## Profile, 2026-12-11

Ryzen 7 5800X3D, 16 threads, WSL2 (kernel 6.18.58.1), Docker Desktop. Plod's HttpArena
entry (Plod v0.5.16) on goose-http `2bfe701e`, through HttpArena's
`scripts/benchmark.sh plod async`: server on CPUs 0-3 (4 workers, io_uring), gcannon
on 4-15 with 4 threads, `LOADGEN_DOCKER=true`, the VM's `ip_local_port_range` at
1024-65535. perf 7.3.8 (Alpine's) from a privileged `--pid host` container, system-wide on CPUs
0-3: `perf record -g` for 3-4 s, and `perf stat` for 3 s, of one run's load.

Where the server's CPUs went, by inclusive share of samples:

| Path | Share |
|---|---:|
| Kernel, all | 91% |
| `io_uring_enter`'s submissions: `io_send`, `tcp_sendmsg` | 76% |
| of which loopback delivery to the client's socket in softirq (`net_rx_action`) | 37% |
| of which waking the client's io_uring (`io_poll_wake`, `try_to_wake_up`) | 13% |
| netfilter and conntrack (`nf_hook_slow`, `nf_conntrack_in`) | 10% |
| SELinux socket hooks | 4% |
| `io_recv` and its task work | 9-10% |
| goose-http and Plod (`spin`, `answer`, `pump`, `on_call`, `timed_out`) | 6-9% |
| The timer heap (`expire`, `arm`, `sift_*`) | under 0.5% |

Per request, from `perf stat` over 3 s at about 160,000 requests a second: one
submission (the response's send; receives are multishot), two completions, one packet
sent from the server's CPUs, 0.05 `io_uring_enter` calls, 0.03 wakeups, two kernel
timer starts (TCP's), and about 68,000 cycles, IPC 0.42. The server makes no call a
request that it could drop: the cost is the loopback TCP path under Docker Desktop's
netfilter and SELinux hooks, which a send pays for both ends. On this machine the
profile measures the kernel more than the server.

## Latency, 2026-12-11

The same machine, without Docker: goose-http's server (`server/server.goose`) with 4
workers on CPUs 0-3, wrk with 8 threads and 2,000 connections on 4-15 on
`/delay/10`, 10 s runs after 3 s of warm-up, `MAIL_SLOTS=256 MAX_WAITING=16384`. 500
connections a worker is what the board's 64 workers hold of its 32,000. A build with
the delays timed in the handler (scratch, not on `main`) split the latency:

| At `2bfe701e` | io_uring | epoll |
|---|---:|---:|
| wrk's mean latency | 15.0 ms | 13.1 ms |
| Handler's REQUEST to TIMEOUT | 11.2 ms | 12.1 ms |
| TIMEOUT to the response's send completion | 3.1-3.4 ms | (inline) |
| Timers fired a pass that fired any | 200-235 | 130-140 |

The 1.2 ms past 10 ms in the handler is the extra millisecond that keeps a wait from
ending early, the millisecond its deadline was rounded to, and the loop's wait for the
next timer, worked out in whole milliseconds from the pass's stale clock. The waits
ended in waves: a pass fired a few hundred, and io_uring sent their responses in one
submission, which took about 3 ms, during which the next requests waited too, came
in together, and were timed to the same millisecond.

## Change: waits timed to the microsecond

A wait's timer counts microseconds of `clock_ns`, and the io_uring loop waits for the
next timer to the microsecond, from a fresh reading
([decisions](../docs/decisions.md#timers-fall-due-by-the-precise-monotonic-clock)).
Still never early: `test/timers/never_early.goose` passes on both loops. Measured as
`d3a68164`, the change's code on `2bfe701e`.

wrk on `/delay/10`, as above, two alternating rounds:

| Build | io_uring mean | p50 | p99 | Rate | epoll mean | Rate |
|---|---:|---:|---:|---:|---:|---:|
| `2bfe701e` | 14.91, 14.95 ms | 14.8 ms | 20.0 ms | 132,700, 132,400 | 13.10, 13.14 ms | 151,200, 150,600 |
| `d3a68164` | 10.85, 11.11 ms | 10.4 ms | 14.2, 16.1 ms | 182,600, 179,000 | 12.22, 12.20 ms | 162,200, 162,200 |

HttpArena's async profile, as in the profile above, `RUNS=3`, 06:17-06:21 UTC:

| goose-http | Rate a run | p99 | Server CPU |
|---|---|---|---|
| `2bfe701e` | 193,500, 195,400, 194,500 | 188-198 ms | 363-367% |
| `d3a68164` | 267,100, 262,200, 274,800 | 135-148 ms | 355-362% |

`bench/gate.sh 2bfe701e d3a68164`: every scenario within 0.32%, all lower.

Left: io_uring's waves are smaller but its sends still go out a pass's worth at a
time; epoll, which sends inline, gained 7%. The board's machine runs the profile on
64 CPUs, where the server isn't CPU-bound as it is here, so its gain should come
through the latency.

## The board's run of 2026-12-13

Plod's entry at `v0.5.20` has the change. On the board, its mean fell from 16.27 ms to
14.49 ms, with the leaders at 10.8-11.2 ms.

Measured on Tiamat (Ryzen 7 5800X3D, WSL2 kernel 6.18.58.1), 2026-12-13: Plod's
`v0.5.9` and `v0.5.20` servers as native binaries on CPUs 0-7, h2load (HTTP/1.1, 8
threads) on CPUs 8-15 on `/delay/10`, 5 s once per cell:

| Connections | `v0.5.9` mean | `v0.5.20` mean |
|---:|---:|---:|
| 512 | 10.66 ms | 10.15 ms |
| 4,000 | 13.08 ms | 10.34 ms |
| 8,000 | 16.52 ms | 15.22 ms |

At 4,000 connections, 500 a worker as on the board, `v0.5.20` served 387 K requests a
second of the 400 K possible, and `v0.5.9` 305 K. Over the same 1.5 s `perf stat`
window, `v0.5.20` made 72,297 context switches against 12,242 and used 8.13 CPU seconds
against 4.39. A strace counted 30,584 `io_uring_enter` calls against 16,898. Timed to
the microsecond, the loop wakes for nearly every deadline, which costs CPU that the
board's 64 cores have to spare. The board's harness and load generator differ from
h2load here.

## The harness here, 2026-12-13

Tiamat, as above, Docker Desktop. Plod's entry as HttpArena's `plod-v0.5.18` branch
has it at `95af92cb9` (Plod v0.5.20 on goose-http v0.6.5), through HttpArena's
`scripts/benchmark.sh plod async`, `RUNS=3`, `LOADGEN_DOCKER=true`, gcannon's image
of 2026-12-12, the harness's default cool-downs. The async profile's cpuset and
connections were set to 500 connections a worker, as the board's 32,000 on 64 are;
each run is gcannon's 10 s:

| Server CPUs (workers) | gcannon | Mean, a run | p99, a run | Rate, a run | Server CPU |
|---|---|---|---|---|---|
| 0-7 (8), 4,000 connections | 8-15, 8 threads | 12.11, 10.98, 10.39 ms | 16.8, 15.2, 12.3 ms | 330 K, 364 K, 385 K | 333%, 396%, 451% |
| 0-3 (4), 2,000 connections | 4-15, 4 threads | 10.36, 10.40, 10.27 ms | 12.1, 12.8, 10.5 ms | 193 K, 192 K, 195 K | 147%, 148%, 153% |

The harness keeps the best run, as the board does: 10.39 ms and 10.27 ms. The board's
14.49 ms doesn't reproduce here; its harness gives what h2load gave. The rest of the
gap is the board's machine: its 64 workers, its 64 generator threads, or its hardware.
The CPU a request costs rises with the workers, 7.8 µs on 4 and 11.7 µs on 8, as each
worker, less busy, wakes for more of the deadlines on its own.

## Dropped: a slack on the timers' wait

The io_uring loop's `wait_for` waited until the next deadline plus S µs, and the pass's
`expire` then fired every timer due by then; a wait that was already due didn't wait.
`test/timers/never_early.goose` passed at S = 500. goose-http's `server/server.goose` at
`96374add`, `WORKERS=8` on CPUs 0-7, `MAIL_SLOTS=256 MAX_WAITING=16384`; wrk with 8
threads and 4,000 connections on CPUs 8-15 on `/delay/10`, `wrk-monotonic.so`
preloaded, 10 s after 3 s of warm-up; three alternating rounds. Context switches are
the server's threads' voluntary and involuntary, and CPU its user and system time, from
`/proc` over the 10 s, in the third round:

| S | Mean, a round | p99, a round | Rate, a round | CPU s in 10 s, a round | Context switches in 10 s |
|---:|---|---|---|---|---:|
| 0 | 10.44, 10.23, 10.26 ms | 13.3, 10.7, 11.5 ms | 380 K, 385 K, 384 K | 45.8, 46.1, 46.3 | 591,553 |
| 50 µs | 10.79, 10.35, 10.33 ms | 17.8, 10.8, 10.8 ms | 368 K, 382 K, 381 K | 41.7, 38.6, 38.5 | 336,775 |
| 200 µs | 12.05, 12.26, 11.90 ms | 14.8, 14.8, 14.6 ms | 327 K, 321 K, 331 K | 29.9, 29.0, 28.9 | 97,837 |
| 500 µs | 13.60, 13.53, 13.39 ms | 15.6, 15.5, 15.4 ms | 287 K, 289 K, 292 K | 24.0, 23.3, 22.5 | 131,806 |

A slack cuts the CPU, by 16% at 50 µs and half at 500 µs, but never the latency, which
is what the profile scores: at 50 µs the mean rose 0.07-0.35 ms, and from 200 µs it
rose 1.6-3.3 ms, several times S, as the waits fired in larger waves and their sends
held the next. Where the server's cores are spare, as on the board, the CPU it saves
buys nothing, so the change went, and with it the setting it would have needed.
