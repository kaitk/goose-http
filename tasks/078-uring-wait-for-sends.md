# 078: An io_uring wait that its own sends don't end

Status: in-progress (experiment branch `enkidu-uring-wait`; not for `main` until measured)

`ur_wait` submits the pass's sends and waits for one completion. A send to a socket with
room completes as it's submitted, so under `IORING_SETUP_DEFER_TASKRUN` that wait ends at
once on the pass's own sends, and the loop enters the ring again to block: two enters a
pass at light load (task 075 counted 0.84 enters a request on latency-1m). sober and
mojo-http wait for the sends submitted and one more. Here `ur_wait` waits for
`1 + sends` completions on ring 0 (sends counted in `ur_prep_send` since the last wait),
up to `UR_BACKSTOP_US` (1 ms) for a send that doesn't complete. The cost: a completion
Goose acts on behind a send, such as a closing connection's drain or a stalled
connection's resume, can wait up to the backstop when nothing else arrives.

Targets latency-1m's and latency-10k's CPU per request.

## Acceptance criteria

- [x] `scripts/test.sh` passes on Linux (WSL2, Linux 6.18.58.1, 2026-12-11), but for
  `test-examples.sh`, which didn't run: another server held port 8080.
- [ ] `test-examples.sh` with port 8080 free.
- [ ] HttpArena latency-1m, latency-10k, async, and baseline, 3 runs a build, builds
  alternated with `origin/main`, with the range of each.
- [ ] `perf stat` enters, completions, and cycles per request on latency-1m and
  latency-10k, before and after.
- [ ] Kept only on a win beyond the spread; otherwise dropped, with the numbers here.

## Measured so far

Enkidu (Ryzen 7 PRO 6850U, 8 cores, 16 threads, a laptop on AC power), WSL2 kernel
6.18.58.1, Ubuntu 26.04, Docker 29, 2026-12-11. HttpArena `58f61745` with Plod's
v0.5.17 entry (Plod `38798f98`) importing goose-http at the commit measured and
goose-hash v0.0.6: the server on CPUs 0-3 (4 workers, io_uring), zrk on 4-15 with 4
threads, latency-1m at 200,000 requests a second. One run each, so nothing follows from
it yet:

| latency-1m, one run | CPU per request | p99 | Rate ratio |
|---|---:|---:|---:|
| `origin/main` `0dd5671b` | 13.58 µs | 254 ms | 0.995 |
| `a4c51e80` (this branch) | 13.83 µs | 1,139 ms | 0.994 |

Both p99s show the laptop's 4 server CPUs near saturation at this rate; the 5800X3D
measured 3.5 ms (task 075). The run was cut short when the machine had to move.
