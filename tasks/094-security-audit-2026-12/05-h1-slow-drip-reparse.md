# 05: h1 slow-drip quadratic reparsing (P1)

Status: proposed (2026-12-21: confirmed by observed PoC with control; fix design open, pending vetting)

An incomplete request head or chunked trailer is re-parsed from its first byte
on every read, so dripping one byte per read costs quadratic CPU in the bytes
sent. `request_ms` (10 s default) bounds wall time per head, not CPU.

## Finding

`http.goose:1079-1080` re-runs `parse` from the connection's offset on every
read while the result is INCOMPLETE; chunked bodies restart `frame_body` at
the body's first byte (`http.goose:1099-1107`); header values are scanned to
the current end on every parse (`message.goose:193-196`), chunk measurement
starts at `pos = 0` (`message.goose:451-460`), `line_end` scans to `buf.len`
(`message.goose:500-503`), and streaming trailers repeat the whole-section scan
(`message.goose:620-625`).

Observed PoC (H1 server, workers=1): 100 connections each sending
`GET / HTTP/1.1\r\nHost: x\r\nX: ` then 8,000 `A` bytes one per read
(incomplete head, under `max_head` 8,192):
- Drip: server CPU **4.49 s** for 800 KB of wire (~45 ms per connection).
- Bulk control, same bytes in one write per connection: CPU **0.01 s**.
- ~450× at equal wire bytes; ~100–200 concurrent dripping connections pin one
  worker core, each within `request_ms`. (A 50-connection run measured 5.32 s;
  variance comes from `request_ms` cutting drips at 10 s.)

## Proposed fix (open design questions, pending vetting)

- Small mitigation: a per-connection parse-work budget (byte-visits counter)
  that closes the connection past a bound — bounds CPU without redesigning the
  parser; needs a bound that no legitimate request reaches, and a hot-path
  cost check on the parser (plaintext benchmark: 6.59M req/s).
- Redesign: incremental parser state resuming at the previous offset — larger
  change, proposed separately if the mitigation is not accepted.
The vetting reviewer should weigh CPU-bound effectiveness vs parser hot-path
cost for both.

## Acceptance criteria

- [ ] CPU per connection bounded per the vetted design
- [ ] Regression test: a slow-drip connection is closed at the work bound;
      normal and pipelined requests unaffected
- [ ] Parser tests pass; plaintext benchmark re-run, no regression
- [ ] External vetting recorded
