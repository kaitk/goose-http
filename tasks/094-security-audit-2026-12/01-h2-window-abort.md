# 01: h2 negative stream window + final DATA aborts the process (P0)

Status: fixed (2026-12-21: candidate B implemented in `data_frames`, regression
test `test/h2/h2_negative_window.goose` reproduces the abort pre-fix and passes
post-fix; h2 area 13/13 and h2spec 145/145 pass; local before/after shows no
hot-path cost)

One pre-authentication HTTP/2 connection kills the whole server process. Goose
aborts on a bounds failure and the abort ends every worker, so a single
connection is a process-wide denial of service.

## Finding

`h2.goose:1342-1351` applies a peer's `SETTINGS INITIAL_WINDOW_SIZE` delta
directly to each open stream's `send_window`, with only an upper-bound check,
so the window can go negative (legal per RFC 9113 §6.9.2 — the peer may reduce
the window below what was already sent). `h2.goose:703-706` then computes
`n = min(..., min(st.send_window, h.send_window))` and, when the remaining data
is empty and the response ends, the guard `n > 0 || (fin && data.len == at)`
passes with `n == -1` and the slice `data[at..at + n]` aborts.

Observed PoC (8,280 bytes, h2c, default Config, streaming handler that does
`out.begin(200, -1); out.send("x")` at `REQUEST` and `out.end()` at `END`):
preface, `SETTINGS INITIAL_WINDOW_SIZE=1`, `HEADERS` stream 1 (POST, no
END_STREAM), `DATA` stream 1 with 8,193 bytes (no END_STREAM — this exceeds the
8,192-byte gather bound `min(max_head, ours.initial_window_size/2)` so the
handler is called at `REQUEST` before the body ends and owes an `END` call),
`SETTINGS INITIAL_WINDOW_SIZE=0`, empty `DATA` with END_STREAM. Server exits
code 1 with `goose runtime error: slice bounds out of range (h2.goose:706)`;
the client receives zero bytes. Control with final window 2: normal 200
response, server alive.

Independent verifier (fresh build and client, 2026-12-21): REPRODUCED, 2/2
runs, same exit code and stderr line. Refinements: the final DATA need not be
empty (a 1-byte final DATA with END_STREAM crashes identically — the crash is
in the response-end path); window exactly 0 is handled (only `n < 0` crashes);
the 8,193-byte DATA is required for this handler shape because of the gather
bound. The verifier notes a negative window is itself legal; the defect is the
unchecked slice, not the negative window.

Conditions: an h2c or TLS-h2 listener and a streaming handler that opens a
response at `REQUEST` and ends it at `END` — a standard pattern. No non-default
Config.

## Proposed fix (open design questions, pending vetting)

- Candidate A (defer): when `n < 0`, send nothing and wait for `WINDOW_UPDATE`
  (RFC 9113 §6.9.1 forbids sending DATA while the window is below the payload
  length). Open: `queue` (`h2.goose:741-757`) treats `sent == data.len` as
  complete and calls `local_end`, so an empty final END_STREAM would be lost;
  the drain path (`h2.goose:1608-1624`) only emits when `room > 0` and cannot
  emit an empty final from `st.out`. The deferral must preserve the end marker,
  and the write_ms reset (`h2.goose:1742-1744`) is the backstop for a window
  that never recovers.
- Candidate B (clamp): slice `data[at..at + max(n, 0)]` and emit the empty
  END_STREAM anyway. Preserves liveness (the response completes), consumes no
  flow-control credit (0 bytes), but strictly reads against RFC 9113 §6.9.1
  (window −1 < payload 0).
- Ask the vetting reviewer which candidate matches nghttp2 / the Rust `h2`
  crate, and which is smallest and safest here.

## Vetting (2026-12-21)

External vetting ([vetting-results.md](vetting-results.md)) confirms P0 and
prefers **candidate A** (defer the final DATA when the window is negative),
citing RFC 9113 §6.9.2 and nghttp2's deferral; it flags the design risks:
`queue` equates bytes consumed with completion, the drain only emits buffered
output with `room > 0`, and the stall detector (`h2_blocked`) recognizes only
buffered bytes or an eligible MORE callback — so an empty pending end alone has
no `write_ms` backstop. All these code claims were re-checked and confirmed.

