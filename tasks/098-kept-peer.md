# 098: A connection's peer kept, one send in send_compressed, and no body limit

Status: in-progress

Three things a reverse proxy that tells its upstream the client's address on every
request (Waddle's tasks 008, 009, and 013) needs of goose-http:

- **A connection's peer, kept once asked for.** `http::peer` made a `getpeername` on
  each call, and Waddle calls it for each proxied request and h2 stream: 4.4% of a small
  `GET`'s instructions, user and kernel, against its 2% gate. On Linux, `net_peer` now
  keeps the address by descriptor once asked, in a table the workers share, and every
  close of a socket clears its entry
  ([decision](../docs/decisions.md#the-shim-keeps-a-connections-peer-once-its-asked-for)).
  A program that never calls `peer` allocates nothing, and runs nothing new on a
  request's path; a close reads one null pointer. macOS and Windows still ask each call.
- **`send_compressed` with one call of `send`.** It called `send` from two places, for a
  body it compressed and one it didn't. Waddle's task 008 found its plain `GET` 48 user
  instructions dearer once it called `send_compressed`, from the C compiler inlining
  `send` less with more callers.
- **No body limit, in `docs/api.md`.** `Config.max_body` had no documented "none". Set it
  to `1 << 62`: no body reaches it, since a `Content-Length` has at most 18 digits and
  a chunked or h2 body counts the bytes that have come. No code changes.

## Acceptance criteria

- [ ] `test-http.sh`'s `peers` and `h2-peers`, on every loop, over TLS and plain:
  `/client` from 127.0.0.2 and 127.0.0.3 in turn, on HTTP/1.1 and two h2 streams a
  connection, each gets its own connection's address and port; both fail with either
  close's clearing taken out
- [ ] `scripts/test.sh` passes; the fuzz targets run from their seeds with no finding
- [ ] Instructions per request, user and kernel, on epoll and io_uring, before and
  after: unchanged for a request that doesn't call `peer`, and one `getpeername` fewer
  for one that does
