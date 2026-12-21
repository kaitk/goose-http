# 08: Parked minors, needs-validation candidates, refuted checks

Status: recorded (2026-12-21) — parked items stay out of reports unless they
chain into a P0/P1 or are fixable with a small clear change with no hot-path
cost; needs-validation items name the exact missing fact and a safe plan.
Vetted 2026-12-21 ([vetting-results.md](vetting-results.md)): the vetting
keeps the TLS session-reuse and H3 sparse-STREAM candidates unconfirmed (no
observed cross-request failure; the unit fixture does not establish production
memory pressure) and asks that negative experiments be described as "not
reproduced under the tested conditions"; it agrees the closed-stream
WINDOW_UPDATE item stays parked.

## Parked (below the bar; candidates for trivial no-hot-path-cost fixes)

- Closed-stream `WINDOW_UPDATE` flood is uncharged (`h2.goose:1455-1465`):
  observed 200,000 frames, no GOAWAY vs the 100-burst control, connection
  alive — but measured CPU negligible (0.01–0.03 s; the lookup
  `h2.goose:655-658` is ~1.2 ns/entry). Trivial fix: charge before lookup.
- Interim 1xx cumulative byte cap regressed: `CHANGELOG.md:641-643` promised
  8 KB total for pre-final 1xx heads; `response.goose:116-122` clears the
  buffer per head and `:200-206` limits only the count to 16, so ~128 KB is
  accepted. Small fix: a cumulative counter (restores documented behavior).
- libssl ALPN callback `memcpy(NULL, 0)` UB when ALPN is absent
  (goose-tls `shim/tls.c:370-386`) — lives in the goose-tls repo, not here.
  Trivial fix: guard with `if (alpn_len)`.
- `cookie.goose:65-75` emits `SameSite=None` without `Secure` despite the
  comment at `:58` — small off-hot-path guard possible.
- WebSocket client: no Close-code/reason-UTF-8 validation
  (`wsclient.goose:147-153`), non-minimal payload lengths accepted on both
  sides (`websocket.goose:256-281`, `wsclient.goose:341-365`), 101 head-limit
  overshoot 8,193–9,216 bytes (`wsclient.goose:265-279`).
- No `Origin` check in the server WebSocket handshake (`websocket.goose:101-113`)
  — application policy; the plod side documents/handles origins (plod commit
  `cd3e0c47`).
- `Session.via` is not part of the connection-reuse key (`client.goose:302-305`,
  `:312`) — requires application mutation.
- Pure-Goose ALPN negotiation is quadratic with very large configured lists
  (goose-tls `server.goose:564-570`) — configuration-dependent.
- Malformed trailing PEM treated as EOF (goose-tls `shim/server.c:212-220`,
  `shim/tls.c:155-165`) — operator-supplied material.
- Windows ACME private-key ACL is a no-op (goose-acme `shim/mode.c:17-22`) —
  local only, different repo.
- Progress-trickle connections outlive inactivity timeouts (documented
  behavior, `CHANGELOG.md:321-333`); direct-file waits exclude the file from
  the waiting-writer check (`docs/known-issues.md:83-89`, small fix noted
  there); gather-pool fragmentation (`docs/decisions.md:968-970`); 24-bit
  io_uring tag generation wrap (theoretical); `mail_own` checks no box
  generation (`shim/mail.c:252-256`, app-misuse precondition); H3 does not
  enforce `max_fields` (bounded by `max_head`); H3 requests before client
  SETTINGS; H3 has no 16-byte method limit; H3 `Expect: 100-continue` unused;
  Initial padding can overshoot anti-amplification credit by ≤1,136 bytes
  (`h3.goose:2226-2251`).
- Basic auth: the library only decodes and splits credentials
  (`auth.goose:31-52`); no constant-time compare helper exists — applications
  must compare themselves (goose-hash provides `equal`). Noted for the later
  plod audit.
- goose-acme: CA-controlled fixed-capacity appends can abort before validation
  (`order.goose:33-42`, `81-90`, `105-119`, `211-230`, `273-280`) — requires a
  malicious or compromised configured CA; downstream dependency, outside the
  server bar.

## Needs validation (source evidence, no observed PoC yet; plans in the audit session scratch)

- TLS session-reuse poisoning (outbound client): the reuse probe checks the
  raw socket, not plaintext already buffered in the OpenSSL BIO
  (`client.goose:305-309`, `379-387`; goose-tls `tls.goose:302-304`). Plan: a
  local TLS upstream sending two coalesced records, then a second request on
  the same `Session`. Client-side; cross-user impact if a Session is shared
  across proxy users.
