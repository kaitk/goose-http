# 080: Bounded io_uring batches and timer expiries, as sober's

Status: in-progress (experiment branch `enkidu-uring-batch`; not for `main` until measured)

After the µs timers (task 074), the async profile's responses still go out a pass's
worth at a time. sober submits at work thresholds and handles at most 8 timed sends per
expiry sweep (`TS_BATCH` in its `netpoll.sober`). Here:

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

## Acceptance criteria

- [x] The wave measured on `main`: above.
- [x] `scripts/test.sh` passes on Linux (WSL2, Linux 6.18.58.1, 2026-12-11), but for
  `test-examples.sh`, which didn't run: another server held port 8080.
- [ ] `test-examples.sh` with port 8080 free.
- [ ] The wave measured again on this branch (the instrumentation commit picked onto it).
- [ ] HttpArena async and baseline, and latency-1m and latency-10k, 3 runs a build,
  builds alternated with `origin/main`, with the range of each; `perf stat` enters,
  completions, and cycles per request.
- [ ] Kept only on a win beyond the spread; otherwise dropped, with the numbers here.
