# 06: H3 pre-auth connection-slot leak, no expiry (P1)

Status: fixed (2026-12-21: datagram-loop admission ownership implemented in
`h3_datagram`; regression test `test/h3/h3_failed_admission.goose` shows the
leak pre-fix (open count pins at the cap, capacity exhausted) and passes
post-fix; h3 area 29/29 and the aioquic end-to-end run 13/13 pass)

On an H3 listener, a datagram that fails packet authentication after
`h3_accept` has already admitted it leaves a live connection slot with no idle
timer and no sweep — pre-handshake, no valid packet needed. Conditions: the
optional `http.h3` module, an H3 listener (TLS/ALPN `h3`), and a QUIC-capable
goose-tls.

## Finding

`h3.goose:1826-1840` calls `h3_accept` (which checks `h3open < h3max_conns`,
sets `live = true`, increments `h3open`) at line 1828 **before** `h3_packet`
authenticates at line 1840. Header-unprotect and AEAD-open failures return
directly (`h3.goose:1719-1720`, `1737-1742`) without `h3_touch` or `h3_free`;
the success-path touch is only at `:1788`. Only touched connections are armed
in the timer heap (`h3.goose:938-944`, `1267-1273`, `3454-3520`, `3490-3520`)
and there is no independent idle sweep, so the failure state is `live = true`,
`touched = false`, `timer_at = 0`, no timer entry. `quic.goose:177-180` also
accepts a zero long-header Length.

Observed PoC (example h3 server with a scratch self-signed cert, UDP 8443):
5,000 crafted 1,200-byte Initial datagrams (version 1, fresh 8-byte DCID each,
empty token, zero Length, padded; 6 MB of wire in 0.13 s):
- RSS 7,280 KB → 87,072 KB (**+~16 KB per datagram**; the three inline
  512-entry `i32` lists at `h3.goose:569-583` alone are 6,144 bytes per slot).
- After a 35 s wait — past `H3_IDLE_MS` 30,000 — RSS unchanged at 87,072 KB:
  nothing expires. Server alive throughout.
- Filling one worker's default 16,384-slot cap costs ~16k datagrams (19 MB of
  wire) and retains ~260 MB per worker; recovery needs a restart.

## Proposed fix

On every post-accept failure path, free the slot or arm the idle timer
unconditionally (touch before authentication, or free on authentication
failure); optionally authenticate before `h3_accept`. Open for vetting: which
is smallest and safest for handshake state, and whether zero-Length should
also be rejected (it would not fix the leak alone).

## Vetting (2026-12-21)

[vetting-results.md](vetting-results.md) confirms P1. Its strongest evidence
is the code disconnect, re-checked and confirmed: `h3_accept` admits
(`h3.goose:1826-1844`, accept at :1828 before `h3_packet` authenticates at
:1840), the failure paths return without touch or free (:1719-1742), the
success-path touch is only at :1788, and only touched connections get
`h3_arm`'d into the timer heap (:1267-1273, :3454-3474) — so an accepted
connection whose first packet fails authentication keeps `live = true` with
its `idle_at` never enforced. It prefers **prompt release of newly allocated
state after definitive admission failure** (a timer alone still occupies
capacity until expiry; a scheduling flag alone does not establish
authentication), and warns that `h3_touch` has side effects — touched
connections also enter service and flush processing (:3454-3465) — so
touch-before-auth would run service/flush on an unauthenticated connection.
It notes RSS can stay high after logical release, so the regression test
should verify live slot counts return to baseline and capacity is reusable,
not RSS alone. The audit's claim that recovery requires restart remains
unverified. Zero-Length rejection alone would not fix the leak.

## Agreed design (2026-12-21, with Codex Astra)

Admission ownership in the datagram loop (`h3_datagram`, :1806-1844), not a
flag threaded into `h3_packet`. The loop already knows when lookup failed and
`h3_accept` succeeded; it holds a `fresh` flag for that allocation and, after
the first `h3_packet` call, applies the invariant Codex stated: **a newly
allocated connection must either enter the managed lifecycle or be released
before admission processing finishes.** Concretely: if the fresh connection is
still live but untouched (no success-path touch at :1788, no `h3_close_conn`
touch at :936), `h3_free(ci)` releases it and the loop breaks. The flag is
consumed on the first packet, so coalesced packets and later datagrams get
ordinary established-connection semantics (an unconditional untouched-cleanup
would be wrong: `h3_pass` clears `touched` at :3470). This avoids enumerating
failure branches inside `h3_packet`: missing-keys, unprotect-failure and
AEAD-failure returns all leave the fresh connection untouched and are reclaimed;
reserved-bit and AEAD-limit closes touch via `h3_close_conn` and keep their
closing lifecycle; a duplicate packet number cannot occur on a fresh
connection (receive ranges start empty, `quic.goose:211`).

Regression test under `test/h3/` (in-process, like `short_initial.goose`):
crafted failing datagrams return the live count to baseline immediately,
capacity is reusable, lookup state is released, normal admission still reaches
service and timer processing, invalid packets against an established
connection preserve its state, and coalesced processing preserves an already
admitted connection. Live ownership and capacity reuse are the pass/fail
criteria, not RSS (allocator retention).

## Acceptance criteria

- [x] Failure paths free or arm the slot per the agreed design
      (datagram-loop admission ownership): `h3_datagram` holds a `fresh` flag
      for a connection it accepted itself and, after the first `h3_packet`,
      frees it with `h3_free` when it is still live but untouched; the flag is
      consumed on the first packet, so coalesced packets and later datagrams
      keep established-connection semantics
- [x] Regression test under `test/h3/` (`h3_failed_admission.goose`, in-process
      like `short_initial.goose`): five failing datagrams against a cap of 2
      keep the open count at baseline and lookups at -1 (slot and lookup
      entries released), a direct accept succeeds after the flood (capacity
      reusable), and a failing packet against an established connection leaves
      it live. Verified pre-fix as a clean golden mismatch: open pins at 1
      then 2, lookups return the leaked indices, the accept fails, open ends
      at 2 — the leak, not a crash. Live ownership and capacity reuse are the
      criteria, not RSS
- [x] h3 tests pass: area 29/29 at -O0 and -O2; `scripts/test-h3.sh` (Docker +
      aioquic against `examples/h3`) 13/13 — full QUIC handshakes, every route,
      identity/br/gzip, so normal admission still reaches service
- [x] External vetting recorded (2026-12-21: P1 confirmed, prompt-release
      design preferred; design settled with Codex Astra in
      [plan-review-results.md](plan-review-results.md))
- Hot-path note: the change adds one local init per received datagram and one
  load plus one not-taken branch per packet (the `fresh` check sits inside
  the packet loop, so coalesced packets pay it too — corrected per Codex's
  review 2); on the new-connection path only, two bounds-checked field loads
  and, on release, the `h3_free` call. None of the recorded benchmark
  workloads (`docs/benchmarks.md`: plaintext and compressed JSON, both h1)
  exercises the h3 receive path, and no h3 benchmark exists in the repo.
