# 080: Bounded io_uring batches and timer expiries

Status: cancelled (2026-12-12): the desktop A/B below found a loss on async, fortunes,
and echo-ws-pipeline and a gain on no profile, so by `agents/benchmarks.md` the change is
dropped. It stays on the branch `uring-batch` and isn't for `main`.

After the µs timers (task 074), the async profile's responses still go out a pass's
worth at a time. Another server submits at work thresholds and handles at most 8 timed
sends per expiry sweep. Here:

- `ur_sqe_on` submits what's queued once the submission queue holds `UR_BATCH` (16),
  after giving the kernel the buffers given back so far, so a pass's first sends go out
  while it prepares the rest;
- the io_uring loop fires at most 8 timers a pass (`expire(t, now, most)`, a new
  overload in `timers.goose`); those left due make the next wait not block
  (`wait_for`), so receives that came meanwhile come between.

## The wave, measured first

An instrumented build of `main` (branch `enkidu-uring-wave`, measurement only) counts
per worker the sends queued a pass, each send's time from `ur_send` to its completion's
reap, the enter of a pass with sends, and how late a timed wait woke. Enkidu (Ryzen 7 PRO
6850U laptop, 16 threads), WSL2 6.18.58.1, Docker 29, 2026-12-11: Plod's v0.5.17 entry
on that build, the server on CPUs 0-3 (4 workers).

| `/delay/10` | Req/s | Sends a pass with sends: mean, p50, p90, p99 | Queue to completion: mean, p50, p99 | Enter: mean, p50, p99 | Timed wake late: p50, p99 |
|---|---:|---|---|---|---|
| wrk, 2,000 conns (500 a worker), 8 threads on 4-15, 10 s | 104,800 | 100-114, 40, 304-342, 389-473 | 5.1-5.7 ms, 5.2-6.2 ms, 11-14.5 ms | 2.1-2.4 ms, 1.0 ms, 8.8-11.3 ms | 40 µs, 70-3,340 µs |
| HttpArena async, 32,000 conns, gcannon 4 threads on 4-15, 1 run | 143,678 | 203-223, 107-120, 539-592, 869-1,000 | 8.5-9.3 ms, 7.3-8.4 ms, 25-28 ms | 2.9-3.2 ms, 1.6-1.8 ms, 12.8-15.1 ms | (none timed out) |

Ranges are across the 4 workers' 5-second windows in the measured load. wrk's mean
latency was 18.9 ms (p50 19.4, p99 25.1 ms) for a 10 ms wait; HttpArena's async run had
mean 73.8 ms and p99 161 ms, at 286% server CPU. Timers wake on time (40 µs late at the
median); the wave is in the passes: a response waits 5-9 ms on average between being
queued and its send completing, behind the rest of its pass and an enter that sends a
hundred or more responses at once. That is what bounded batches aim at.

## The A/B, and why it was dropped

The change, rebased onto `v0.6.3` (`cd9a0d8d` on branch `uring-batch`), against
`v0.6.3`, in Plod's HttpArena entry at Plod `v0.5.18` (plod `3bfa3f0f`), whose
`server.goose` and `server_tls.goose` import goose-http at the one or the other; nothing
else differs. Tiamat (Ryzen 7 5800X3D, 16 threads), WSL2 6.18.58.1, Docker Desktop
29.8.2, 2026-12-12 02:45-07:19 UTC. HttpArena `98399a03` through Plod's
`bench/httparena.sh`: server on CPUs 0-3 (4 workers), gcannon on 4-15 with 4 threads,
5 s a run, the harness's default cooldowns (30 s before a profile, 15 s between runs);
async-db and fortunes with Postgres on 4-11 and the load on 12-15. One run a build per
harness call, builds alternated within each round, 3 rounds, and 2 more where the
ranges overlapped. A Windows reboot cut one echo-ws-pipeline run short; it was
discarded and run again.

