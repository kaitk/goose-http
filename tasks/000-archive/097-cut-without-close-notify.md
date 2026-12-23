# 097: A cut response over TLS ends without close_notify

Status: done (2026-12-23, in v0.8.22). Waddle's change AB, found in its task 007.

`http::cut` (task 092) clears `keep_alive` on HTTP/1.1, and the connection then closed as
a finished one does: over TLS, both loops sealed close_notify behind the last bytes, on
the ring in `seal` once the connection was `CLOSING`, on `serve_epoll` in `advance`'s seal
and in `close_conn`. A client that reads a body to the close, or takes close_notify as the
end of the data, then took a cut body for a whole one, which RFC 8446 §6.1 has
close_notify there to prevent.

`notifies(x)` is false for an exchange whose framing is `Framing.Cut`, and the three
places that may queue close_notify ask it, after the state check that a connection
staying open fails first: a keep-alive request's path runs no more of it. The socket's
FIN then ends the connection with no close_notify, by which a TLS client that checks can
tell a truncation (OpenSSL's unexpected EOF; Python's `SSLEOFError` with
`suppress_ragged_eofs=False`). A whole response whose
connection closes still ends with close_notify.

h2 needed nothing: `cut` resets the stream with `INTERNAL_ERROR` and the connection goes
on. HTTP/3 has no close_notify.

## Acceptance criteria

- [x] `test/tls/cut_notify`: on `serve_epoll`, `serve` (io_uring here), and the emulated
  ring, a cut with a `Content-Length` and a cut chunked response end without
  close_notify, at the socket's end, a whole response with `Connection: close` ends
  with it, and an h2 cut gets `RST_STREAM` 2, after which the connection answers the next
  stream. On v0.8.21 both cuts ended with close_notify on every loop.
- [x] `scripts/test.sh` on Tiamat.
- [x] Instructions per request unchanged, below.

## Instructions per request

As in task 096, on the same machine, the same day, with this change on top of task 096's.
The benchmark is cleartext, so it shows that the plain path is unchanged; over TLS, a
keep-alive request runs the same state check as before, which fails first.

| Loop | v0.8.21 | This change |
|---|---:|---:|
| epoll | 829.4, 829.3, 829.3 | 829.4, 829.4, 829.3 |
| io_uring | 884.7, 884.7, 884.7 | 884.7, 884.7, 884.7 |
