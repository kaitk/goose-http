# 083: Refuse h2 and HTTP/3 heads that HTTP/1.1 would refuse

Status: done

Found 2026-12-19, in v0.8.8 and before. `h2_name_ok`, which HTTP/3 uses too, let
delimiters such as `(` through in a field name. The head is kept as HTTP/1.1 lines, and
`field_at` ends a name at the first byte that isn't a token character, so
`transfer-encoding(x: chunked` read as `transfer-encoding` with the value `x: chunked`.
And a request whose head ended its stream was never checked against its
`content-length`, so a length of 5 arrived with no body.

A name is now a token without uppercase (RFC 9110 section 5.1, RFC 9113 section 8.2.1),
and a length above 0 on a head that ends its stream is malformed (RFC 9113 section
8.1.1, RFC 9114 section 4.1.2). That check runs on replayed heads too, on both
protocols: the same block is valid when a body follows it.

A value with a control byte other than tab is refused too, as HTTP/1.1 refuses it
([decision](../../docs/decision-history.md#h2-and-http3-refuse-the-control-bytes-http11-does)).

## Acceptance criteria

- [x] Both are refused over h2, on `serve` and `serve_epoll`, with replayed heads and
      trailers (`test/h2/malformed_heads.goose`)
- [x] Both are refused over HTTP/3, with remembered heads and trailers
      (`test/h3/field_sections.goose`)
- [x] Control bytes other than tab in a value are refused on both, and tabs and bytes
      past ASCII are taken
- [x] The cost of the checks is measured for heads that are decoded

## Cost

`h2_answer` fed requests from memory, without a socket, on one thread: each a GET that the
handler answers with 2 bytes, with 16 paths in turn, more than the 8 heads a connection
keeps, so every head is decoded. Apple M1 Pro, macOS 27.3 (Darwin 27.3.0), Apple clang
21.0.0, Goose `v2026.6` at `-O2`; 2,000,000 requests a run on one connection, five runs
of each build in turn, under `/usr/bin/time -l`. Medians per request, with the cycles'
range. The counts include the client's encoding of each head, the same in every build.

| Checks | 2 fields, instructions | 2 fields, cycles | 10 fields, instructions | 10 fields, cycles |
|---|---|---|---|---|
| Before (`b15a7dd7`), byte loops of comparisons | 8,009 | 1,375 (1,369-1,395) | 15,447 | 2,599 (2,589-2,636) |
| A byte loop on a bit mask for names | 8,082 | 1,398 (1,385-1,415) | 15,994 | 2,638 (2,627-2,663) |
| `find_any` on names, kept | 7,982 | 1,424 (1,424-1,432) | 14,883 | 2,542 (2,528-2,548) |
| `find_any` on values too, kept | 7,450 | 1,302 (1,289-1,313) | 14,096 | 2,418 (2,415-2,425) |

The 10 fields are a browser's. With both checks, a head of 2 fields takes 5.3% fewer
cycles than before and one of 10 takes 7.0% fewer. The last row comes from a later run,
in turn with the row above it, which then took 1,425 and 2,535 cycles. Replayed heads
skip both checks. Not measured on x86-64.
