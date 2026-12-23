# 097: A cut response over TLS ends without close_notify

Status: done (2026-12-23, in v0.8.22). Waddle's change AB, found in its task 007.

`http::cut` (task 092) clears `keep_alive` on HTTP/1.1, and the connection then closed as
a finished one does: over TLS, both loops sealed close_notify behind the last bytes, on
the ring in `seal` once the connection was `CLOSING`, on `serve_epoll` in `advance`'s seal
and in `close_conn`. A client that reads a body to the close, or takes close_notify as the
end of the data, then took a cut body for a whole one, which RFC 8446 §6.1 has
close_notify there to prevent.

`notifies(x)` is false for an exchange whose framing is `Framing.Cut`, or whose
response is still open and not raw, and the three places that may queue close_notify ask
it: the two seals after the state check that a connection staying open fails first, so a
keep-alive request's path runs no more of it, and `serve_epoll`'s `close_conn` before
`abandon`, which ends the response. The socket's FIN then ends the connection with no
close_notify, by which a TLS client that checks can tell a truncation (OpenSSL's
unexpected EOF; Python's `SSLEOFError` with `suppress_ragged_eofs=False`). A whole
response whose connection closes still ends with close_notify, and an upgraded
connection, whose bytes have no end of their own, closes as before.

The open response covers the other ways a response ends unfinished, found by review of
the first pass, which checked only `Cut`: a `MORE` that neither sends, ends, nor waits
closes the connection with the response open, which both loops sealed close_notify
after; and at the end of a stop's `grace_ms`, `serve_epoll`'s `close_conn` sent it for a
response still open, where the ring's final close sends none. With a body that ends with
the connection, as on HTTP/1.0, either read as whole. `close_conn`'s check was dead for a
cut, which `advance` shuts down first; it is what the stop takes. And `send_file`, when a
file's read failed or fell short, ended the response without marking it cut: it now sets
`Framing.Cut` there, unless a length was met, so HTTP/1.x sends no close_notify and h2
and HTTP/3 reset the stream rather than end it, and, as for `cut`, keep the connection
rather than send GOAWAY.

For `cut`, h2 needed nothing: it resets the stream with `INTERNAL_ERROR` and the
connection goes on. HTTP/3 has no close_notify.

## Acceptance criteria

- [x] `test/tls/cut_notify`: on `serve_epoll`, `serve` (io_uring here), and the emulated
  ring, without close_notify, at the socket's end: a cut with a `Content-Length`, a cut
  chunked response, a cut with a request pipelined after it (which isn't answered), an
  HTTP/1.0 body that ends with the connection whose `MORE` does nothing, the same with a
  file that ends early, and a response open at the stop that ends the loop. With
  close_notify: a whole response with `Connection: close`, alone and after a keep-alive
  one. An h2 cut gets `RST_STREAM` 2, as does an h2 file that ends early, and the
  connection answers a stream after each. On v0.8.21 every cut ended with close_notify,
  and after the first pass the stalled `MORE` and the short file still did on every
  loop, and the stop on `serve_epoll`.
- [x] `scripts/test.sh` on Tiamat.
- [x] Instructions per request unchanged, below.

## Instructions per request

As in task 096, on the same machine, the same day, on top of task 096's change: the first
pass, which checked only `Cut`, and the second, which also moved `close_conn`'s check
before `abandon`, once a connection. The benchmark is cleartext, so it shows the plain
path unchanged; over TLS, a keep-alive request runs the same state check as before, which
fails first.

| Loop | v0.8.21 | First pass | v0.8.21 again | Second pass |
|---|---:|---:|---:|---:|
| epoll | 829.4, 829.3, 829.3 | 829.4, 829.4, 829.3 | 829.4, 829.3, 829.3 | 829.3, 829.4, 829.4 |
| io_uring | 884.7, 884.7, 884.7 | 884.7, 884.7, 884.7 | 884.7, 884.7, 884.7 | 884.7, 884.7, 884.7 |
