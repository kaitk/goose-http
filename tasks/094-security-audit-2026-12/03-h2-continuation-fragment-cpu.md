# 03: h2 CONTINUATION fragment CPU amplification (P1)

Status: vetted P1 provisional, fix design preferred by vetting, pending
maintainer confirmation (2026-12-21: vetting retains P1 provisionally —
ordinary-traffic latency under load would settle it — and prefers a
per-header-block fragment limit (64 proposed) over charging the shared
control budget)

A client sends header-block fragments as many tiny CONTINUATION frames; each
frame costs the server ~4.4 µs regardless of payload size, and only *empty*
non-final CONTINUATIONs are charged against the control budget, so the byte
cap bounds memory but not frame count or CPU. CVE-2024-27316 class (there the
issue was memory; here memory is capped and CPU is the amplifier).

## Finding

`h2.goose:1407-1410` calls `spend_control()` only when a CONTINUATION is empty
and non-final; every other fragment passes the byte cap and does an exact-size
`spill.realloc_slice` (`h2.goose:1415`; the pool copies the run when it moves,
stdlib `slice_pool.goose:24-38`). The gathered-block cap is
`2 * max_head + max_frame` = 32,768 bytes by default.

Observed PoC (workers=1, h2c, interleaved connections, round-robin fragments):
- Attack: 64 connections × 16,000 one-byte CONTINUATIONs (10.2 MB wire,
  1.02M frames) → server CPU **4.69 s**.
- Control, equal wire bytes: 320 connections × 32 fragments of 1,000 bytes
  (10.3 MB, 10,240 frames) → CPU **0.07 s**. 67× at equal wire.
- Scaling K = 16,000 / 8,000 / 4,000 (64 conns, 1-byte fragments): 4.69 / 2.25 /
  1.10 s — linear in frame count, ~4.4 µs per frame.
- Implication: ~2 MB/s of tiny fragments pins one worker core; a fast client
  pushes 10 MB in under a second. Liveness stayed acceptable in the test only
  because the Python client was the bottleneck.

## Proposed fix (open for vetting)

- Charge every CONTINUATION fragment against the control budget, or cap
  fragments per header block (e.g. 64), or amortize the pool growth. Open
  questions: false-positive risk for legitimate clients that fragment header
  blocks (h2spec interop — `scripts/test-h2spec.sh` exists), and hot-path cost
  of the charge on the normal single-HEADERS path.

## Vetting (2026-12-21)

[vetting-results.md](vetting-results.md) retains P1 **provisionally**: the
67× CPU difference at equal wire volume with frame-count-linear scaling is
real, but the measurements do not isolate copying costs and no ordinary
request latency under load was measured — that evidence would settle the
rating. It prefers a **per-header-block fragment limit** (64 proposed,
pending compatibility evidence) over charging every fragment to the shared
control budget, which could penalize unrelated requests on a multiplexed
connection (`h2.goose:23-34,1407-1417` — re-checked, confirmed: only empty
non-final CONTINUATIONs are charged today). Single-frame headers must stay
unaffected. Existing coverage named: `test/h2/frames.goose:162-183`,
`test/h2/driver.goose:820-840`, `test/h2/h2_stream_idle.goose`,
`scripts/test-h2spec.sh:73-88`.

## Acceptance criteria

- [ ] Fragment count bounded or charged, per the vetted design
- [ ] Regression test: the tiny-fragment flood is cut off (connection error)
      where it previously ran unbounded; equal-wire large-fragment control
      still accepted
- [ ] h2 tests and h2spec pass
- [ ] No hot-path cost on normal requests (benchmark check)
- [x] External vetting recorded (2026-12-21: P1 provisional, per-header-block
      fragment limit preferred; pending maintainer confirmation)
