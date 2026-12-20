# 092: Cut a begun response short

Status: in-progress (2026-12-20, for task 091's proxy). Built and tested on macOS and
arm64 and x86-64 Linux; the Windows run with OpenSSL remains.

A proxy that streams a backend's response with `begin`, `send`, and `end` had no way to
tell the client the backend failed partway: `end` writes a chunked body's last chunk,
and on h2 and HTTP/3 ends the stream, so a cut body looked whole. A body with a
`Content-Length` left short already closed the connection on HTTP/1.1, but not on h2
or HTTP/3.

`http::cut(out)` ends a begun response as failed. It marks the stream with a framing,
`Framing.Cut`, rather than a field, so `Stream` doesn't grow:

- HTTP/1.1 writes nothing more and clears `keep_alive`, so the connection closes once
  what was sent has gone, through the same path as a body short of its length.
- h2's `emit` resets the stream with `INTERNAL_ERROR` (RFC 9113 §7: an unexpected
  failure, where CANCEL means the stream isn't needed). The handler ended the
  exchange, so it gets no `CLOSED`, nor an `END` it was owed. No GOAWAY: the
  connection's other streams go on.
- HTTP/3's `h3_emit` resets the stream and stops its input with `H3_REQUEST_CANCELLED`,
  which RFC 9114 §4.1.1 names for a request processed in part, through
  `h3_stop_both`, the part of `h3_reset` that owes the frames.
- After an upgrade, `cut` is `end`.

What `cut` can't do: on HTTP/1.x, a response with a `Content-Length` whose bytes have
all been sent, or one that ends with the connection, looks whole however it ends; and
a reset doesn't take back bytes already framed.

On HTTP/3, a handler that ended its response at the `REQUEST` of a body too long to
gather still got that body's `BODY` calls. It no longer does, as on HTTP/1.1 and h2
(`h3_takes_body`).

## Acceptance criteria

- [x] `test/http/stream.goose`: no last chunk, `keep_alive` cleared, nothing written
      after the cut, a cut before any send, and a cut after an upgrade
- [x] `test/h2/driver.goose`: a stream cut at `MORE`, after its head and a piece went,
      gets RST_STREAM with `INTERNAL_ERROR`, with no GOAWAY, and a stream the client
      opens after it is answered
- [x] `test/h3/response_trailers.goose`: a stream cut at `REQUEST`, after a piece or
      before any, owes RESET_STREAM and STOP_SENDING with code 268, and no GOAWAY.
      Not tested: an HTTP/3 cut after an earlier call's frames went, and an h2 cut
      while an `END` is owed
- [x] `test/h3/unknown_length.goose`: a handler that answers at `REQUEST` gets no
      `BODY` of a body too long to gather
- [x] `test/outbound/proxy_loop.goose`: a backend that closes mid-way through a
      chunked body reaches the client as "closed early" on `serve_epoll`, `serve`,
      and the emulated ring; with `end` in place of `cut`, it reaches it whole
- [x] `test/run_tests.py` on macOS at -O0 and -O2 (2026-12-20)
- [x] `test/run_tests.py` in an arm64 Linux container (`ubuntu:26.04`, seccomp
      unconfined, native io_uring): 116 tests at -O0 and -O2 passed (2026-12-20),
      once `proxy_loop`'s client waited for the backend's close after `/bye`, whose
      race had shown as a 502 at -O0 and -O2 in one run
- [ ] `test/run_tests.py` on Windows. At `6b97902b` (task 091's machine and tools,
      2026-12-20), `http/stream` and `h2/driver` passed at -O0 and -O2, but
      `h3/response_trailers` and `h3/unknown_length` import goose-tls and failed to build
      without OpenSSL. To run again with OpenSSL.
- [x] `test/run_tests.py` on x86-64 Linux (WSL2, kernel 6.18.58.1, gcc 15.2.0, native
      io_uring): 116 tests at -O0 and -O2 passed (2026-12-20)
- [x] No field: `cut` marks the stream's framing. HTTP/1.1's request path is
      unchanged; h2's and HTTP/3's `emit` add one comparison of the framing to each
      response
