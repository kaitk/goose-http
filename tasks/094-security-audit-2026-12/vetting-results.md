# Vetting results — task 094 (received 2026-12-21)

External review of the audit, answering [vetting-prompt.md](vetting-prompt.md):
a main review plus a second review of Gemini Neon's scoring, saved from the
reviewer's output (`goose-http-094-vetting.md`) into this folder for durability.
Treated as unverified input; the continuing session adversarially checked its
file:line claims against the code (all confirmed) and found one point the
maintainer must settle: the fix-01 design choice (see
[01](01-h2-window-abort.md)#vetting-2026-12-21).

Note (added before shipping): the branch history was rewritten to remove
machine-specific paths, so the commit hashes in this verbatim answer
(`379a3ec3`, `6eb156d6`) refer to the pre-rewrite branch. `4fa11fda`
(tag `v0.8.16`, on main) is unchanged.

---

# goose-http v0.8.16 security audit review

Fix the HTTP/2 process abort first. Next, guarantee HTTP/3 slot reclamation and
bound HTTP/2 header fragmentation. I recommend retaining one P0 and two P1s, one
of them provisional. Only the symlink documentation decision is settled.

## Scope and evidence

Reviewed on 2026-12-21. The code under review is v0.8.16 (`4fa11fda`). The
`secaudit` branch at `6eb156d6` contains the audit and revised symlink wording.
File references are relative to the repository root. Audit file numbers refer
to `tasks/094-security-audit-2026-12/`.

The original audit required observed remote, pre-authentication impact for
P0/P1. Its authors ran loopback experiments on macOS arm64 with Goose v2026.6.
All measurements below come from that audit. I reviewed source and the reported
evidence. I did not rerun the experiments, benchmark fixes, or independently
verify interoperability. P2 here means keep in the internal backlog. The audit
excludes P2s from its published findings when a P0 or P1 exists.

| Prompt # | Audit file | Finding | Original | Recommendation |
|---|---|---|---|---|
| 1 | 01 | HTTP/2 process abort | P0 | P0 |
| 2 | 07 | Static files and symlinks | P1 | Close as documented behavior |
| 3 | 02 | HTTP/2 refusal reset accounting | P1 | P2 |
| 4 | 03 | HTTP/2 CONTINUATION CPU cost | P1 | P1 provisional |
| 5 | 04 | Compression encoder retention | P1 | P2 |
| 6 | 05 | HTTP/1 repeated parsing | P1 | P2 |
| 7 | 06 | HTTP/3 connection slot lifetime | P1 | P1 |

## Recommendations in priority order

### 1. Preserve HTTP/2 response completion under flow control

The audit reports a process-wide bounds failure with a streaming handler,
a successful control, and two independent reproductions. The negative stream
window is legal. The defect is using a negative length for a slice in
`h2.goose:699–715`. Preserve the signed window. The gather threshold at
`h2.goose:998` explains when the example handler runs. It is specific to the
reproduction.

Prefer candidate A, which defers the final DATA frame. [RFC 9113 §6.9.1](https://www.rfc-editor.org/rfc/rfc9113.html#section-6.9.1)
allows an empty final DATA frame with no available space.
[Section 6.9.2](https://www.rfc-editor.org/rfc/rfc9113.html#section-6.9.2)
specifically requires waiting for positive credit after a negative window.
Candidate B immediately sends an empty final frame and leaves that compliance
question unresolved. [nghttp2](https://github.com/nghttp2/nghttp2/blob/master/lib/nghttp2_session.c#L1864-L1876)
defers DATA when its read allowance is zero. [Rust h2](https://github.com/hyperium/h2/blob/master/src/proto/streams/prioritize.rs)
treats zero-length DATA as having capacity. These are source comparisons only.

The main design risk is losing the response end or waiting indefinitely.
`queue` equates bytes consumed with completion (`h2.goose:741–757`). The drain
expects buffered output and positive room (`:1608–1627`). The stall detector
recognizes buffered bytes or an eligible streaming callback (`:294–312`).
The timeout at `:1742–1744` depends on that detector. An empty pending end
alone therefore has no guaranteed timeout.

Require exactly one response end, intact trailers, valid slice bounds and
bounded cancellation under `write_ms` if progress stops. Check zero credit
separately from recovery after negative credit. Keep ordinary sends free of
new shared state. The smallest compliant implementation remains open.

### 2. Guarantee HTTP/3 slot reclamation

The audit reports about 80 MB of additional resident memory after 5,000
datagrams, unchanged after 35 seconds. Resident memory can stay high after
logical release. The stronger evidence is the disconnect between connection
allocation, packet processing and timer enrollment in `h3.goose:1826–1844`,
`:1719–1742`, `:1772–1788`, `:938–944` and `:1267–1273`.

Give each new slot a guaranteed expiry or release it when admission fails.
Preserve established connection state. Review the side effects of calling
`h3_touch` because touched connections also enter service and flush processing
(`:3454–3465`). Verify that live slot counts return to baseline and capacity
is reusable. The audit's claim that recovery requires restart remains unverified.

### 3. Bound HTTP/2 header fragmentation

Audit file 03 reports 4.69 CPU seconds versus 0.07 for similar wire volumes.
Cost scaled approximately linearly with frame count. The measurements do not
isolate copying costs. Service remained responsive in the reported run.
I provisionally retain P1 because of the large CPU difference at equal wire
volume. Evidence of ordinary traffic latency under load would settle the rating.

Prefer a per-header-block fragment limit. Charging every fragment to the shared
control budget could penalize unrelated requests on a multiplexed connection
(`h2.goose:23–34,1407–1417`). Keep single-frame headers unaffected. Treat 64
as a proposed limit pending compatibility evidence. Existing coverage includes
`test/h2/frames.goose:162–183`, `test/h2/driver.goose:820–840`,
`test/h2/h2_stream_idle.goose:1–4,114` and `scripts/test-h2spec.sh:73–88`.

### 4. Bound retained compression storage

The audit reports about 207 MB resident after 200 compressed streams closed,
versus about 38 MB for identity encoding. The worker intentionally reuses
encoders (`compression.goose:132–151,180–190,226–233`). The 16 GB estimate
is an extrapolation. Exposure requires a streaming route with compression.
Revisit P1 if realistic service limits demonstrate exhaustion.

Prefer bounded reuse. Freeing every encoder could impose allocation costs on
every compressed response. Including codecs in `memory_budget` changes the
contract in `budget.goose:1–17`. Decide capacity before committing headers.
Use identity only when negotiation permits it. Define an explicit temporary
failure when capacity is unavailable and avoid indefinite waits.

### 5. Reduce HTTP/1 reparsing

The audit reports 4.49 CPU seconds for fragmented delivery versus 0.01 for
bulk delivery. Read frequency and scheduling also changed. The reported ratio
cannot isolate parser cost or establish sustained loss of service.
See `http.goose:1079–1107` and `message.goose:193–196,451–460,500–503,620–625`.

If a work budget is used, scope it to the incomplete operation and reset it
between requests. Verify that legitimate fragmented requests still complete.
Measure ordinary complete requests and distinguish parser CPU from I/O costs
before choosing a threshold or undertaking an incremental parser rewrite.

### 6. Clarify HTTP/2 reset accounting

The audit reports 20,000 refusal resets, 0.01 CPU seconds and about 384 KB of
additional resident memory. The policy comment at `h2.goose:23–34` covers
client resets and error-induced resets before an answer. `refuse_new` sends
headers before its conditional reset (`:901–912`). Distinguish that case from
unanswered refusals (`:1202–1205,1284–1289`).

Decide which cases count before adding charges. Keep them on refusal paths
and check that ordinary rejected requests do not cause unexpected disconnects.
TLS and larger response costs remain unmeasured. Keep closed-stream
WINDOW_UPDATE parked given the low measured cost in audit file 08, lines 9–12.

### 7. Keep the symlink documentation decision

The lexical path check does not guarantee filesystem containment. The revised
`docs/api.md:554–560` explains that opening follows links. Serve trusted trees.
Existing links, extracted archives, repository checkouts and shared upload
directories can expose readable files outside the intended root. A remote
reader need not have created the link.

Comparable behavior is documented by [nginx](https://nginx.org/en/docs/http/ngx_http_core_module.html#disable_symlinks),
[Apache](https://httpd.apache.org/docs/2.4/mod/core.html#options),
[Go](https://pkg.go.dev/net/http#Dir) and [Python](https://docs.python.org/3/library/http.server.html#security-considerations).
Node's [send implementation](https://github.com/pillarjs/send/blob/master/index.js)
uses ordinary filesystem operations that follow links.

## Remaining evidence gaps

Audit file 08, lines 56–81, lists candidates that remain unconfirmed.

- **TLS reuse.** The socket probe at `client.goose:305–309` and TLS reads at
  `:379–387` observe different layers. [OpenSSL buffering](https://docs.openssl.org/3.5/man3/SSL_pending/)
  explains why socket state alone is inconclusive. The report does not
  establish response misassociation or cross-user impact.
- **HTTP/3 sparse storage.** `test/expected/window_growth.out:1–5` shows
  2,097,152 bytes held for two streams and subsequent window behavior. That
  unit fixture does not establish sustained production memory pressure.
- **Other candidates.** Keep the blocking WebSocket client and Linux and
  Windows cases unconfirmed. Describe negative experiments as “not reproduced
  under the tested conditions” unless a code or protocol invariant rules them out.

For the next review, distinguish observed service impact from extrapolation.
The main judgment call is whether the CPU evidence for finding 4 warrants P1
while finding 6 remains P2. The former compares similar wire volumes with
consistent frame-count scaling. The latter varies socket delivery and reports
inconsistent scaling. Neither experiment measured ordinary request latency.

## Second review of Gemini Neon's scoring

No severity changes. Gemini cites the same measurements for findings 5 and 6.
The new observations change how to assess the proposed fixes.

- **Compression contract.** Both `compression.goose:169–180` and the public
  usage example in `test/compression/compressed.goose:193–201` write the coding
  header before acquiring an encoder. Silent identity fallback inside
  `take_compressed` would mislabel the body. Preserve the low-level contract.
  The whole-body JSON path (`server/dataset.goose:145`, `compression.goose:117–122`)
  bypasses the streaming pool. Measure streaming routes such as
  `server/routes.goose:200,323` for pool changes.
- **HTTP/2 completion.** A slice-only clamp leaves negative progress and
  incorrect window accounting at `h2.goose:709–711`. A deferral design must
  also account for the handler-only wait predicate at `h2.goose:274–284`.
  The nghttp2 source cited above contradicts the claim of unanimous support
  for candidate B. No instruction counts were measured.
- **HTTP/3 admission.** Prefer prompt release of newly allocated state after
  definitive admission failure. A timer alone still occupies capacity until
  expiry. A scheduling flag alone does not establish authentication status.
- **Evidence limits.** The 2 MiB HTTP/3 connection window is initial and can
  grow (`h3.goose:73,1499`). The fixture at `test/h3/window_growth.goose:22–29`
  counts successes without asserting a specific rejection code. The TLS
  analysis adds no observed cross-request failure. Both remain unconfirmed.
