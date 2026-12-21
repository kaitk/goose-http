# 04: Compression encoder pool grows with concurrency and never shrinks (P1)

Status: parked as P2 by external vetting, pending maintainer confirmation
(2026-12-21: vetting downgrades P1→P2 — the 16 GB figure is an extrapolation,
exposure needs a streaming compressed route; if revisited, prefers bounded
reuse and warns against silent identity fallback)

Applications that import `http.compression` and expose a streaming compressed
route (`begin_compressed`) let an unauthenticated client grow a worker-global
encoder pool to the concurrent-request high-water mark, retained after every
connection closes. Each zstd encoder is 1,010,955 bytes and each DEFLATE
encoder 470,702 bytes (goose-compress v0.1.7 README).

## Finding

`compression.goose:132-151` grows the pool to the most streams compressed at
once; `:180-190` appends an encoder per new slot; `:228-233` release only
clears `busy` — the arrays never shrink. `Compression` has no pool or byte cap
(`:31-43`), and `Config.memory_budget` covers blocked dynamic output, not codec
pools (`budget.goose:1-17`).

Observed PoC (mirror of `examples/compress`, one worker, port 8097): 200
concurrent connections sending `GET /count/1000000` with
`Accept-Encoding: zstd`, trickle-read to stay within `write_ms`:
- RSS 2,048 KB → 206,768 KB during (~1 MB per stream), and **206,784 KB after
  all 200 closed** — no shrink.
- Identity-encoding control, same shape: 2,048 → 37,808 KB (response output
  buffers only, the documented write-buffer high-water), also retained.
- At the default `max_conns` 16,384 the theoretical retained high-water is
  ~16 GB per worker. Pre-auth via `Accept-Encoding`; conditions: the app
  imports `http.compression` and has a streaming compressed route (the
  included example and the benchmark server's `/zstream` do).

## Proposed fix (open design questions, pending vetting)

- Cap the lender count or bytes and refuse/queue past the cap (behavior
  change: what does a past-cap request get — identity fallback or 503?),
- or free encoder storage on release (hot-path realloc cost per stream —
  must be measured against the compressed-JSON benchmark, 66.1k req/s in
  `docs/benchmarks.md`),
- or fold codec pools into `memory_budget`.
The repo rule is no hot-path cost for a feature; the vetting reviewer should
weigh which option preserves it.

## Vetting (2026-12-21)

[vetting-results.md](vetting-results.md) recommends P2: the ~16 GB retained
high-water is an extrapolation, and exposure requires an application with a
streaming compressed route; it says to revisit P1 only if realistic service
limits demonstrate exhaustion. If the pool is ever bounded, it prefers bounded
reuse over freeing every encoder (allocation cost per compressed response) and
warns that folding codecs into `memory_budget` changes that contract
(`budget.goose:1-17`). Its second review adds a hard constraint, re-checked
and confirmed: `begin_compressed` writes the coding header
(`compression.goose:169-180`) before `take_compressed` acquires an encoder,
and the public example (`test/compression/compressed.goose:193-201`) does the
same — so a silent identity fallback inside `take_compressed` would mislabel
the body; the low-level contract must be preserved, and any past-cap behavior
must be an explicit temporary failure decided before headers are committed.
The whole-body JSON path (`compression.goose:117-122`) bypasses the streaming
pool.

## Acceptance criteria

- [ ] Pool bounded per the vetted design
- [ ] Regression test: N concurrent compressed streams then close — retained
      memory bounded by the cap, not by N
- [ ] Compression tests pass; compressed benchmark re-run, no regression
- [x] External vetting recorded (2026-12-21: downgraded to P2, parked pending
      maintainer confirmation)