| Profile, connections | `v0.6.3` req/s | This change req/s | Change (medians) | Runs a build |
|---|---:|---:|---:|---:|
| async, 32,000 | 260,450-265,530 | 178,820-184,360 | −31% | 3 |
| fortunes, 1,024 | 42,840-43,170 | 41,530-42,010 | −2.7% | 3 |
| echo-ws-pipeline, 512 | 9.02-9.36 M | 8.84-8.92 M | −3.1% | 3 |
| echo-ws-pipeline, 4,096 | 8.43-8.81 M | 8.18-8.46 M | −2.9% (ranges touch) | 3 |
| echo-ws-pipeline, 16,384 | 6.80-7.31 M | 6.37-6.74 M | −5.1% | 3 |
| async-db, 1,024 | 64,470-65,030 | 64,010-64,700 | −0.2% (overlap) | 5 |
| baseline, 4,096 | 538,280-567,400 | 522,810-548,920 | −1.5% (overlap) | 5 |
| limited-conn, 4,096 | 283,260-312,970 | 290,730-312,690 | −2.5% (overlap) | 5 |
| echo-ws-limited, 512 | 305,200-309,960 | 303,650-312,640 | +0.9% (overlap) | 5 |
| echo-ws-limited, 4,096 | 272,710-301,780 | 287,440-304,380 | +2.9% (overlap) | 5 |

`perf stat -a -C 0-3` (cycles, `io_uring_enter`, `io_uring_submit_req`,
`io_uring_complete`) for 3 s of one more run a build, from 1.5 s after the run began,
per request at that run's rate:

| Profile | Build | Req/s | Cycles | Enters | SQEs | CQEs |
|---|---|---:|---:|---:|---:|---:|
| async | `v0.6.3` | 282,240 | 49,980 | 0.05 | 1.05 | 2.04 |
| async | this change | 182,020 | 69,220 | 0.13 | 1.09 | 2.16 |
| fortunes | `v0.6.3` | 41,120 | 375,840 | 0.03 | 2.05 | 3.09 |
| fortunes | this change | 40,870 | 374,910 | 0.19 | 2.03 | 3.06 |
| echo-ws-pipeline, 512 | `v0.6.3` | 8.90 M | 1,920 | 0.0020 | 0.062 | 0.123 |
| echo-ws-pipeline, 512 | this change | 8.51 M | 2,000 | 0.0093 | 0.062 | 0.124 |

The submits at 16 SQEs multiply the enters (2.6x on async, 6x on fortunes, 4.5x on
echo-ws-pipeline) for the same SQEs and CQEs. The cap of 8 timers a pass is what costs
async: with 8,000 connections a worker waiting 10 ms each, timers fall due faster than 8
a pass fires them, so they fire late. The mean latency rose from 113-114 ms to 164-171 ms,
and with a fixed number of connections the rate fell by about the same ratio. The server's
CPU stayed at about 354% on both builds, spent on more passes and enters per request.
The wave the change aimed at isn't the bottleneck on this machine's 4 server CPUs.

## Acceptance criteria

- [x] The wave measured on `main`: above.
- [x] `scripts/test.sh` passes on Linux (WSL2, Linux 6.18.58.1, 2026-12-11), but for
  `test-examples.sh`, which didn't run: another server held port 8080.
- [x] `test-examples.sh` with port 8080 free: `scripts/test.sh` passes whole on the
  rebased branch (Tiamat, WSL2 6.18.58.1, 2026-12-12).
- [ ] The wave measured again on this branch: not needed once the change was dropped.
- [x] HttpArena's async, baseline, limited-conn, async-db, fortunes, echo-ws-pipeline,
  and echo-ws-limited, 3 runs a build, builds alternated with `v0.6.3`, with the range
  of each; `perf stat` enters, completions, and cycles per request: above.
  latency-1m and latency-10k weren't run: the change had lost on async by then.
- [x] Kept only on a win beyond the spread; otherwise dropped, with the numbers here:
  dropped.
