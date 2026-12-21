# 02: h2 refusal RSTs bypass the reset budget (P1)

Status: parked as P2 by external vetting, pending maintainer confirmation
(2026-12-21: vetting downgrades P1→P2 — measured per-frame cost low, TLS
sealing and larger refusal heads unmeasured; says decide which refusal cases
count before adding charges)

The v0.8.9 reset-flood fix charges client `RST_STREAM` frames against
`H2_RESET_BURST` (512, refilled 32/s, `h2.goose:25-34`), but server-generated
refusal resets are never charged, so the budget is bypassable — the
MadeYouReset class (CVE-2025-8671): defenses that count only client resets are
defeated by resets the server itself is induced to send.

## Finding

`refuse_new` (`h2.goose:901-912`), the max-concurrent-stream refusal
(`h2.goose:1202-1205`), and the 431/414/413/417 paths (`h2.goose:1224-1243`)
write `RST_STREAM` without `spend_reset`; only client RSTs (`h2.goose:1426-1434`)
and fault paths (`h2.goose:683-693`) are charged.

Observed PoC: 600 `HEADERS` frames encoding `:method CONNECT` (12.6 KB wire)
each draw a 501 `HEADERS` plus `RST_STREAM`, no GOAWAY, and the connection
stays alive and serving afterwards. At 20,000 frames (420 KB wire): 20,000
refusal HEADERS + 20,000 RSTs, no GOAWAY, connection alive; measured CPU
0.01 s and RSS +384 KB on the macOS emulated ring. The intended cap (512 burst,
32/s refill) never tripped — observed ~4,000 resets/s, unbounded, with each
fresh HEADERS refreshing the idle deadline (`h2.goose:1394`).

Severity note for vetting: per-frame CPU measured low on this loop, so the
observed impact is the unbounded work/output rate against an intended cap
(worse on TLS-h2, where each refusal is sealed, and with larger refusal
heads). The control bypass itself is observed fact; final severity is the
maintainer's call.

## Proposed fix

Charge `refuse_new`, the concurrency refusal, and the 4xx refusal paths with
`spend_reset`, so server-generated resets count against the same budget as
client resets. Open for vetting: interop risk — legitimate clients that probe
with many refused streams (CONNECT, over-limit headers) could trip the budget;
check against `scripts/test-h2spec.sh` and the h2 tests.

## Vetting (2026-12-21)

[vetting-results.md](vetting-results.md) recommends P2 (internal backlog), not
P1: the observed impact is an unbounded work/output rate against an intended
cap with low measured per-frame CPU (0.01 s for 20,000 frames, +384 KB RSS);
what raises the cost (TLS-h2 sealing, larger refusal heads) is unmeasured. It
also distinguishes `refuse_new` (sends HEADERS before its conditional reset,
:h2.goose:901-912 — re-checked, confirmed) from unanswered refusals
(:1202-1205, :1284-1289), and says which cases count must be decided before
adding charges, keeping any charge on refusal paths only. Agrees the
closed-stream WINDOW_UPDATE item stays parked (task 08). Disagrees with this
file's P1 label; the maintainer confirms the final severity.

## Acceptance criteria

- [ ] Refusal paths charge `spend_reset`
- [ ] Regression test: a refusal flood trips the budget (GOAWAY
      ENHANCE_YOUR_CALM) where it previously did not
- [ ] h2 tests and h2spec pass (no false positives on legitimate clients)
- [x] External vetting recorded (2026-12-21: downgraded to P2, parked pending
      maintainer confirmation)
