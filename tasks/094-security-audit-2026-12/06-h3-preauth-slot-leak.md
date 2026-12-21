# 06: H3 pre-auth connection-slot leak, no expiry (P1)

Status: proposed (2026-12-21: confirmed by observed PoC; fix pending vetting)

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

## Acceptance criteria

- [ ] Failure paths free or arm the slot per the vetted design
- [ ] Regression test under `test/h3/`: crafted failing datagrams leave no
      unexpiring slots (slot count and memory return after the idle constant)
- [ ] h3 tests pass (`scripts/test-h3.sh` where runnable)
- [ ] External vetting recorded