- WebSocket control-frame flood on the blocking client (`wsclient.goose:137-146`
  answers every ping and continues; default overall deadline −1). Plan: a
  malicious local WS server flooding empty pings; measure lane pin and CPU.
- H3 sparse-STREAM offsets commit window-sized receive runs (`h3.goose:339-354`;
  the runtime default-fills growth). The repo's own golden
  `test/expected/window_growth.out` records "2 streams taken, 2097152 bytes
  held" from 16 frame bytes; not re-run live (needs a valid QUIC handshake —
  `scripts/h3_client.py` may drive it).
- C1: native io_uring receive buffers not returned on EOF/error completions
  (`uring.goose:800-847` gives back only for `res > 0`; 64 buffers per ring
  by default, `http.goose:149-151`). Linux-only; Docker is available on the
  audit machine — plan: linux-x64 build in a container, 64×workers
  connect+`SHUT_WR` flood, observe parked receives/ENOBUFS.
- C3: Linux emulated-ring completion queue grows without bound during an
  accept flood (`shim/ring_epoll.c:743-756`, `291-307`). Linux-only.
- Windows path variants: `..%20` trailing-space/dot normalization and
  reparse-point following — needs a Windows run.

## Refuted (observed or code-confirmed; do not re-report without new evidence)

- Accept-RST livelock (C2): 8 and 32 flood threads of connect+RST-before-accept
  against both `serve_epoll` (kqueue) and `http::serve` (emulated ring) on
  macOS: 0 liveness failures, max latency 26 ms. Linux epoll / Windows IOCP
  untested.
- Emulated-ring completion-queue growth (C3) on macOS: 3,000 idle connections
  in 0.61 s → RSS +960 KB, CPU 0.06 s, liveness 5 ms.
- Request smuggling (CL/TE, duplicate CL, TE obfuscation, chunk syntax,
  `MAX_CHUNK_LINE`, obs-fold, bare LF), h2c `Upgrade` smuggling (explicitly
  unsupported), pipelined desync, field-memo poisoning.
- HPACK: integer overflow, index out of range, dynamic-table update beyond
  advertised max, Huffman expansion; QPACK dynamic table (zero capacity
  advertised); pseudo-header order/duplication/Host-`:authority` agreement.
- TLS: version floor (1.3 both backends), certificate-load fail-open, ALPN and
  SNI bypass, client-cert verification disabled, ticket/resumption bypass,
  0-RTT, crafted ClientHello/Finished/record aborts, QUIC-rotation double-free
  allegation, §7.10 pointer retention in the TLS/hash/compress shims.
- C shim: direct Goose-buffer overwrites, `ur_take` bounds, large-send
  truncation, kernel ABI layouts, ring send-side lifetime, `mail.c` slot reuse,
  `store.c`/`shared.c` generation and refcount logic, remote SIGPIPE.
- Files/routing: lexical traversal (escaped `/`, empty segments, dot segments,
  double encoding, NUL/backslash/colon/drive letters), range parsing overflow,
  conditional-request parsing, router encoded-separator matching, media parser
  aborts, direct-client IP spoofing via `Forwarded` (untrusted peers are not
  read; empty trusted list trusts none), static-file response splitting.
- Bodies/forms: request decompression bombs (goose-compress has no decoder;
  response encoders only), chunk-framing bypass of `max_body`, multipart
  per-part retention and boundary aborts, filename traversal (no file I/O in
  `form.goose`), urlencoded/cookie/auth/media parsing aborts, h2 gathered-body
  limit bypass.
- Response/WebSocket: CRLF injection into response fields, Location,
  Set-Cookie (all validated), unmasked client frames (refused 1002), 64-bit
  length DoS, fragmentation state machine, UTF-8 and Close validation server
  side, handshake key/version checks, ResponseReader framing desync.
- Concurrency/limits: H1 head slowloris (total `request_ms`), PING/CONTINUATION-
  only idle bypass, gather/spill over-admission, blocked-writer budget leak,
  h2 stream slot capacity, timer table full, stale completions, the v0.5.16
  later-key fix (complete), worker-blocking DNS, accept/EMFILE abort,
  EPIPE as process kill, `max_requests=0` pipelining abort.
- CVE-crawl patterns mapped and refuted: chunked strictness, CL/TE and
  duplicate CL, per-request timeouts, HPACK/QPACK governance, decompression
  bombs on requests, byte-range disclosure, multipart DoS, h2c upgrade
  smuggling, h2/h3→h1 translation (no such path; the proxy uses ResponseReader),
  pseudo-header position-independent limits, read-loop zero-progress,
  connection reuse keyed by origin (except `via`, parked), HashDoS (goose-hash
  is used only for the WebSocket SHA-1; no attacker-keyed hash maps found in
  reviewed paths).
