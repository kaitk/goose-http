# Plan review — task 094 fixes 01 and 06 (received 2026-12-21)

Codex Astra (gpt-6.3-astra, read-only, ephemeral) review of
[fix-plan-prompt.md](fix-plan-prompt.md), run with the maintainer's go-ahead.
The continuing session and Codex reached agreement on both designs and
the scope; the agreed points are recorded in files 01 and 06. Verbatim
answer below (tool-call log kept in the session scratch).

---

## Verdict

- **01 — endorse B**, with a qualification about RFC interpretation and a slightly stronger regression matrix.
- **06 — endorse prompt release**, but prefer handling admission ownership in the datagram loop over threading a flag through packet processing.
- **Scope — agree.** Two independent fixes, with 03 awaiting a decision and 02/04/05 parked.

I reviewed the checkout read-only and fetched RFC 9113 directly. I made no edits, ran no servers or tests, and pushed nothing.

## 1. Candidate B versus A

**Agree with B, with one standards qualification.**

The relevant text is genuinely in tension.

[RFC 9113 §6.9.1](https://www.rfc-editor.org/rfc/rfc9113.html#section-6.9.1) explicitly permits an empty END_STREAM DATA frame when there is “no available space in either flow-control window.”

[RFC 9113 §6.9.2](https://www.rfc-editor.org/rfc/rfc9113.html#section-6.9.2) requires the sender to retain negative credit and says it “MUST NOT send new flow-controlled frames” until WINDOW_UPDATE restores positive credit.

My reading favors the frame-specific exception in §6.9.1. An empty END_STREAM DATA frame consumes zero flow-control credit, and a negative window provides no available space. The exception contains no explicit lower bound of zero.

However, §6.9.2 specifically addresses the negative-window case. A conservative implementer can reasonably read it as overriding the general permission. I would **not** describe B as unambiguously mandated or universally accepted by the RFC.

The implementation considerations favor B.

| Consideration | A | B |
|---|---|---|
| Preserves signed credit | Yes | Yes |
| Requires pending-end representation | Yes | No |
| Requires scheduler changes | Yes | No |
| Requires stall-accounting changes | Yes | No |
| Preserves existing zero-window behavior | Requires care | Yes |

The relevant code confirms these differences.

- `h2.goose:699–715` already distinguishes empty final DATA from ordinary DATA.
- `h2.goose:741–757` treats consuming all supplied bytes as completion.
- `h2.goose:1608–1627` drains buffered bytes only when positive room exists.
- `h2.goose:297–298` recognizes buffered DATA or an eligible streaming producer as blocked.

A therefore requires a coordinated change to several existing invariants. B fits the existing representation.

One correction to the plan's references: `h2_blocked` is at **297–298**. Lines 288–291 belong to `h2_offers_more`.

## 2. Window accounting and non-empty finals

**Agree. Clamp the computed length itself.**

The existing sequence at `h2.goose:703–712` uses the same `n` for four purposes.

| Operation | Line |
|---|---:|
| Determine the final frame | 704 |
| Determine the slice length | 706 |
| Advance the consumed-byte offset | 709 |
| Debit both windows | 710–711 |

Clamping only the slice leaves the latter operations inconsistent. Clamping the computed length preserves all four invariants.

For a negative stream window, the resulting behavior should be:

| Remaining response bytes | Final | Trailers | Result |
|---:|---|---|---|
| 0 | Yes | No | Empty END_STREAM DATA, unchanged credit |
| 0 | No | No | Nothing emitted |
| 1+ | Yes | No | Deferred, unchanged credit |
| 1+ | No | No | Deferred, unchanged credit |
| 0 | Yes | Yes | Trailing HEADERS |

The non-empty case still fails the guard at `h2.goose:705`. `queue` retains the unsent bytes and completion flag at `:750–756`.

Two refinements:

- Once `n` is nonnegative, the existing `max(n, 0)` in the `last` calculation at `:704` becomes redundant.
- I would drop the claim of **zero hot-path cost** unless generated code or measurement establishes it. The change needs no additional state, and the existing maximum operation makes an equivalent-cost implementation plausible. That is sufficient justification here.

## 3. Other HTTP/2 edges

**Agree with the proposed approach. No third design appears necessary.**

### Trailers

`h2.goose:700` permits an empty final DATA frame only when `st.head.len == 0`.

When trailers exist, `local_end` writes them at `:725–728`. The completion logic at `:745–748` reaches that path for an empty body.

B preserves this distinction. Add a regression assertion that trailers carry END_STREAM without a preceding empty END_STREAM DATA frame.

### Connection-level window

The connection starts with `H2_INITIAL_WINDOW` at `h2.goose:63`. The SETTINGS adjustment at `:1346–1347` modifies stream windows exclusively. Connection WINDOW_UPDATE processing is at `:1457–1458`.

Both DATA emission paths debit the connection window according to available credit (`:703–711`, `:1610–1618`).

I see no ordinary protocol transition here that makes the connection-level send window negative. The proposed clamp also prevents a negative computed length from reaching the slice regardless of which operand supplied it.

### Waiting and stall detection

`h2_waits` at `h2.goose:277–283` checks buffered bytes and handler waiting state. `h2_blocked` at `:297–298` checks buffered bytes or an eligible producer. The timeout check is at `:1742–1744`.

B introduces no pending empty end, so those functions require no change.

A would need explicit treatment of that state. Simply returning zero from `data_frames` would be insufficient because `queue` considers zero consumed bytes equal to an empty input's length and immediately invokes `local_end`.

### Regression coverage

One important distinction in `tasks/094-security-audit-2026-12/01-h2-window-abort.md:31–37` is that the one-byte **request** final still reaches an empty **response** end.

Consequently, the two proposed request variants do not independently establish that non-empty response DATA remains deferred.

I would include both of these additional assertions:

- A genuinely non-empty final **response** remains pending until credit permits transmission, then completes exactly once.
- An empty final leaves both flow-control counters unchanged and completes exactly once.

Keep the proposed zero-window and positive-window controls.

## 4. HTTP/3 failure paths and `h3_free`

**Agree with prompt release and with using `h3_free` for failed fresh admission.**

The ownership sequence supports this.

| Evidence | Location |
|---|---|
| TLS acceptance precedes slot allocation | `h3.goose:863–865` |
| Newly initialized connection becomes live | `:865–871` |
| Idle deadline assigned | `:876` |
| Both lookup entries installed and open count incremented | `:882–885` |
| Connection resources, TLS and lookup entries released | `:889–902` |
| Slot returned and open count decremented | `:903–906` |

The packet failure paths precede frame processing at `:1770`. For the proposed fresh-admission failures, no application stream has been created and no packet has been queued for transmission by that processing path.

`h3_free` also checks ownership of the original-DCID mapping before removing it (`:901–902`).

### Return-path classification

| Path | Evidence | Recommended treatment |
|---|---|---|
| Missing packet keys | `h3.goose:1715–1718` | A fresh Initial requires Initial keys. Ensure failed fresh admission is reclaimed. Preserve established-connection behavior. |
| Header unprotect failure | `:1719–1720` | Release failed fresh admission. |
| Key-update preparation failure | `:1728–1735` | Application packet space only. Outside fresh Initial admission. |
| AEAD open failure | `:1737–1742` | Release failed fresh admission. Preserve existing forged-counter behavior for established connections. |
| Authenticated reserved-bit violation | `:1743–1747` | Preserve protocol-close processing. |
| Duplicate packet number | `:1757–1758` | Preserve duplicate handling. A newly initialized receive range has no previous packet number. |
| Successful packet processing | `:1770–1788` | Preserve normal touch and service processing. |

Two details matter particularly.

**Reserved bits already have a lifecycle.** `h3_close_conn` sets closing state, records the close deadline and calls `h3_touch` at `h3.goose:927–936`. Immediately freeing that connection would discard intended close processing.

**Duplicate detection is not normally a fresh-admission outcome.** `quic.goose:211` initializes receive ranges empty with floor `-1`, and `:215–220` begins the insertion logic. The first valid packet number has no existing duplicate.

I would avoid relying on an exhaustive list of authentication failure returns as the ownership guarantee. The admission boundary should guarantee either release or entry into the managed connection lifecycle.

## 5. Smallest correct HTTP/3 shape

**Prefer datagram-loop ownership over a threaded flag.**

The loop already knows when lookup failed and acceptance succeeded (`h3.goose:1823–1830`). That is the natural location to retain responsibility for the new allocation.

The existing lifecycle provides a useful distinction.

- `h3_touch` sets `touched` and registers the connection at `:939–945`.
- Successful packet processing touches at `:1788`.
- Protocol-close processing touches at `:936`.
- `h3_pass` services touched connections and arms their timers at `:3454–3474`.
- `h3_arm` installs the timer at `:1267–1273`.

I would express the design as an admission invariant:

> A newly allocated connection must either enter the managed lifecycle or be released before admission processing finishes.

Keep this responsibility local to fresh admission. An established connection can legitimately be untouched between passes because `h3_pass` clears `touched` at `:3470`.

That also means **an unconditional untouched-connection cleanup would be incorrect**.

The datagram loop processes coalesced packets (`:1813–1843`), so freshness must have a precise lifetime. Once the connection is admitted, subsequent packet failures must retain ordinary established-connection semantics.

For regression coverage, I would require:

- Live count returns immediately to baseline after failed admission.
- Connection capacity is reusable.
- Lookup state is released alongside the slot.
- Normal admission still reaches service and timer processing.
- Invalid packets against an established connection preserve its state.
- Authenticated protocol-close processing remains intact.
- Coalesced packet processing preserves an already admitted connection.

RSS is useful supporting evidence, but allocator retention makes it a weaker pass/fail criterion than live ownership and capacity reuse.

## 6. Scope and sequencing

**Agree.**

The revised priorities are explicitly recorded in `tasks/094-security-audit-2026-12/README.md:70–75` and `vetting-results.md:35–41`.

| Finding | Disposition |
|---|---|
| 01 | Fix first, independent local commit |
| 06 | Fix second, independent local commit |
| 03 | Hold for maintainer decision |
| 02/04/05 | Retain in the backlog at P2 |
| 07 | Leave closed under the documented-behavior decision |

The proposed HTTP/2 and HTTP/3 test areas plus h2spec are appropriate. Dedicated regressions remain necessary because general protocol conformance testing does not establish process survival, credit accounting or internal slot reclamation.

Keep both commits local as requested.

---

**Final recommendation:** Endorse **candidate B** for 01, preserving signed windows and clamping the computed emission length. The 06 plan is **sound**, with a preference for local admission ownership and guaranteed cleanup over enumerating failure branches inside `h3_packet`. The proposed **scope is right**.
