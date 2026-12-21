# Review 2 — implemented fixes 01/06 and the design for 03 (received 2026-12-21)

Codex Astra (gpt-6.3-astra, read-only, ephemeral) review of
[review-2-prompt.md](review-2-prompt.md), run with the maintainer's go-ahead.
Verdict: fixes 01 and 06 approved as committed; the design for 03
(per-header-block CONTINUATION cap of 64) approved with a required
boundary test matrix, since implemented in full. Two nonblocking test
suggestions for 01 (count bare empty DATA frames — done) and a doc
correction for 06 (the fresh check is per packet, not per datagram —
fixed in file 06). Verbatim answer below.

Note (added before shipping): the branch history was rewritten to remove
machine-specific paths, so the commit hashes in this verbatim answer
(`437da4b3`, `05a8fb53`) refer to the pre-rewrite branch.

---

## Verdict

| Fix | Decision | Blocking findings |
|---|---|---|
| 01 — H2 negative window | **Approve as committed** (`437da4b3`) | None |
| 06 — H3 admission leak | **Approve as committed** (`05a8fb53`) | None |
| 03 — CONTINUATION CPU | **Approve the proposed design and cap of 64** | Require boundary and compatibility tests before shipping |

The implementation review confirms the earlier plan review. I found two small gaps between what the regression tests demonstrate and what their documentation claims. Neither warrants holding the implemented fixes.

This was a read-only source review. I inspected both commits and their surrounding code. I did not run servers, repeat the reported tests or benchmarks, edit files, or push anything.

## Task A — Implemented fixes

### 1. Are the implementations correct and complete?

**01 — Agree.**

`h2.goose:699–717` implements the intended invariant in the right place.

- `n` is nonnegative and cannot exceed the remaining payload.
- Both flow-control windows retain their signed values.
- The guard permits zero-length emission only for an empty final response without trailers.
- A blocked non-empty response returns without consuming bytes.
- Both windows are debited by the actual emitted length.
- An empty final returns immediately after emission, so there is no zero-progress loop.

The change is local and sufficient for the reported bounds failure. I found no regression in partial writes, deferred response completion or trailer handling.

**06 — Agree.**

`h3.goose:1810–1861` implements admission ownership as planned.

| Situation | Implemented behavior |
|---|---|
| Existing connection found | `fresh` remains false |
| Acceptance fails | No new ownership |
| First packet fails before touching the connection | Release the live slot |
| First packet enters the managed lifecycle | Retain the connection |
| First packet already released the connection | Avoid another release |
| Subsequent coalesced packet | Ordinary established-connection handling |

The placement matters. `fresh` is consumed immediately after the first `h3_packet`, before advancing to subsequent packets.

`h3.goose:889–906` confirms that `h3_free` performs the necessary cleanup, including TLS state, connection lookup entries, storage and open-count accounting.

I also checked the peer-validation guard at `h3.goose:1838–1842`, between acceptance and packet processing. A newly accepted connection has just copied the peer and listener at `:868–870`. For ordinary IPv4 and IPv6 socket addresses, that guard cannot reject the newly accepted peer. I see no remaining admission leak through that path under the socket interface's normal contract.

One documentation correction worth making eventually. `06-h3-preauth-slot-leak.md` describes one predictable branch per received datagram. The `if fresh` check is inside the packet loop, so it executes **per packet**, including coalesced packets. This has no bearing on correctness.

### 2. Do the regression tests actually prove the fixes?

**Agree for both primary regressions.** Both tests have meaningful observable outcomes and demonstrated pre-fix failures.

#### 01 — Strong regression coverage, two assertion gaps

`test/h2/h2_negative_window.goose:100–141,162–188` constructs the relevant window transition, exercises both server implementations and distinguishes immediate completion from deferred completion.

`test/expected/h2_negative_window.out:1–16` checks:

- Both reported request-ending variants.
- Successful service after the failure sequence.
- Zero and positive window controls.
- Deferred non-empty response completion.
- Trailer completion.
- Exactly one observed END_STREAM.

