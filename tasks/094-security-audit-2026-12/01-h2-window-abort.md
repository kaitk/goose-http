# 01: h2 negative stream window + final DATA aborts the process (P0)

Status: proposed (2026-12-21: confirmed by observed PoC and independent verifier; fix design open, pending vetting)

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

## Acceptance criteria

- [ ] Fix implemented per the vetted design, in `h2.goose` only
- [ ] Regression test under `test/h2/` with a golden file in `test/expected/`
      feeding the exact attack sequence (and the 1-byte-final-DATA variant):
      server survives, control sequence still answers 200 with END_STREAM
- [ ] Existing h2 tests and `scripts/test-h2spec.sh` pass
- [ ] No hot-path cost on the normal send path (benchmark check)
- [ ] External vetting (second opinion, performance, resilience) recorded