Adversarial re-check found the compliance question is genuinely two-sided.
Verbatim RFC 9113 §6.9.1: "Frames with zero length with the END_STREAM flag
set (that is, an empty DATA frame) MAY be sent if there is no available space
in either flow-control window" — which textually permits candidate B for the
empty final. §6.9.2 then says a sender with a negative window "MUST NOT send
new flow-controlled frames until it receives WINDOW_UPDATE frames that cause
the flow-control window to become positive". Implementations split: nghttp2
defers (A), Rust `h2` sends zero-length DATA (B). Note also that the current
code already sends the empty final DATA at window exactly 0; candidate B
extends that existing behavior to negative windows, and clamping `n` itself
(not only the slice) keeps the window accounting at `at += n` correct — the
vetting's warning about negative progress applies only to a slice-only clamp.
Candidate B is a one-line change in `data_frames`; candidate A needs
coordinated changes in `data_frames`, `queue`, the drain, `h2_blocked`, and
`h2_waits`. Put to the maintainer before implementing.

## Agreed design (2026-12-21, with Codex Astra)

Candidate **B**: clamp the computed `n` itself to `>= 0` at the `min()` in
`data_frames` (one line; not only the slice, so `at += n` and the window debits
stay consistent). The empty final DATA with END_STREAM is then sent immediately
at a negative window; non-empty finals still defer through the existing guard,
`queue` buffering, and stall/`write_ms` path. Codex endorsed B over A: A needs
coordinated changes to `queue`, the drain, `h2_blocked` (at :297-298, not
:288-291) and `h2_waits`, while B fits the existing representation. Qualification
recorded honestly: the RFC reading is genuinely in tension — §6.9.1's
frame-specific exception favors B, §6.9.2's negative-window rule can be read as
overriding it; B is not unambiguously mandated. Codex also dropped the
"zero hot-path cost" claim pending measurement (benchmark check stays in the
acceptance criteria).

Regression matrix (Codex's additions included): the exact attack sequence and
the 1-byte final request DATA variant (both reach an empty *response* end); a
genuinely non-empty final *response* stays pending until WINDOW_UPDATE credit
arrives, then completes exactly once; the empty final leaves both flow-control
counters unchanged and completes exactly once; trailers carry END_STREAM
without a preceding empty DATA; window-exactly-0 and positive-window controls
still answer 200 with END_STREAM.

## Acceptance criteria

- [x] Fix implemented per the agreed design (candidate B), in `h2.goose` only
- [x] Regression test under `test/h2/` with a golden file in `test/expected/`
      (`h2_negative_window.goose`): the exact attack sequence and the 1-byte
      final request DATA variant end on a zero-length DATA with END_STREAM,
      exactly once, and the process keeps serving; the non-empty final response
      is held (`end=none`) until WINDOW_UPDATE credit comes, then completes
      exactly once (`body=xyz end=data:2 ends=1`); the empty final debits no
      credit (payload length 0); trailers carry END_STREAM on their HEADERS
      with no preceding empty DATA (the test counts bare empty DATA frames —
      `bare=0` — per Codex's review-2 suggestion, so the absence is proven);
      the window-0 and positive-window controls
      answer as before. Verified to fail pre-fix with the original abort
      (`slice bounds out of range (h2.goose:706)`, exit 1, both -O0 and -O2)
- [x] Existing h2 tests and `scripts/test-h2spec.sh` pass (14/14 h2 area at
      -O0 and -O2, including the task-03 cap test; h2spec 145/145)
- [x] No hot-path cost on the normal send path: local before/after on this Mac
      (Apple Silicon, macOS loopback, `LOOP=epoll WORKERS=4 H2C_PORT=29382
      build/server http 29380`, `h2load -p h2c -t 4 -c 256 -m 100
      --warm-up-time=2 -D 5 http://127.0.0.1:29382/baseline2?a=1&b=1`, 3 runs
      each): with the fix 3,646,920 / 3,668,440 / 3,638,220 req/s, without
      3,661,940 / 3,658,700 / 3,649,600 req/s — medians within 0.4%, inside
      the runs' own spread. Not the benchmark desktop's numbers; those stay in
      `docs/benchmarks.md`
- [x] External vetting (second opinion, performance, resilience) recorded
      (2026-12-21, [vetting-results.md](vetting-results.md)); fix design choice
      (A vs B) settled with Codex Astra ([plan-review-results.md](plan-review-results.md))