Two claims deserve qualification.

**The test does not directly prove unchanged window accounting.** A zero-length frame proves that zero payload bytes went on the wire. It cannot independently establish the internal counter values. The implementation establishes that through `h2.goose:713–714`.

The deferred case also grants five bytes of credit for a two-byte remainder. That provides enough slack to conceal some accounting mistakes.

**The trailer test does not prove the absence of an intervening empty DATA frame.** In `test/h2/h2_negative_window.goose:74–94`, a zero-length DATA without END_STREAM contributes nothing to `body`, `end` or `ends`. The golden would remain unchanged.

I would strengthen the latter assertion by counting empty DATA frames explicitly. The current implementation is correct on inspection, so this is a nonblocking test improvement.

#### 06 — Strong ownership and capacity regression

`test/h3/h3_failed_admission.goose:49–73` and `test/expected/h3_failed_admission.out:1–9` establish three independent properties:

1. Open count returns to baseline after each failed admission.
2. The original destination CID lookup disappears.
3. Capacity remains reusable beyond the configured connection cap.

The direct-accept control also usefully exercises a live, untouched connection that the current datagram did not allocate. That is precisely the distinction the `fresh` flag must preserve.

There are two limitations.

- The fixture exercises header-unprotect failure specifically. It does not independently exercise every pre-touch return.
- The established-connection control uses a directly accepted connection without a completed handshake. Its description slightly overstates the lifecycle state it establishes.

The latter remains a valuable test because it catches an overly broad cleanup condition based on `!touched` alone. The reported aioquic run complements it with successful real handshakes.

The test also does not measure allocator retention. I agree with the recorded decision to use live ownership and reusable capacity as the acceptance criteria.

### 3. Does the implemented clamp match candidate B?

**Yes, exactly.**

The old calculation was effectively:

```goose
let last = end && at + max(n, 0) == data.len;
```

The implementation moves the nonnegative clamp into the definition of `n`, making the simplified `last` expression equivalent.

At a negative stream window with no remaining response payload:

| Expression | Result |
|---|---|
| `n` | `0` |
| `last` | `true` |
| `fin`, without trailers | `true` |
| Slice | `data[at..at]` |
| Frame | Empty DATA with END_STREAM |
| Window debit | `0` |

That matches my previous recommendation.

