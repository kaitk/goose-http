# 03: h2 CONTINUATION fragment CPU amplification (P1)

Status: fixed (2026-12-21: per-header-block CONTINUATION cap of 64 implemented
in `h2.goose`, design approved by Codex Astra in
[review-2-results.md](review-2-results.md); regression test
`test/h2/h2_continuation_cap.goose` covers the full boundary matrix Codex
required and fails pre-fix exactly on the past-cap scenarios; h2 area 14/14,
h2spec 145/145; generated-C diff shows zero added instructions on the
single-frame HEADERS path)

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

## Implementation (2026-12-21, design approved by Codex Astra)

- `H2_CONTINUATION_CAP = 64` beside the other budget constants (`h2.goose:31-40`),
  with a comment noting that an application raising `max_head` far past the
  default can meet this fixed cap first (Codex's compatibility caveat).
- `H2Conn.fb_fragments` beside the `fb_*` fields: reset to 0 when a
  fragmented HEADERS starts a block, incremented per CONTINUATION, and past
  64 the connection ends with ENHANCE_YOUR_CALM — before the fragment's
  payload is gathered or decoded, and before the empty-fragment control
  charge. 65 total frames per block including the HEADERS.
- Single-frame HEADERS never touch the counter. Fragmented trailer blocks
  share the gathering path and are capped identically.
- Codex approved the field against the repo's no-fields rule: intrinsic
  parser accounting, covered by the flood-budget precedent in the same
  struct; the general-purpose connection struct, `Reply` and `Config` are
  untouched.

Regression test `test/h2/h2_continuation_cap.goose` (raw-crafted frames for
exact fragment counts), covering Codex's required matrix: 63 and 64
CONTINUATIONs accepted, 65 refused with GOAWAY ENHANCE_YOUR_CALM (also when
the 65th is final), two capped blocks in a row on one connection, fragmented
trailers at and past the cap, a single-frame HEADERS after a fragmented
block, the empty-fragment control budget still tripping across two blocks,
and a one-large-CONTINUATION control. Verified pre-fix: the past-cap
scenarios are accepted (`s1=200`) where the cap refuses them (`goaway=11`);
everything else unchanged.

Hot-path cost, from the generated C (-O2) diffed before/after:
- Single-frame HEADERS (every normal request): **zero added instructions** —
  the branch is byte-identical; the counter reset sits only in the
  fragmented-block else-branch.
- Per CONTINUATION frame: one checked add plus one compare and one
  not-taken branch (~6-8 instructions), against the ~4.4 µs per frame it
  bounds.
- `H2Conn` grows 2777 → 2785 bytes (+8, one i64) per h2 connection.
- Empirical h2load before/after (Mac loopback, same method as file 01):
  runs overlap within the machine's noise; no systematic difference.

## Acceptance criteria

- [x] Fragment count bounded per the vetted design: 64 CONTINUATIONs per
      header block, ENHANCE_YOUR_CALM past it, counter reset per block
- [x] Regression test: the tiny-fragment flood is cut off (GOAWAY
      ENHANCE_YOUR_CALM at the 65th fragment, also when final) where it
      previously ran unbounded; 63/64 accepted; equal-wire large-fragment
      control accepted; trailers capped identically; single-frame HEADERS
      unaffected; control budget still enforced
- [x] h2 tests and h2spec pass (14/14 area at -O0 and -O2; h2spec 145/145)
- [x] No hot-path cost on normal requests (generated-C diff: zero added
      instructions on the single-frame path; +8 bytes per h2 connection;
      h2load before/after within noise)
- [x] External vetting recorded (2026-12-21: P1 provisional, per-block cap
      preferred; design approved by Codex Astra in
      [review-2-results.md](review-2-results.md))
