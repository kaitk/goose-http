# 080: Upstream the JSON speedups to Goose's std

Status: todo (asked for 2026-12-17)

goose-http and Plod carry workarounds for slow paths in Goose's `json` module and the
runtime's byte scans. Offer each one to Goose as a pull request against
aardappel/goose, so that every Goose program gets the speed, and delete our workaround
once a Goose release ships it. Add any other JSON work that fits here as it turns up.

Ask the maintainer first whether std pull requests are welcome, and in what form: one
change a pull request, tests in std's `stdlib_json`, and the JIT path covered.

## Candidates, smallest first

1. **`json::format_string` and `format_key`** scan with `find_any` over a `ByteSet` of
   the escaped bytes, and append the runs between escapes whole, as
   `http::json_string` does
   ([finding](../docs/goose-findings.md#jsonformat_string-scans-a-byte-at-a-time)).
   Checking with `find_any` first served REST tiers B and C 11-23% faster (2026-10-14).
   Open: the set would be json's first computed global, which every thread copies
   (293 bytes); propose it with that cost stated, or as a constant table.
2. **`json::parse`'s `scan_string` and `decode_string`** through `find_any`. In Plod's
   HttpArena entry, `json::parse` was 34% of `POST /json`'s samples, and the
   byte-at-a-time scan a quarter of that (Plod's goose-findings, 2026-12-17).
3. **The runtime's `find_any` on short strings.** A string or tail under 16 bytes is
   tested a byte at a time through the set's table: on REST tier C serialized
   (2026-12-17, v0.8.2), about 75% of `gs_scan_any`'s samples were in that loop, and
   `gs_scan_any` with `gs_scan_any_tables` were 12.5% of the server's user cycles.
   Propose an overlapping 16-byte load, or an 8-byte test, for the tail. This can't be
   done in Goose today: an 8-byte test in `http::json_string` for strings under 16
   bytes cost tier C 68K instructions a request more, and 4% of its rate, since the 8
   byte reads stay 8 loads
   ([finding](../docs/goose-findings.md#eight-bytes-read-into-a-u64-stay-eight-loads)).
   That finding is a pull request of its own: a constant shift emitted inline, or an
   unaligned load in std.
4. **Integer formatting** (`gs_fmt_u64`, 2.6% of tier C's user cycles): checked
   2026-12-17, it already writes two digits a step from the runtime's
   `gs_digit_pairs`. Nothing to propose.
5. **Hot-loop alignment.** The old finding saw the same instructions take up to 7%
   more cycles when the binary's layout put the scan loop across a cache line. Propose
   aligning it only if 1 to 3 don't remove the loop.

Out of scope: the REST application's own code, such as its ISO time writer, which isn't
Goose's.

## Hardening found in Plod

What Plod met while passing HttpArena's resilience suite (2026-12-11), as candidates for
the same offer. Plod's goose-findings has the first; the rest are in the entry's
`bench/httparena/plod/app.goose`.

- **A nesting limit for `json::parse`** (Plod's goose-findings, `35f3c0c`, v2026.6).
  `parse` keeps its own stack, so any depth parses, but a program that walks the tree
  with a `recursive fn` overflows the worker's native stack on a 1 MB body of `[`, which
  ends the process (spec §9.3). Std would need a `max_depth` that fails as `parse`'s other
  errors do, and a `json::format` for `Node` that keeps its own stack rather than
  recursing. Plod's workaround is a prescan, `nested_deeper` (`eb0e5970`, 512 levels for
  `POST /json`).
- **The same limit for `json::Reader`** (`app.goose`, `json_values`, `PARSE_DEPTH` = 64):
  each recursive reader counts its own depth and calls `json::fail`. Std would need a
  depth counter in the `Reader` that the container readers enforce.
- **A cap on a number's length** (`PARSE_NUMBER` = 1000, resilience attack
  `json-bignum`, a 100,000-digit number): a correctly rounded read of a very long digit
  run can take time quadratic in its length. Std would need a limit on digits, or a read
  that stays linear.

Plod's resilience run didn't exercise string or key length, element counts, duplicate
keys, or invalid UTF-8 against `json`. Whoever takes this task should research
hardening further on their own: other parsers' depth limits and approaches (an explicit
stack, a configurable limit with a default), since this list is only what Plod hit.

## Acceptance criteria

- [ ] The maintainer's answer on std pull requests is recorded here.
- [ ] Each candidate has a Goose-only benchmark with no goose-http, before and after,
  on x86-64 and arm64, and std's tests pass compiled and under the JIT.
- [ ] Each change's output is byte for byte the same as before.
- [ ] Each pull request is linked here and from the goose-findings entry it closes.
- [ ] Once a Goose release ships a change, our workaround is removed, or kept with the
  reason recorded here.