[RFC 9113 §6.9.1](https://www.rfc-editor.org/rfc/rfc9113.html#section-6.9.1) expressly permits an empty final DATA when flow-control space is unavailable. [§6.9.2](https://www.rfc-editor.org/rfc/rfc9113.html#section-6.9.2) requires the sender to retain the negative window after a SETTINGS reduction.

The implementation preserves both requirements under the same interpretation endorsed in the earlier review. I would keep candidate B.

## Task B — Proposed fix 03

### 4. Cap versus charge, and counter placement

**Agree with the per-block cap and the proposed placement.**

The existing mechanisms address different resource dimensions.

| Mechanism | Resource bounded |
|---|---|
| Gathered-block byte cap | Retained encoded header bytes |
| Existing control budget | Connection-wide control traffic |
| Proposed continuation cap | Frame-processing work within one field block |

Charging every CONTINUATION to `control` would couple legitimate fragmented requests to unrelated control traffic on the same connection. `h2.goose:31–34,616–638` establishes a shared burst allowance and replenishment rate. There is no need to change its meaning to solve this finding.

The proposed counter belongs beside `fb_stream`, `fb_end`, `fb_fresh`, `fb_broken` and `fb` at `h2.goose:86–90`.

I would retain the proposed semantics exactly:

- Reset when fragmented HEADERS gathering begins at `:1402`.
- Count every CONTINUATION, including empty and final frames.
- Permit 64 CONTINUATION frames following the initial HEADERS.
- Reject number 65 before gathering or decoding its payload.
- Use connection-level `H2_ENHANCE_YOUR_CALM`.

This means **65 total frames are permitted per block**, including HEADERS. Document that distinction explicitly.

#### Does the field violate the repository rule?

**No.** I consider this intrinsic HTTP/2 parser and resource-accounting state, covered by the existing flood-budget precedent at `h2.goose:91–97`.

`epoll.goose:205` and `uring.goose:212` keep HTTP/2 connection storage separately. The proposed field does not enlarge the general-purpose connection struct, `Reply` or `Config`.

A field-less implementation with equivalent semantics would need to recover frame history from information that currently does not retain it. The accumulated byte length cannot establish fragment count. Reusing the shared control budget changes the policy, and encoding the count in another field adds unnecessary coupling.

I would use the straightforward counter.

A smaller integer could conceivably fit existing padding beside the booleans. That is an optional layout improvement if the compiler's actual layout confirms it. I would not complicate the implementation to obtain it.

### 5. Is 64 defensible?

**Yes, as an implementation policy. Existing test coverage does not establish the boundary.**

[RFC 9113 §6.10](https://www.rfc-editor.org/rfc/rfc9113.html#section-6.10) establishes CONTINUATION sequencing without specifying a maximum count. An implementation limit therefore carries a compatibility trade-off.

The default gathered-block allowance is 32,768 bytes, from `h2.goose:1414–1417`.

At the standard 16,384-byte frame size, ordinary frame packing needs approximately two frames for that encoded block, with some additional allowance for HEADERS overhead.

| Typical fragment payload | Frames for 32,768 encoded bytes |
|---|---:|
| 16,384 bytes | 2 |
| 8,192 bytes | 4 |
| 4,096 bytes | 8 |
| 1,024 bytes | 32 |
| 512 bytes | 64 |

These are illustrative payload divisions. Actual HEADERS overhead can change the count.

The proposed cap leaves substantial room for normal implementations that split near their framing capacity.

#### Client evidence

- **nghttp2** uses negotiated frame-size machinery, with the standard initial 16 KiB frame size. Its normal framing model supports the proposed margin. [nghttp2 session implementation](https://github.com/nghttp2/nghttp2/blob/master/lib/nghttp2_session.c)
- **h2load** submits HTTP/2 requests through `nghttp2_submit_request2`, so its ordinary request framing follows nghttp2. It is not independent client-implementation evidence. [h2load HTTP/2 session implementation](https://github.com/nghttp2/nghttp2/blob/master/src/h2load_http2_session.cc#L233-L250)
- **Chromium's QUICHE framing implementation** constructs CONTINUATION frames for overflow and takes the remaining payload up to its frame capacity. That supports the same conclusion for Chromium's framing strategy. [QUICHE SpdyFramer](https://github.com/google/quiche/blob/main/quiche/http2/core/spdy_framer.cc#L173-L185)

I would avoid claiming compatibility with every browser from those sources. I have not independently verified current Firefox and Safari framing or captured client traffic in this review.

#### Existing repository coverage

| Location | Coverage | Near 64? |
|---|---|---|
| `scripts/test-h2spec.sh:73–88` | General HTTP/2 interoperability over multiple transports | No explicit boundary test |
| `test/h2/frames.goose:162–183` | Outbound 40,000-byte block split into HEADERS and two CONTINUATIONs | No |
| `test/h2/driver.goose:820–840` | One incoming CONTINUATION, including stream-error and HPACK behavior | No |

The outbound framing test in particular should not be treated as evidence about the new inbound limit.

#### Before shipping

I would require the following regression matrix.

| Case | Expected outcome |
|---|---|
| Valid block with 63 CONTINUATIONs | Accepted |
| Valid block with 64, final on 64 | Accepted |
| 65th CONTINUATION, including a final 65th | GOAWAY with `ENHANCE_YOUR_CALM` |
| Two consecutive valid 64-CONTINUATION blocks | Both accepted |
| Fragmented trailers | Same boundary as request headers |
| Single-frame HEADERS following a fragmented block | Accepted normally |
| Existing empty-fragment control accounting | Still enforced |
| Valid large-fragment control below both limits | Accepted |

Run the existing h2 and h2spec suites, then check ordinary nghttp2/h2load and browser requests with large, poorly compressible headers.

One additional compatibility consideration is important. The byte allowance scales with `cfg.max_head`, whereas 64 is fixed. Check the project's supported large-header configurations before documenting the limit. A deployment permitting unusually large headers may encounter the fragment limit first, even with conventional framing.

I would retain **64** unless that check produces contrary evidence.

### 6. Is the normal-request cost zero?

**Agree at the source-path level. Disagree with an unconditional claim of zero cost.**

The proposed placement adds no counter reset, increment or guard to single-frame HEADERS handling. That is the appropriate design.

There are still possible indirect costs:

- The additional connection-state storage.
- Struct initialization and reuse.
- Changed field offsets and cache layout.
- Compiler effects on the surrounding dispatch function.

An `i64` contributes eight bytes of field storage before accounting for layout and alignment. The actual change in struct size should be checked.

For fragmented traffic, an integer increment and comparison against a constant are expected to be far cheaper than the reported approximately 4.4 µs of existing frame processing. No new allocation, scan or clock read is required.

That is a reasonable engineering judgment, not a measured result for this implementation.

I would verify:

1. Before/after ordinary single-frame HTTP/2 throughput using the same methodology as fix 01.
2. Before/after CPU cost for valid fragmented requests below the cap.
3. Connection termination at the intended boundary.
4. Ordinary-request latency under concurrent fragmented traffic, which would also help settle the provisional P1 rating.

The last measurement matters because the cap bounds work per field block. It does not establish a connection-wide or server-wide CPU ceiling.

### 7. Counter lifetime, errors, budgets and HPACK

**Agree with the design. No additional state machine is needed.**

#### Counter lifetime

`h2.goose:1367–1370` already enforces continuation sequencing. Only one field block can be gathered on a connection at a time.

Consequently:

- A per-connection gathering counter is sufficient.
- A per-stream counter would be unnecessary.
- Resetting at fragmented block start is sufficient.
- Clearing the counter again at END_HEADERS is unnecessary.
- Single-frame HEADERS can ignore its stale value.

#### Connection errors during gathering

`h2.goose:624–632` makes `conn_error` terminal, writes GOAWAY, releases HTTP/2 state and transitions to closing. `h2.goose:263` releases gathered field-block storage.

The proposed immediate `return` following `conn_error` is essential and correct. There is no reason to introduce separate cleanup for the counter.

#### Existing control budget

Keep `h2.goose:1412–1413` intact.

An empty non-final CONTINUATION should count toward both limits. They protect different resources. If `spend_control()` closes the connection first, the existing `guard !dead` prevents continued gathering.

The counter should precede the charge, as proposed. Both exhaustion paths already use the same connection error code.

#### HPACK synchronization

`h2.goose:1418–1425` gathers the encoded block and calls `field_block` after END_HEADERS.

When the fragment cap is exceeded, discard the incomplete block through connection teardown. No HPACK synchronization is needed after a terminal connection error.

This is why I specifically approve the **connection-level** error. A stream-only rejection would introduce substantially more complexity because the connection's compression context would need to remain synchronized. The existing self-dependency test at `test/h2/driver.goose:835–840` illustrates that distinction.

#### Trailers and already-invalid streams

Apply the limit uniformly to every block entering the existing gathering branch, including trailers and blocks already marked `fb_broken`. There should be no exemptions based on whether application dispatch will eventually occur.

## Final approval

- **01 — Approved as committed, `437da4b3`.** The clamp implements candidate B correctly. The trailer assertion could be strengthened independently.
- **06 — Approved as committed, `05a8fb53`.** Admission ownership and cleanup are correctly scoped. The regression test establishes slot reclamation and capacity reuse.
- **03 — Design approved with the proposed counter, reset placement, limit of 64 and connection-level `ENHANCE_YOUR_CALM`.** No change to the proposed shape or number is required. Before shipping, establish the exact boundary, counter reset, trailer behavior, large-header compatibility and normal-path performance with tests and measurements.

I would proceed with 03 as designed.
