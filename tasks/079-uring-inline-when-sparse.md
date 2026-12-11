# 079: Inline io_uring sends after a nearly empty pass

Status: in-progress (experiment branch `enkidu-uring-inline-idle`; not for `main` until measured)

Task 075 sent every small response inline and lost 16-18% on the closed-loop profiles,
but latency-1m's p99 fell from 3.5 to 2.3 ms. Here a send of any size that finds nothing
queued on its connection goes out with `send(2)` only when the last `ur_wait` brought at
most `UR_SPARSE` (4) completions, so that busy passes still batch their sends into one
enter. Direct descriptors still never go inline.

A first version also skipped the non-blocking enter that follows inline sends when
nothing was queued to submit. That starved other sockets: a DRAINED publisher whose
frames went inline looped without entering the ring, and `scripts/test-drain-turns.py`'s
`/health` request timed out (2026-12-11). `e7a3394a` enters again, as `main` does.

Targets latency-1m's and latency-10k's p99; baseline checks that busy passes don't
regress.

## Acceptance criteria

- [x] `scripts/test.sh` passes on Linux (WSL2, Linux 6.18.58.1, 2026-12-11) at
  `e7a3394a`, but for `test-examples.sh`'s h3 example, which didn't start listening in
  10 s while other agents' servers ran; rerun it alone.
- [ ] HttpArena latency-1m, latency-10k, async, and baseline, 3 runs a build, builds
  alternated with `origin/main`, with the range of each.
- [ ] `perf stat` enters, syscalls, completions, and cycles per request, before and after.
- [ ] Kept only on a win beyond the spread; otherwise dropped, with the numbers here.
