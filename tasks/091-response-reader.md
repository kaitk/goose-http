# 091: An HTTP/1.1 response reader for a proxy on the loop

Status: in-progress (asked for 2026-12-19, Waddle's change A, narrowed 2026-12-20).
Built, tested, and fuzzed; the Windows run with OpenSSL remains.

Waddle, a reverse proxy on goose-http, asked for an HTTP/1.1 client on the worker's
loop: a response head parser, a body read in pieces, and a pool per worker whose idle
sockets are watched. `http.client` blocks and reads whole responses, so a handler on
the loop had nothing to read an upstream's response with.

## The change

- The optional module `http.response` (`response.goose`): `http::ResponseReader`,
  `http::read_part(rr, input) -> ResponsePart`, and `http::read_closed(rr)`, pure and
  in memory. Each call says how many of the input's bytes it used and what it found:
  `RESPONSE_MORE`, `RESPONSE_INTERIM` (a 1xx but 101, at most `MAX_INTERIM`, 16),
  `RESPONSE_HEAD`, `RESPONSE_BODY` (a view of the input), `RESPONSE_END` (with
  `rr.keep_alive`, and a chunked body's trailers), or `RESPONSE_ERROR` (`rr.error`).
  The head is copied once into the reader's 8 KB, with at most `max_fields` fields;
  `http::header`, `http::each_field`, and `http::head_fields` read it.
- Framing per RFC 9112 §6.3, with what a proxy couldn't pass on unchanged refused:
  any coding but one `chunked`, chunked in HTTP/1.0, both framings, and differing
  lengths or ones that don't fit, in interim heads too. A 101 ends at its head.
  `keep_alive` is false for HTTP/1.0 (with or without `keep-alive`), `close` among any
  `Connection` field's options in any head, a body to the close, a 101, and bytes past
  the response. `rr.wire` counts the body as sent. CONNECT isn't supported.
- `http.client` reads with it, so one parser serves both; `read_response` keeps its
  signature, and `exchange` keeps one reader across reads instead of reading the
  response again from its start at each one. The client now refuses both framings and
  repeated `chunked`, which it took before; `max_body` counts the body decoded, with
  8 KB more allowed as sent; 1xx heads are limited by count rather than 8 KB together;
  and `read_response` with `closed` gives `READ_AT_CLOSE` for any whole response.
- No pool and no idle watch in goose-http: the pool's limits are the program's, a
  pooled socket is checked with a one-byte `recv` that must give `-EAGAIN`, and a watch
  couldn't close the race with a server's close
  ([decision](../docs/decisions.md#outbound-connections-blocking-on-a-lane-readiness-on-the-workers-loop)).

## Acceptance criteria

- [x] `test/outbound/response_reader.goose`: each framing, refusal, interim head,
      reuse decision, close, and limit, read whole and in pieces of 1, 3, and 64 bytes,
      and, for inputs of up to 2,048 bytes, cut at every byte, all finding the same
- [x] `test/outbound/proxy_loop.goose`: a proxy on `serve_epoll`, `serve`, and the
      emulated ring streams a length, a chunked body with trailers, a response after an
      interim head, which it counts but can't forward (goose-http has no call that sends
      a 1xx), a body to the close, and a backend that closes mid-body, with a length or
      chunked, which `http::cut` (task 092) passes on, or before its head, and reuses
      a pooled connection after the `-EAGAIN` check, replacing one the backend closed
- [x] `test/client/responses.goose` and `client.goose` updated for the stricter client
- [x] `fuzz_response` in `fuzz/fuzz.goose`, with seeds, `fuzz/build.sh`, and CI;
      compiled with Apple clang under ASan and UBSan and driven by a small mutating
      driver for 40 M inputs without a finding (2026-12-20)
- [x] `test/run_tests.py` passes on macOS at -O0 and -O2 (2026-12-20)
- [x] `test/run_tests.py` in an arm64 Linux container (`ubuntu:26.04`, seccomp
      unconfined, native io_uring): 116 tests at -O0 and -O2 passed (2026-12-20)
- [ ] `test/run_tests.py` on Windows. At `6b97902b` (Ryzen 7 5800X3D, Windows 11 Pro
      10.0.26300, Git Bash, clang-cl 22.1.3 from the VS 2026 Build Tools, Python 3.14.6,
      2026-12-20), 76 of 99 tests passed at -O0 and -O2, `response_reader` and
      `client/responses` among them; the other 23 import goose-tls and failed to build at
      "Could NOT find OpenSSL", which wasn't installed. To run again with OpenSSL.
- [x] A libFuzzer campaign of `fuzz_response`, which macOS's clang can't build: at
      `6b97902b`, `CC=clang fuzz/build.sh` in WSL2 (Ubuntu 26.04.1, kernel
      6.18.58.1-microsoft-standard-WSL2, clang 21.1.8, Ryzen 7 5800X3D), seeded from
      `fuzz/seeds/response` with `-max_total_time=1800`: 48,044,849 inputs, coverage 521
      edges and 2,457 features, a corpus of 862 inputs (253 KB), no finding (2026-12-20)
- [x] `test/run_tests.py` on x86-64 Linux, there, native io_uring: 116 tests at -O0 and
      -O2 passed (2026-12-20)
