# Changelog

What each tag adds. Each release names the Goose compiler it was built and tested with.

## Unreleased

Fixed:

- On Linux and macOS, HTTP/3 on every address answers a client from the address it
  asked. The system picked one before, so on a machine with several a client could get
  its answer from another, which QUIC drops, and then stayed on TCP.
- `Config.memory_budget` counts the bytes of h2 responses that wait for the client's
  windows. Before, a client that kept its window at 0 and asked for large responses on
  many streams made a worker hold them all, uncounted. When the share is full, the
  connection charged longest is reset, so a slow h2 client can now lose its connection
  under memory pressure. One whose responses alone would hold more than a worker's share
  is reset too. Without a budget nothing changes
  ([API](docs/api.md#config-and-shutdown)).
- It counts the h2 request bodies that a worker holds as well: those gathered for
  `REQUEST`, and what comes while the handler waits. 128 uploads on one connection held 8
  MiB uncounted. Under memory pressure a client whose upload waits on a slow handler can
  now lose its connection ([API](docs/api.md#config-and-shutdown)).
- An h2 client with large windows that doesn't read its socket can't make a worker hold
  its streams' responses under one 3 MiB charge. New streams and bodies wait once the write
  buffer is full, on `serve_epoll` too, and what handlers woken meanwhile answer past 1
  MiB is charged in bytes, so under a budget such a client can lose its connection.
- On Linux, `write_ms` no longer closes an HTTP/1.1 client soon after its socket took more
  of a response, though the client was acknowledging it. The sweep missed what it
  acknowledged between that send and the next sweep.
- On h2, a stream whose client gave it credit is no longer reset because another stream's
  response kept the socket busy for `write_ms`. The loops don't read the credit meanwhile.
  `serve_epoll` reset such a stream each time, and `serve` rarely.
- With goose-tls built for libssl's server, a TLS client that asks for key updates and
  doesn't read can't make `serve` queue its answers without end: past `max_queued` it stops
  reading. goose-tls's own server, the default, ends such a client.
- An HTTP/3 client that sends a request's head a byte at a time no longer keeps its
  connection. Only a whole head or trailers and a body's bytes count as a request moving,
  as on h2, so the connection closes 30 s after one last did
  ([API](docs/api.md#http3)).
- At `Config.max_conns`, a new HTTP/3 client takes the place of the QUIC connection quiet
  longest, as over TCP. Before, it waited up to 30 s for an idle one to end. It's sent a
  Retry first, so false addresses end no connection ([API](docs/api.md#http3)).
- What an h2 client sends while a long response goes to it no longer waits for that
  response's end. A new request had no answer in 12 s beside a response written at `MORE`,
  and a canceled one went on, 300 MB in one case. A client that sends a large upload
  before it reads its responses can still stop both sides, as on HTTP/1.1.
- A handler that writes at `MORE` slower than its client reads no longer keeps a
  `serve_epoll` worker for as long as its response lasts, or a `serve` worker on h2.
- On `serve`, an h2c client that shuts its side after its requests gets their responses
  whole, as on `serve_epoll`. The last part could be cut.
- `serve` refuses a `Config.max_queued` below 1 with `EINVAL`. Before, every connection
  stopped after its first answer.

Documented:

- `http::net_unacked`, the bytes a socket of the program's own holds that its peer hasn't
  acknowledged ([API](docs/api.md#what-a-sockets-queue-holds)).

## v0.10.0 (2026-12-29)

Clients that a handler doesn't know can't shut out those it does, with two options that
are off by default. Two fixes apply without them. Goose `v2026.6`, goose-hash `v0.0.10`,
goose-tls `v0.0.12`, and goose-compress `v0.1.8`, as before.

Added:

- `Config.max_trusted` and `http::trust(out)`: a handler marks the TCP connections of
  clients it has checked, up to that many. They don't give way at `Config.max_conns`, and
  the others do, busy or not. The mark ends with the head of the connection's next
  request. HTTP/3's connections can't be marked
  ([API](docs/api.md#clients-a-handler-knows)).
- `http::mark(out)`, `http::marked(m)`, and `http::unmark(m)`: a handler asks after a mark it
  gave another connection of its worker, and takes it back
  ([API](docs/api.md#clients-a-handler-knows)).
- `Config.head_first`: the handler gets `REQUEST` with the head, before a body that fits
  in the read buffer, and can refuse at once, on HTTP/1.1, h2 and HTTP/3. Over HTTP/3, a
  request with `Expect: 100-continue` then gets `100 Continue`
  ([API](docs/api.md#clients-a-handler-knows)).

Fixed:

- On h2, a handler that answered before the request's body ended got the rest of it in
  `BODY` and `END` while the response waited for the client's window. It gets neither after
  its answer now, as on HTTP/1.1 and HTTP/3.
- At `Config.max_conns`, `serve_epoll` with several listeners takes waiting clients from
  each in turn. Before, a later listener's clients waited until an earlier one's had all
  been served.

## v0.9.0 (2026-12-28)

HTTP/3 does what HTTP/1.1 and h2 do: exchanges wait, a chooser picks each connection's
certificate, and its clients' memory is under the budget. Listeners can be opened before
the workers start, and a stop is final. Goose `v2026.6`, goose-hash `v0.0.10`, goose-tls
`v0.0.12`, from `v0.0.11`, and goose-compress `v0.1.8`.

Breaking:

- `http::tls_hello` returns whether to go on: true for the connection as the chooser left
  it, and false to refuse the client with an `unrecognized_name` alert. To migrate, a
  chooser returns true where it returned nothing.
- `http::h3_server()` and `http::h3_server(fresh)` take no context, and there is no
  `h3.release()`: HTTP/3's connections use the `TlsServer`'s context, and its chooser. To
  migrate, drop the argument and the call. The context's ALPN list must include `h3`,
  and a chooser is now asked for QUIC's connections too.
- A stop is final. A loop that starts after `http::stop()` returns at once, where it
  served until the next stop, so a signal during the start isn't lost. A program can't
  stop its loops and serve again in the same process.

Added:

- HTTP/3 exchanges wait: `later`, `later_reply`, `wait_socket`, `take_input` and
  `hold_input` work as on h2, and PINGs keep a waiting connection open
  ([API](docs/api.md#http3)).
- `http::open_listeners(cfg)`, called in main, opens the TCP and UDP ports of all workers
  before any starts, and returns the call, the port and the code of one that can't be
  had. A port that another program has, or a second copy of this one, is `EADDRINUSE`.
  `http::close_listeners()` closes what no loop took ([API](docs/api.md#running-a-server)).
- `http::Error` has the `port` of a listener that failed, which `http::report` prints.
- On HTTP/3, `out.drop_input()` tells the client to stop its upload, and `out.peer()` and
  `req.client(...)` give the client's address.
- `http::H3_BODY_MAX`, 65,535 bytes, is the most that one `BODY` holds on HTTP/3, where it
  could hold the stream's whole window of 1 MiB.

Changed:

- `Config.memory_budget` covers what HTTP/3's clients hold, in one share with TCP's, so
  either protocol's stalled clients can cost the other's a connection
  ([API](docs/api.md#http3-under-a-memory-budget)). In a 64 MB container under attack, a
  worker stays under 50 MB; without this, clients that took nothing had it killed.
- An HTTP/3 connection has at most 4 MiB unacknowledged and queues about 1 MiB more.
- An HTTP/3 stream whose client holds its response for `Config.write_ms` is reset, as on h2.
- An HTTP/3 client that resets more than 512 requests at once, or 32 a second after that,
  before they're answered is disconnected, as on h2.
- Once a quarter of `Config.max_conns`, or 1,024, QUIC connections wait for their clients
  to show their addresses, new ones get a Retry first. Such a connection closes after 10 s.
- A connection whose ALPN chose `acme-tls/1` closes once its handshake is done, and no
  request on it reaches the handler.

Fixed, on HTTP/3:

- An upload that loses many packets goes on. More gaps than a stream could note closed the
  connection.
- Requests answered before their bodies were read give their bytes back to the
  connection's credit, so a client can keep sending them.
- A `RESET_STREAM` or `STOP_SENDING` whose packet is lost is sent again.
- Packets sent before an acknowledged ACK-only packet are found lost at once.
- A client that updates its keys before the last update is acknowledged is closed with
  `KEY_UPDATE_ERROR`.
- A serve that follows a failed one on the same thread goes by its own `Config`.

Fixed, in `http.client`: a TLS handshake whose deadline passed can go on with a later
deadline. It had lost the bytes it was sending.

## v0.8.32 (2026-12-27)

Tests only: a program behaves as on v0.8.31, and needn't move. Goose `v2026.6`, goose-hash
`v0.0.10`, goose-tls `v0.0.11`, and goose-compress `v0.1.8`, as in v0.8.31.

Added:

- A fuzz target, `fuzz_fields`, checks how `Authorization` and `Accept-Encoding` are read
  against plain readers. It has found nothing
  ([development](docs/development.md#fuzz-the-parsers))

## v0.8.31 (2026-12-26)

Linux programs build and run without liburing. Goose `v2026.6`, goose-hash `v0.0.10`,
goose-tls `v0.0.11`, and goose-compress `v0.1.8`, as in v0.8.30.

Changed:

- Linux programs no longer need liburing: not `liburing-dev` to build, nor
  `liburing.so.2` to run. The io_uring loop calls the kernel itself. Building needs
  kernel headers from Linux 6.1 or later, which `libc6-dev` brings on Debian 12,
  Ubuntu 24.04, and later
  ([decision](docs/decision-history.md#the-shim-calls-io_uring-itself-without-liburing)).

## v0.8.30 (2026-12-26)

With `Config.ring_direct`, a listener whose clients fill every ring's file table takes
clients again as connections close. Goose `v2026.6`, goose-hash `v0.0.10`, goose-tls
`v0.0.11`, and goose-compress `v0.1.8`, as in v0.8.29.

Fixed:

- With `Config.ring_direct`, a listener whose clients filled every ring's file table
  takes clients again as connections close. It took none until the process restarted,
  after its last accept found no free slot, or after a cancel at `Config.max_conns`
  found no accept in flight. Past 16 rings, accepts also take a ring with any slot
  free, not only one with a quarter free
  ([decision](docs/decision-history.md#direct-descriptors-and-rings-past-the-first-behind-configring_direct)).

## v0.8.29 (2026-12-25)

Pipelined requests on `serve` that wait are answered in place, and a TLS client's
close_notify waits for requests held behind a send. Goose `v2026.6`, goose-hash `v0.0.10`,
goose-tls `v0.0.11`, and goose-compress `v0.1.8`, as in v0.8.28.

Changed:

- On `serve`, requests pipelined behind an exchange that waits cost CPU in step with
  their number: when the wait ends, the loop answers what it holds in place, where it
  copied all of it again for each request that waited. One write of 5,800 pipelined
  GETs, each waiting, cost 0.45 s of CPU and now costs 0.05 s, where `serve_epoll`
  takes 0.03 s ([decision](docs/decision-history.md#held-input-is-answered-in-place)).

Fixed:

- On `serve`, a TLS client that pipelines requests and then sends close_notify gets
  every response, as a plain client that shuts its side does: those past
  `Config.max_queued` were lost. Behind a wait, close_notify is still the client gone.

## v0.8.28 (2026-12-25)

Less memory for clients that don't read, and for boxes with large slots. Goose `v2026.6`,
goose-hash `v0.0.10`, goose-tls `v0.0.11`, and goose-compress `v0.1.8`, as in v0.8.27.

Changed:

- Under a memory budget (`Config.memory_budget`, by default a container's limit), Linux
  takes little more of a response than the client's window lets out. The rest waits in the
  loop, where the budget charges it and `write_ms` applies
  ([decision](docs/decision-history.md#under-a-memory-budget-what-a-client-doesnt-read-waits-in-the-loop)).
  An h2 connection on `serve` still makes up to `Config.h2_pass` ahead, so a program in a
  small container sets that lower too. Without a budget nothing changes.
- `http::mail_take` takes memory for the longest message it finds, where it took a whole
  slot's at each call.

## v0.8.27 (2026-12-24)

Idle connections give way at `Config.max_conns`. Goose `v2026.6`, goose-hash `v0.0.10`,
goose-tls `v0.0.11`, and goose-compress `v0.1.8`, as in v0.8.26.

Changed:

- At `Config.max_conns`, a worker accepts while a connection is quiet, idle between
  requests or silent since its accept, and each client it takes there closes the one
  quiet longest, with GOAWAY on h2 and close_notify on TLS, as nginx reuses its
  keep-alive connections when `worker_connections` runs out
  ([decision](docs/decision-history.md#at-max_conns-idle-connections-give-way-to-waiting-clients)).
  With none quiet, clients wait in the backlog, and those `serve`'s accepts took already
  wait, held, where before they were closed. Below the cap nothing runs.

## v0.8.26 (2026-12-24)

`http.compression` decodes request bodies sent with gzip. Goose `v2026.6`, goose-hash
`v0.0.10`, and goose-tls `v0.0.11`, as in v0.8.25, and goose-compress `v0.1.8`, from
`v0.1.7`: a program that imports `http.compression` declares the same tag. Its encoders
give the same bytes.

Added:

- `http::decoded_body(req, body, out, limit)`, in `http.compression`, gives a whole
  request body, such as `gather`'s, without its `Content-Encoding`: gzip decoded onto
  `out`, or the body itself. With it comes the status to answer: 200, 413 where the body
  or what it decodes to is longer than `limit`, 400 for damaged gzip, or 415 for another
  coding.

## v0.8.25 (2026-12-24)

`http::mail_wait` can sleep without its spin, for a thread nobody waits on. Goose
`v2026.6`, goose-hash `v0.0.10`, goose-tls `v0.0.11`, and goose-compress `v0.1.7`, as in
v0.8.24.

Added:

- `http::mail_wait(box, ms, spin)`: `spin`, true by default, as before; false skips the
  2,000 `PAUSE`s the wait spins on the box's count before it sleeps in the kernel. The
  spin answers a sender that waits on the reply a few microseconds sooner; a thread whose
  mail nobody waits on, such as an access log's writer, gains nothing from it and takes
  the CPU from the workers that share it. Waddle's log writer spent about 860 user
  cycles a request on the spin, 6.8% of a 64-byte `GET`'s with its log on, one worker on
  one CPU.

## v0.8.24 (2026-12-24)

Newer goose-hash and goose-tls; goose-http's own code is as in v0.8.23. Goose `v2026.6`,
goose-hash `v0.0.10`, goose-tls `v0.0.11`, and goose-compress `v0.1.7`.

Changed:

- goose-hash `v0.0.10`, from `v0.0.8`, which `http.websocket` and `http.wsclient`
  declare, and goose-tls `v0.0.11`, from `v0.0.10`, which `http.tls`, `http.h3`,
  `http.client`, and `http.wsclient` do: a program that imports one of these declares
  the same tags. goose-hash's scrypt now gives its memory back to the OS when it
  returns, 64 MB at the usual cost, and goose-hash checks bcrypt hashes; goose-tls adds
  `tls::covers` and `tls::not_after`, a certificate's names and expiry. goose-http uses
  none of these.

## v0.8.23 (2026-12-23)

`http::peer` makes one `getpeername` a connection on Linux rather than one a call, and
`Config.max_body` has a documented value for no limit. Goose `v2026.6`, goose-hash
`v0.0.8`, goose-tls `v0.0.10`, and goose-compress `v0.1.7`, as in v0.8.22.

Changed:

- `http::peer`, and `http::client` through it, on Linux: the first call for a connection
  makes a `getpeername`, and the shim keeps the address by descriptor until the socket
  closes, so the connection's later requests and h2 streams, over TLS or not, read it
  with no system call. The table is the process's, 20 bytes a descriptor in blocks of
  1,024, allocated only once a program calls `peer`, for descriptors below 1,048,576.
  Every close of a socket clears its entry first, so a descriptor's next connection,
  on any worker, never gets the last one's address; the entries are atomics. A program
  that never calls `peer` runs nothing new on a request's path: it has an 8 KiB table
  of null block pointers, and each close checks one. `http::net_peer` still asks each
  call. A client that resets after its peer was kept still has its address, where
  `getpeername` gave `ENOTCONN`. macOS and Windows still make one call each time (task
  098).
- `docs/api.md`: `Config.max_body` set to `1 << 62` is no limit. No body reaches it, as
  a `Content-Length` has at most 18 digits.

Request costs: user instructions a request unchanged for a request that doesn't call
`peer`, 829.4 on `serve_epoll` and 884.8 on io_uring; one that calls it twice makes no
`getpeername` after the connection's first, about 2,600 kernel instructions fewer and 12
user instructions more (task 098).

## v0.8.22 (2026-12-23)

What an access log and metrics need, off every request's path: a blocking write that a
closed pipe can't end, the loop's refusal at `CLOSED`, a worker's open connections, and
two functions made API; and a cut response over TLS ends without close_notify. Goose
`v2026.6`, goose-hash `v0.0.8`, goose-tls `v0.0.10`, and goose-compress `v0.1.7`, as in
v0.8.21.

Added:

- `http::write_fd(fd, bytes)`: all of `bytes` to a descriptor with `write(2)`, again
  after a short write or `EINTR`; the bytes written, fewer when an error came after
  some went, or `-code`; it blocks on a blocking descriptor, and on a nonblocking one
  stops when it fills, with `-EAGAIN` if nothing went. It blocks `SIGPIPE` in the
  calling thread, and leaves it blocked, so a pipe whose reader has gone gives
  `-EPIPE`. For a lane's thread: Goose's `write_stdout` is stdio's, whose lock a
  thread blocked by a full pipe holds through the flush at exit. On Windows,
  `WriteFile` to the standard handles, descriptors 0 to 2 only.
- At `CLOSED`, `ev.status` is the status of the refusal the loop wrote in the handler's
  place for the exchange, 400, 408, 413, or 500, on HTTP/1.x, h2, and HTTP/3, and 0
  when it wrote none, as for a client that left. Before, a handler couldn't tell a
  413 from a client that left.
- `http::open_connections()`: the client connections the worker's loop holds, in its
  handler at `WORKER`, and 0 at `STARTED`; -1 elsewhere.
- `http::cgroup_limit()` and `http::stops()`, which `memory_budget` and the loops
  already used, are documented in `docs/api.md` as API, each with a test.
- `fuzz_forwarded`: `forwarded_client` over `X-Forwarded-For` and `Forwarded` field
  lines, checked against a plain walk from the nearest hop, and `node`, `network`, and
  `ipv6_into` round-tripped through `format_address`. CI fuzzes it with the others.

Fixed:

- TLS: a response cut with `out.cut()` ended its connection with close_notify, on
  io_uring, the emulated ring, and `serve_epoll`, so a client reading the body to the
  close took it as whole. The connection now ends without close_notify, by which a
  client that checks for it can tell a truncation (RFC 8446 §6.1); a whole response
  whose connection closes still ends with it. A connection closed with its HTTP/1.x
  response unfinished, after a `MORE` that does nothing, or at the end of a stop's
  `grace_ms` on `serve_epoll`, sent close_notify too, and now doesn't. A file that
  ends early under `send_file` is now cut: no close_notify over HTTP/1.x, and on h2 and
  HTTP/3 a reset rather than the stream's end, with the connection going on rather than
  sent GOAWAY. h2 resets a cut stream, as before (task 097).

- `forwarded_client` with `Forwarded`: an element it couldn't read, as `junk` or
  `for=192.0.2.1;;`, ended the reading of its field line, so the hops after it, nearer
  the server, were never read, and the client was taken to be the peer: a client behind
  a trusted proxy that appends to the client's line could pass for the proxy. The
  element now hides the hops before it only, as an unreadable `X-Forwarded-For` hop
  does, and the walk goes on after its comma outside a quoted string; a quoted string
  that doesn't end, or holds a byte it can't, still ends the line. `fuzz_forwarded`'s
  reference walk had the same rule, which is why it didn't find this.

Request costs: user instructions a request unchanged, 884.7 on io_uring and 829.3 on
`serve_epoll` (task 096).

## v0.8.21 (2026-12-22)

`http::STARTED` lets a worker tell others its address before its first request. Goose
`v2026.6`, goose-hash `v0.0.8`, goose-tls `v0.0.10`, and goose-compress `v0.1.7`, as in
v0.8.20.

Added:

- `http::STARTED`: each loop calls the handler with it once, after its listeners and
  box are open and before the handler sees any connection or request, as for
  `WORKER`: no bytes, tag 0, a copy of `fresh`, and a reply that sends nothing. In a
  loop with a box, `http::worker_address()` is valid there, so a worker can tell a
  lane or a publisher where it is before its first request; without one, the
  default, it's an address every send finds `STALE`. Workers don't wait for each
  other's `STARTED`. Tested on io_uring, the emulated ring, and `serve_epoll` on
  Linux, with one worker and two, and without a box; IOCP, kqueue, TLS, and HTTP/3
  run the same code in `serve` and `serve_epoll`. A handler that ignores kinds it
  doesn't know, as `serve(cfg)`'s does, is unchanged; one whose `else` takes every
  kind not named before it gets `STARTED` there too.

## v0.8.20 (2026-12-22)

On Linux, `write_ms` counts what a slow reader acknowledges as progress. Goose
`v2026.6`, goose-hash `v0.0.8`, goose-tls `v0.0.10`, and goose-compress `v0.1.7`, as in
v0.8.19.

Fixed:

- HTTP/1.1, Linux: `Config.write_ms` closed a client that read a large response
  slowly but steadily, as at 64 KiB/s, or that slowed below about 140 KB/s once its
  send buffer had grown to 4 MB: Linux takes more of a full socket only once about a
  third of its buffer is free. The sweep now counts the bytes a client acknowledges as
  progress, 16 KiB at a time, from its second sample, on io_uring, the emulated ring,
  and `serve_epoll`, for a response that keeps its connection or closes it; not with
  `Config.ring_direct`, nor on macOS or Windows. A client that takes less than about
  16 KiB per `write_ms` is closed as before. A client that acknowledges
  less often than `write_ms`, as one at 8 KiB/s with a default receive buffer does, is
  still closed, and below a `write_ms` of about 2 s the second sample can come too late
  ([decision](docs/decision-history.md#a-slow-readers-acknowledgements-are-progress)).

## v0.8.19 (2026-12-22)

h2 ignores frames in flight for a stream it reset however many it reset since, and
streams a client opens after a GOAWAY. Goose `v2026.6`, goose-hash `v0.0.8`, goose-tls
`v0.0.10`, and goose-compress `v0.1.7`, as in v0.8.18.

Fixed:

- h2: DATA or trailers in flight when the server reset their stream are ignored
  whatever the number of resets since (RFC 9113 §5.1). A connection kept only the last
  16, so after 17 uploads answered early, as with `drop_input`, DATA already on its way
  for the first ended the connection with `STREAM_CLOSED`, and every other stream with
  it. A connection now keeps the highest stream it reset, and ignores DATA, and header
  blocks with END_STREAM, for any stream not open at or below it, as RFC 9113 §5.1
  allows for a closed stream: one that closed normally or by the client's reset is
  ignored there too. Above it, such frames still end the connection with
  `STREAM_CLOSED`. An empty DATA with END_STREAM on an ignored stream spends from the
  control budget, as one without END_STREAM did.
- h2: a stream a client opens after the server's GOAWAY is ignored, with its DATA,
  RST_STREAM, and WINDOW_UPDATE (§6.8): its DATA ended the connection with
  `STREAM_CLOSED`, with the streams still finishing, and a later GOAWAY named its id,
  higher than the first one's. One whose HEADERS came before the GOAWAY and its last
  CONTINUATION after is refused with `REFUSED_STREAM`.
- h2: a client's GOAWAY is answered with the server's own, after which the streams open
  finish and the connection ends. The client's later streams were dropped with no
  GOAWAY to say so.
- h2: a stream error on an idle stream ends the connection rather than sending
  RST_STREAM for an idle stream (§6.4): with `PROTOCOL_ERROR`, as for a WINDOW_UPDATE of
  0 past the last stream opened, or a PRIORITY's own code, as `FRAME_SIZE_ERROR` for one
  of 4 bytes. Every even stream is idle, as the server opens none: DATA, RST_STREAM, or
  WINDOW_UPDATE for one below the last stream opened, which got `STREAM_CLOSED` or was
  ignored, ends the connection with `PROTOCOL_ERROR`.

## v0.8.18 (2026-12-21)

`http::raise_open_files` raises the soft open-file limit to a need. Goose `v2026.6`,
goose-hash `v0.0.8`, goose-tls `v0.0.10`, and goose-compress `v0.1.7`, as in v0.8.17.

Added:

- `http::raise_open_files(need)` raises the process's soft `RLIMIT_NOFILE` to `need`,
  or as far as the hard limit lets it, and never lowers it: it returns the soft limit
  then in force, or `-code`. A program that holds more connections than the common
  soft limit of 1,024 lets, such as a proxy with two descriptors an exchange, calls it
  before it starts its loops, and can warn when the result is below `need`. `serve`
  doesn't call it. Windows has no such limit: every `need` but a negative one, which is
  `EINVAL`, gets `i64`'s largest value.

## v0.8.17 (2026-12-21)

Three pre-authentication denial-of-service fixes from the task 094 security audit: an
h2 response no longer aborts the process when a stream's window goes negative, a header
block takes at most 64 CONTINUATION frames, and an HTTP/3 connection whose first packet
fails authentication releases its slot. Goose `v2026.6`, goose-hash `v0.0.8`, goose-tls
`v0.0.10`, and goose-compress `v0.1.7`, as in v0.8.16.

Fixed:

- h2: a SETTINGS reduction can leave a stream's send window negative (RFC 9113 §6.9.2),
  and the response's empty final DATA then sliced with a negative length, aborting every
  worker — one pre-authentication connection killed the process. The send length is
  clamped at zero, and the empty final DATA with END_STREAM goes out as §6.9.1 permits,
  debiting no flow-control credit.
- h2: a header block split into many tiny CONTINUATION frames cost the same work per
  frame whatever its payload, and only empty fragments were charged against the control
  budget, so about 2 MB/s of one-byte fragments pinned a worker core. A block now takes
  at most 64 CONTINUATION frames past its HEADERS; past that the connection ends with
  ENHANCE_YOUR_CALM.
- h3: a datagram that failed packet authentication after its connection was accepted
  left a live slot with no idle timer and no sweep — 5,000 crafted datagrams retained
  about 80 MB, unchanged past the idle constant. A connection the datagram loop accepted
  itself is now released when its first packet never enters the managed lifecycle;
  established connections keep their semantics.
- Docs: `docs/api.md` now states that the static-file `file_path` check is lexical and
  that opening the path follows symlinks, as nginx and Go's `http.FileServer` do by
  default.

## v0.8.16 (2026-12-21)

`http::hold_input` pauses a request body that a wait takes. Goose `v2026.6`, goose-hash
`v0.0.8`, goose-tls `v0.0.10`, and goose-compress `v0.1.7`, as in v0.8.15.

Fixed:

- `http::hold_input` after `http::take_input` did nothing; it now pauses the body. A
  handler whose wait takes a request's body can hold it again, at any `BODY`, until
  the wait's `WAKE`, `REPLY`, or `TIMEOUT`: a proxy whose upstream is blocked stops
  reading its client on HTTP/1.1, and on h2 holds at most the stream's window, rather
  than take the rest of the upload into memory up to `Config.max_body`. The next wait
  that takes the body gets the rest in order. On HTTP/1.1 the piece that ends a
  Content-Length body is still followed by `END` in the same pass; on h2 the DATA held
  comes as one `BODY`.
  Upgraded exchanges hold as before.

## v0.8.15 (2026-12-21)

`http::drop_input` lets a handler drop the rest of a request's body and answer before it
ends, an h2 stream that flow control holds is reset at `write_ms`, and a chunk's size
line holds at most 128 bytes. Goose `v2026.6`, goose-hash `v0.0.8`, goose-tls
`v0.0.10`, and goose-compress `v0.1.7`, as in v0.8.14.

Added:

- `http::drop_input(out)` gives up the rest of the request's body, so a response can go
  out while an upload still comes: no more `BODY` or `END`, and `MORE` as the client has
  room. HTTP/1.x reads the rest raw and throws it away, stops reading once
  `Config.max_drain` bytes have gone, and closes after the response; h2 throws the
  stream's DATA away and, unless the client has ended it, resets it with `NO_ERROR`
  after the response; HTTP/3 ignores it.
  A send_file wait behind it gets `MORE` after the file. A plain HTTP/1.x client that
  shuts its side partway through a dropped body still gets the response.

Changed:

- A chunk's size line, from its first hex digit to its CR, extensions included, may
  hold at most `http::MAX_CHUNK_LINE`, 128 bytes, in a request and in a response that
  `ResponseReader` or the buffered client reads. `max_body` counts decoded bytes, so a
  client could send 1-byte chunks with extensions as long as the read buffer, about
  16,000 bytes on the wire for each byte of body. A longer line is refused at its
  129th byte, however it arrives: a request gets 400 and the connection closes, or,
  once a response has begun or after an early answer, the connection closes after
  what was sent, unless a limit met earlier in the body has refused it;
  `ResponseReader` gives `RESPONSE_ERROR` "chunk", `http::read_response`
  `READ_MALFORMED`, and a `Session` the error "response". A valid line over 128
  bytes, served or read before, is now refused, in both directions. Trailer fields
  keep their limits.
- An h2 stream whose response the client's flow control holds, with DATA waiting for
  window or `MORE` to offer, is reset with `CANCEL` once the per-second sweep has found
  it held for `write_ms`, as an HTTP/1.1 client that stops reading is closed. Its
  handler gets `CLOSED` if owed a call; the other streams go on. At most 8 a connection
  are reset each sweep.
- `http::answer` takes a `DISCARDED` function after the handler, called with whether a
  dropped body's allowance is used up and returning whether output may go on. A test
  that drives `answer` passes a named function that returns true.

Fixed:

- h2 streams whose DATA waits for the connection's window take it in turn, the next
  pass starting after the last stream that sent. Each pass moved the turn on by one,
  the one that sent nothing too, and one stopped at the output's limit didn't move it,
  so the same stream could keep going first: with two streams one
  could take every WINDOW_UPDATE the client sent while the other got nothing, and with
  the reset at `write_ms` above the starved one was reset.
- A request's trailers that arrive after the server reset their h2 stream, as after an
  answer before the body's end, a `cut`, or a body past `max_body`, are decoded, for
  the HPACK table, and dropped (RFC 9113 §5.1), as far as the 16 resets the connection
  remembers reach. They ended the connection with `STREAM_CLOSED`, and a trailer block
  whose CONTINUATION came after the reset was taken for a new request and reset with
  `PROTOCOL_ERROR`. Each block dropped spends what a reset from the client does, so
  blocks repeated on a reset stream's id end the connection with `ENHANCE_YOUR_CALM`.

## v0.8.14 (2026-12-21)

`http::closed_reply` builds the reply for a framework's own `CLOSED` or `DONE` call, so a
framework no longer copies the stream with its timer set to `http::OVER` by hand, and
two of v0.8.13's notes are narrowed. Goose `v2026.6`, goose-hash `v0.0.8`, goose-tls
`v0.0.10`, and goose-compress `v0.1.7`, as in v0.8.13.

Added:

- `http::closed_reply(out, sink, keep, st)` builds the reply for a framework's own
  `CLOSED` or `DONE` call, on which `later` and `wait_on` find no room, in place of a
  copy of the stream with its timer set to `http::OVER` by hand. On such a copy of a
  live exchange's stream, a `wait_on` gave back the exchange's own timer, sockets, and
  reply address.

Changed:

- Two of v0.8.13's notes, narrowed. On `http::serve_epoll`, a `WAKE`, `REPLY`, or
  `TIMEOUT` is lost only while the socket hasn't taken a file handed to the loop with
  `send_file`, or the bytes queued before it; buffered output alone keeps the event. A
  chunked body past `Config.max_body` that fits the read buffer gets 413 only once it
  has all arrived, up to the buffer's 16 KiB less the head, or `Config.max_head` less
  the head if that's larger; a `Content-Length` past it gets 413 from the head alone.

## v0.8.13 (2026-12-21)

A wait's reply gets an address of its own with `later_reply`, and `wait_on` waits again
without moving its limit; `later` says in the call whether the exchange waits. Removing
`http::NO_ROOM` and `Stream.rearm` is a breaking API change despite the patch number: a
handler that checked `NO_ROOM` checks `out.stream.waiting` after `later` instead.
Goose `v2026.6`, goose-hash `v0.0.8`, goose-tls `v0.0.10`, and goose-compress `v0.1.7`,
as in v0.8.12.

Added:

- `http::later_reply(out, ms)` is `later` with an address of the wait's own, for a
  job's reply: mail to it calls the handler with `REPLY`, a new event kind, and mail to
  the exchange's address still comes as `WAKE`, so a stream that has given its address
  to a publisher can ask a lane and tell the two apart. The address goes stale at
  `TIMEOUT` and at the end of the wait, and a reply queued for an earlier wait is
  dropped, so a late reply returns `STALE` rather than reach the next wait.
- `http::wait_on(out)` waits again until the limit the wait was booked with, to the
  microsecond, so a handler woken by mail that wasn't what it waited for, as a
  publisher's wake during a reply wait, waits on without moving its limit. Past the
  limit, before its `TIMEOUT` comes, it finds no room and the exchange doesn't wait, so
  a handler checks `out.stream.waiting` after it and answers as at `TIMEOUT`:
  `if !out.stream.waiting { out.respond(504, ...); }`. One that doesn't gets 500 for a
  request whose body has ended and whose response hasn't begun. The wait ends there as
  any does, in the call: its timer and `later_reply`'s address go back, and on
  `http::serve`'s ring, a socket that `wait_socket` armed for it is disarmed, before a
  wait the handler starts next.

Changed:

- `later` books its timer in the call. With no room to wait, waiting off,
  `Config.max_waiting` taken, or on HTTP/3, the exchange doesn't wait:
  `out.stream.waiting` is false after the call, and the address returned takes no
  message, so a handler answers 503 before it sends its job. `TIMEOUT` with the tag
  `http::NO_ROOM` no longer comes, and `NO_ROOM` is gone: a handler that checked it
  checks `out.stream.waiting` after `later` instead. A handler that waited again at
  that `TIMEOUT` was called again on every pass; one that ignores the refusal now
  answers nothing and gets 500, or, at `MORE`, closes.
- `later` at `CLOSED` or `DONE` finds no room, since nothing would end that wait:
  `out.stream.waiting` is false after it.
- `wait_socket` returns `EAGAIN` when there's no room to wait, and one that fails
  leaves a wait the exchange already has as it was, its limit included, and an
  exchange that didn't wait with an address that takes no mail.
- A `later` while the exchange already waits, a second in one call or one at `BODY`,
  keeps what `hold_input` or `take_input` asked.
- A worker's box keeps two keys a slot, the exchange's and its reply's, so its live-key
  table takes twice the address space, committed as keys reach its pages.
  `Stream.rearm` is gone; `Stream` has `timer` and `reply`.
- Each connection slot and h2 stream slot counts its own exchange and reply keys, where
  the worker had one counter, so in a loop with a box an ended HTTP/1.x or h2
  exchange's address stays `STALE` until its
  slot has drawn 2^43 − 2^20 numbers counted from the address's own, the exchange's
  `later_reply` calls included, about 102 days at a million requests, streams, and
  replies a second in that one slot, whatever other slots do. Without a box, the key is
  the slot alone, and on HTTP/3 it is the worker's slot with the stream's index plus
  one, so the next exchange in the slot gets it at once; sends to those addresses
  return `STALE`. With the
  worker's counter, a connection opened just before the counter ran round could bring
  a key used seconds before back at its close. A worker keeps 8 bytes for each slot it
  has reached ([decision](docs/decision-history.md#each-slot-counts-its-own-exchange-and-reply-keys)).
- A loop stops with `EINVAL` for a `Config.max_conns` past 2^20 without a box, where
  two connections would share a key, as it does for 2^20 or more with one, whose
  worker address takes a slot too. That bound is HTTP/1.x's: near it, h2 has few stream
  slots or none, and refuses streams past them with `REFUSED_STREAM`, as before.
- A loop stops with `EINVAL` for a `Config.max_conns` below 1, which accepted no
  connection and said nothing.
- `docs/api.md` and the known issues say that a plain HTTP/1.x client that shuts its
  sending side gets no answer that waits (`later`, `wait_socket`) when the loop sees the
  shutdown before the answer is ready, as with Node and nginx; Go's `net/http` answers.
  The behavior is unchanged.
- The known issues say that on `http::serve_epoll` a `WAKE`, `REPLY`, or `TIMEOUT` that
  comes while a file handed to the loop (`send_file`), or the bytes before it, waits
  for the socket can be lost, and that such a file outlives `Config.write_ms` while its
  exchange waits. Both predate this release; `http::serve` keeps the event. The lost
  event's wait now goes back as at a return: its timer, and `later_reply`'s address.
  The exchange's own address is then `STALE` until the next `later`, and a `wait_on` at
  the following `MORE` finds no wait to renew: a handler starts a fresh `later` or
  `later_reply` there.

Fixed:

- `http::serve_epoll` closes an upgraded publisher, one that sends again at each
  `DRAINED`, whose client shuts its side and keeps reading, and the handler gets
  `CLOSED`, as `http::serve` does for a publisher that reads its client. It went on
  sending for as long as the client read: the loop sent and granted the next credit
  without reading the socket, so it never saw the shutdown. On both loops, an upgraded
  exchange whose wait holds a full input buffer (`hold_input`) still keeps going after
  its client shuts its side, until its wait ends or the client stops reading: the loop
  reads to the end only after the held bytes, which come as `BODY` once the hold ends
  ([known issues](docs/known-issues.md)).
- On `http::serve_epoll`, an event left in a batch for a connection that closed in the
  same batch no longer reaches the connection accepted into its slot, which could take
  the old one's shutdown for its own.
- A wait keeps no handle to its timer once the timer has fired or gone back, as at
  `TIMEOUT`, on a connection that closes while it waits, or once the exchange ends. A
  handle kept could, after 2^32 − 1 more uses of its timer's cell, cancel another
  exchange's timer, which then never got `TIMEOUT`.
- On HTTP/1.1, a chunked body past `Config.max_body` gets 413 when it fits the read
  buffer, as a `Content-Length` past it does, and as a longer one does while the
  handler hasn't answered: one whose handler answers before the body ends is drained
  up to `Config.max_drain` instead, and one whose response has begun closes without
  413. It reached the handler whole when `max_body` was below the read buffer, at least
  16 KB.

## v0.8.12 (2026-12-20)

`http::serve`'s ring closes a connection as soon as its last response goes, and finds a
wait's sockets without a scan of every wait; `http::hangup` stops a wait on io_uring.
Goose `v2026.6`, goose-hash `v0.0.8`, goose-tls `v0.0.10`, and goose-compress `v0.1.7`,
as in v0.8.11.

Changed:

- On `http::serve`'s ring, io_uring or its emulation, a connection that closes after its
  response sends that last response inside the call and shuts down in the same pass, as
  `http::serve_epoll` does, rather than a pass later. The client then no longer holds
  the TIME_WAIT, so new connections a second with `Connection: close` roughly doubled
  on one worker: 26k to 51k on io_uring, 23k to 44k on the emulation. IOCP's ring and
  `Config.ring_direct` still wait for the send's completion.
- On `serve`'s ring, the sockets an exchange watches with `wait_socket` are found by its
  slot rather than by a scan of every record, so a wait no longer slows as more
  exchanges wait, or after a spike of them. Beside 10,000 waiting exchanges, one worker
  answers 146k requests a second rather than 71k on io_uring, and 113k rather than 42k
  on the emulation.

Fixed:

- On io_uring, `http::hangup` of a socket that an exchange still waits on stops
  watching it. The exchange could be woken by the closed socket, or by another socket
  that took its number, and the socket stayed open until the wait ended. The exchange
  now gets `TIMEOUT`, as on the other loops, and the socket closes once the kernel ends
  its poll, which the loop cancels at its next wait.

## v0.8.11 (2026-12-20)

A plain HTTP/1.x client that shuts its side after its requests gets its whole responses
from `http::serve`. Goose `v2026.6`, goose-tls `v0.0.10`, and goose-compress `v0.1.7`,
as in v0.8.10; goose-hash `v0.0.8`.

Changed:

- goose-hash `v0.0.8`, from `v0.0.6`, which `http.websocket` and `http.wsclient` declare:
  a program that imports either declares the same tag. It adds scrypt and wipes HMAC's
  and PBKDF2's secrets, which goose-http doesn't use, and links one more C file,
  `shim/wipe.c`. SHA-1, the handshake's, is unchanged.

Fixed:

- `http::serve` sends the whole responses to a plain HTTP/1.x client that shuts its side
  after its requests, as OpenBSD's `nc -N` and some proxies do, and then closes. It
  closed at once, dropping what the ring hadn't sent: every response on the emulated
  ring, as on macOS, and on io_uring the part of a large one that the socket didn't take
  at once. `http::serve_epoll` sent them already. This covers whole responses and begun
  ones the loop asks for at `MORE`. A response that waits (`later`, `wait_socket`), an
  upgraded connection, a request body still to come, TLS, and h2c still take the
  shutdown as the client gone, and the handler gets `CLOSED`, as before. A client that
  shuts its side and then doesn't read is closed after `write_ms`.

## v0.8.10 (2026-12-20)

What a reverse proxy on the worker's loop needs: a response reader, waits that take or
hold the client's bytes, name lookup for `connect_start`, and a response cut short. A
`return` in a handler block no longer compiles; it stopped a worker. Goose `v2026.6`,
goose-hash `v0.0.6`, goose-tls `v0.0.10`, and goose-compress `v0.1.7`, as in v0.8.9.

Added:

- `http.response`, an optional module: `http::ResponseReader` reads an upstream's
  HTTP/1.1 response from the bytes a program received, part by part
  ([reading a response](docs/api.md#reading-a-response)).
- `http::take_input` keeps a request's body coming while its exchange waits, and
  `http::hold_input` holds an upgraded client's bytes back during a wait.
- `http::cut` ends a begun response as failed, so the client sees it cut short: HTTP/1.1
  closes the connection, and HTTP/2 and HTTP/3 reset the stream.
- `http::resolve` returns a name's addresses for `connect_start`. At most 64 lookups with
  a time limit run at once in a process, those of `http::connect` included; another fails
  with `EAGAIN`.
- `http::wait_socket` works on the emulated ring, so `http::serve` takes it on macOS and
  on Linux where io_uring is blocked.

Changed:

- A `return` in the block given to `http::serve`, `http::serve_epoll`, or `http::lane`
  doesn't compile. It returned from the function around the call, which ended the
  worker's loop, or the lane's, without closing anything: clients already connected
  waited for good. A program with one should put the handler in a named function, which
  may return early
  ([decision](docs/decision-history.md#a-block-that-returns-out-of-a-loop-doesnt-compile)).

Fixed:

- An upgrade answered after a wait, as a proxy answers once its upstream has, gets the
  client's bytes as `BODY`. They never came.
- `http::serve` closes a connection whose response ends short, or with nothing left to
  send, at a `WAKE`. It stayed open, and the client waited for the rest.

## v0.8.9 (2026-12-19)

Fixes from a security audit. HTTP/2 and HTTP/3 refuse malformed heads that HTTP/1.1
refused already, HTTP/2 closes clients that stop reading and those that flood with
resets, and large responses on io_uring reach slow readers whole. A program that serves
h2, h2c, or HTTP/3 should upgrade. Goose `v2026.6`, goose-hash `v0.0.6`, goose-tls
`v0.0.10`, and goose-compress `v0.1.7`, as in v0.8.8.

Changed:

- `http::file_path` returns false for a name with an escaped `/` or an empty segment other
  than the last, and `http::is_safe_path` for a path with such a segment, one that
  starts with `/` included. A URL such as `/static//app.js`, which got the file, gets 404
  from a program that answers so for a refused name
  ([files](docs/api.md#files)).
- A response paused with `later` has `Config.write_ms` for its client to take some of what
  was sent, as any other has. A WebSocket that waits with output its client doesn't take
  closes at `write_ms` too
  ([decision](docs/decision-history.md#a-wait-doesnt-keep-a-client-that-takes-nothing)).

Fixed:

- `http::serve` on Linux and macOS keeps an HTTP/1.1 client that goes on reading a large
  response handed over in one piece. It closed one that took longer than
  `Config.write_ms` to read what the socket's buffer didn't take at first, however
  steadily it read. A client so slow that the socket takes nothing more within `write_ms`
  is still closed, as on `serve_epoll`
  ([decision](docs/decision-history.md#a-wait-doesnt-keep-a-client-that-takes-nothing)).
- HTTP/2 closes a client that stops reading a response paused with `later`, after
  `Config.idle_ms`, on both loops, over h2c and TLS. With large flow-control windows such
  a client kept its connection, whose unsent output grew for as long as the handler wrote.
  Any program that pauses responses (`later`), such as for Server-Sent Events, and serves
  h2 or h2c should upgrade. PINGs no longer keep a connection whose output its client
  doesn't take, though a stream waits. A client that goes on reading, however far behind,
  is kept while its socket takes some of the response within `idle_ms`
  ([decision](docs/decision-history.md#an-h2-response-has-idle_ms-for-the-socket-to-take-some-of-it)).
- `http::serve` closes a TLS connection whose client sends close_notify while its exchange
  waits with `later`, after `Config.linger_ms`. It stayed for as long as the client kept
  the TCP connection open. `http::serve_epoll` already closed it.
- HTTP/2 and HTTP/3 refuse three kinds of request that HTTP/1.1 would, which every release
  up to v0.8.8 that serves them accepts. Each resets its stream, with `PROTOCOL_ERROR`
  or `H3_MESSAGE_ERROR`, and the handler isn't called for it:
  - A field name that isn't a token, in a head or in trailers. A name such as
    `transfer-encoding(x` reached the handler as `transfer-encoding`, with a value that
    started `x: `, and so got past the checks on that name; `host(x` and
    `content-length(x` did the same.
  - A `content-length` above 0 on a request that ends with its head. The handler got an
    empty body beside a field that promised one, which misleads a server it forwards the
    field to.
  - A control byte other than tab in a field value, such as an escape character. The RFCs
    require refusing only NUL, CR, and LF, which were refused before.
- HTTP/2 and HTTP/3 answer a well-formed `CONNECT` with 501, and the handler isn't called
  for it. It was called, with `host:port` as the target. A malformed one still resets its
  stream, and HTTP/1.1 still answers 400
  ([decision](docs/decision-history.md#h2-and-http3-answer-connect-with-501)).
- A handler gets `CLOSED` when an HTTP/2 request's body ends short of its
  `content-length`, which resets the stream as before.
- Every `RST_STREAM` an HTTP/2 client sends spends its connection's budget for resets, also
  for a stream already answered or closed. A client that sent each request with its reset
  and read nothing had each answer queued with no limit, and a box could run out of
  memory: HttpArena's rapid-reset reached 2.2 GiB in its 4 GiB box, and now at most
  133 MiB. Past the budget the connection ends with `ENHANCE_YOUR_CALM`, as a
  burst of other resets does.
- An HTTP/2 HEADERS frame that depends on itself still resets its stream with
  `PROTOCOL_ERROR`, but its field block is decoded first. It was skipped, which left the
  HPACK table out of step with the client's, so a later request on the connection could
  get another's field values or end the connection.
- HTTP/3 takes a request's trailers when the stream's end comes in a later packet or after
  an unknown frame. It reset the stream with `H3_MESSAGE_ERROR`. DATA or HEADERS after the
  trailers now closes the connection with `H3_FRAME_UNEXPECTED`.
- A request head longer than `Config.max_head` gets 431 on HTTP/1.1 also when it arrives
  in one read. The server's 16 KiB read buffer let one through.
- The HTTP client refuses a method that isn't a token, with call `method`, and a media
  type given to `http::body` that holds a control byte, with call `header`. A CR and LF in
  either could add header fields to the request.
- A second `http::body` or `http::json` after a body with an empty media type fails with
  call `body`, rather than joining the two.
- A program can import both `http.h3` and `http.client`. It didn't compile: the client's
  `get` hid the dictionary's, which HTTP/3 looks its connections up with.

## v0.8.8 (2026-12-18)

gzip and deflate at level 1 again, and the io_uring loop's buffers kept from running dry
at many connections a worker. Goose `v2026.6`, goose-hash `v0.0.6`, goose-tls
`v0.0.10`, and goose-compress `v0.1.7`, as in v0.8.7.

Changed:

- `http::Compression`'s `level` for gzip and deflate is 1 again, as before v0.8.5.
  HttpArena's board run of v0.8.6 showed json-comp 6 to 7 percent slower than at level
  1, which the smaller bodies' credit leaves at about 1.6 percent lost. A program that
  wants level 2 sets it
  ([decision](docs/decision-history.md#gzip-level-2-by-default)).

Fixed:

- On Linux 6.10 and later, the io_uring loop's extra enters for the kernel's deferred
  work stop once the ring holds as many completions as it has provided buffers. Since
  v0.7.0, at 256 connections a worker, a receive found the buffers used up about once a
  message, failed with `ENOBUFS`, and waited to be posted again: echo-ws, 256
  connections a worker, went from 3.0 completions a message to 2.0, as before v0.7.0.
  The board's echo-ws at 16,384 connections had fallen 7 to 8 percent since v0.7.0
  ([decision](docs/decision-history.md#a-wait-runs-the-kernels-deferred-work-past-its-cap)).

## v0.8.7 (2026-12-18)

Small receive buffers under a memory budget, and a low-water mark on WebSockets. Goose
`v2026.6`, goose-hash `v0.0.6`, goose-tls `v0.0.10`, and goose-compress `v0.1.7`, as in
v0.8.6.

Changed:

- Under a memory budget, each Linux TCP listener, TLS ones included, gets a 32 KiB
  `SO_RCVBUF`, which accepted sockets inherit: 64 KiB as the kernel counts it, and no
  receive autotuning. Connections that wait for the loop to read them no longer fill a
  container with receive queues. The cost: a 1 MB upload over loopback was 15% slower,
  and one upload over an 80 ms path tops out at about 0.4 to 0.8 MB/s, an estimate from
  window over RTT. `/echo` with 20 KB bodies kept its rate. With no budget, `-1`
  included, receive buffers autotune as before; HTTP/3 is unchanged
  ([decision](docs/decision-history.md#blocked-writers-are-charged-to-a-per-worker-memory-budget)).
- A WebSocket's connection gets a 16 KiB `TCP_NOTSENT_LOWAT` when it upgrades, on both
  loops, so a client that doesn't read leaves its frames in the loop's queued output,
  which the budget charges, rather than megabytes in the kernel. A direct descriptor
  keeps the default.

HttpArena's resilience suite, Plod's entry in a 4 GiB box at 32,768 connections, one run
on Enkidu with 20 s attacks: all 43 survive, and every peak is at most 2,005 MiB, where
the board's run of v0.8.6 had two OOM kills and a 4,086 MiB peak.

## v0.8.6 (2026-12-18)

A memory budget for connections whose clients don't read. Goose `v2026.6`, goose-hash
`v0.0.6`, goose-tls `v0.0.10`, and goose-compress `v0.1.7`, as in v0.8.5.

Added:

- `Config.memory_budget`: what connections waiting on clients that don't take their
  responses may hold, for the kernel's send and receive buffers that autotuning grows
  to megabytes. 0, the default, is the smallest finite cgroup v2 `memory.max` on the
  process's path, such as a container's limit, and no budget without one; a positive
  value is that many bytes, or that limit if smaller; -1 is no budget. Each worker's
  share is three quarters of it, less what the process holds at the start, over the
  workers. A connection is charged 3 MiB while its queued dynamic output, TLS
  ciphertext and so a file over TLS included, has reached `Config.max_queued` on
  `serve`, or while `serve_epoll` waits to write buffered bytes. A file the loop sends
  itself isn't charged: it waits in the file. When a share is full, the connection that
  has held its charge longest is reset, which frees its socket's queues at once. A
  positive budget too small for one charge stops the loop at its start; a cgroup
  limit that small means no budget, with a line on stderr. With `Config.ring_direct`,
  the shed is an ordinary close, and a file's wait, which gets no low-water mark, can
  hold a whole send buffer uncharged. HttpArena's resilience suite, Plod's entry in a
  4 GiB box at 32,768 connections: all 43 attacks survive, where 14 were OOM-killed on
  the board's last run, with the rate unchanged on `/baseline11`, `/echo`, and a
  300 KiB file
  ([decision](docs/decision-history.md#blocked-writers-are-charged-to-a-per-worker-memory-budget)).

## v0.8.5 (2026-12-18)

No `Server` field by default, h2 passes by worker count, gzip at level 2, a 16 KiB read
buffer, and a file held back from a client that doesn't read. Goose `v2026.6`,
goose-hash `v0.0.6`, goose-tls `v0.0.10`, and goose-compress `v0.1.7`, as in v0.8.4.

Breaking:

- Responses carry no `Server` field unless the program names one: `Config.server` is
  empty by default, where it was `goose`. RFC 9110 makes the field optional, and it
  cost every HTTP/1.1 response 15 bytes. To migrate, a program whose clients require
  the field, as TechEmpower's verifier does, names it:
  `http::Config { server: "goose", .. }`
  ([decision](docs/decision-history.md#no-server-field-by-default)).

Changed:

- `Config.h2_pass` 0, the default, is 2 MiB over the workers, from 64 KiB to 1 MiB in
  whole 64 KiB pieces: 1 MiB up to 2 workers, 256 KiB at 8, and 64 KiB from 32. Each
  pass of a burst but the last goes with `MSG_MORE`, and inside `ur_send` at any size,
  so the ring copies only what the socket doesn't take. Plod's HttpArena entry,
  static-h2 at 8 and 16 workers: a quarter to a half fewer fills from DRAM and 2% more
  requests a second, with CPU a request within the runs' spread; unchanged at 1 and 2
  workers ([decision](docs/decision-history.md#an-h2-burst-is-sealed-in-pieces-and-sent-whole)).
- `http::Compression`'s `level` for gzip and deflate is 2, where it was 1; zstd's stays
  1. HttpArena's three json-comp bodies are 3 percent smaller, for 13 percent more time
  a compression call. A program that wants level 1 sets it
  ([decision](docs/decision-history.md#gzip-level-2-by-default)).
- A worker's read buffer is 16 KiB, or `Config.max_head` if that's larger, where it was
  `max_head`, which stays 8 KiB and still bounds a head. A request of 8 to 16 KB, such
  as a 10 KB upload, reaches the handler whole in `body` rather than in pieces. On
  HttpArena's 8gbit request, Plod's entry at 8 workers: 67.0 to 64.5 µs of CPU a
  request, for 8 KiB more a worker
  ([decision](docs/decision-history.md#a-workers-read-buffer-holds-16-kib-apart-from-max_head)).
- Before the loop sends a file itself, it sets the socket's `TCP_NOTSENT_LOWAT` to
  16 KiB. On Linux the kernel then takes about that much past what the client's window
  lets out, and the rest of the file waits in the file for a client that doesn't read,
  which `Config.write_ms` closes. Before, the kernel took each file whole, into a send
  buffer that loopback grows to about 2.5 MiB, and the connection counted as idle. On
  io_uring, a file's splice into a full socket waits on a poll of it, rather than hold
  one of io_uring's worker threads. HttpArena's slow-read, Plod's entry in a 4 GiB box:
  OOM-killed with v0.8.4, survived at about 2,000 MiB. macOS checks the mark only for
  writability, so it bounds nothing there, and Windows has no such option
  ([decision](docs/decision-history.md#a-file-the-loop-sends-waits-in-the-file-while-its-client-doesnt-read)).

Fixed:

- On io_uring, an inline send that the socket refuses, as when the client has reset,
  completes with its error, where the whole pass was copied into a send record for
  io_uring to fail again. With the smaller h2 passes, at 8 workers and 1,024
  connections, the peak was 76 to 108 MiB, and is 48 to 49 MiB.

## v0.8.4 (2026-12-17)

A refused connection's linger is bounded. Goose `v2026.6`, goose-hash `v0.0.6`,
goose-tls `v0.0.10`, and goose-compress `v0.1.7`, as in v0.8.3.

Changed:

- A refused connection drops at most 64 KiB while it lingers, and is reset past that,
  which frees its socket's queue. HttpArena's resilience attacks kept each lingering
  socket's receive buffer full, and at 32,768 connections in a 4 GiB box the socket
  memory charged to the box OOM-killed it. Plod's entry, with `tcp_mem` raised as on
  HttpArena's host: 42 of the 43 attacks pass, where 14 were OOM-killed there; the
  refused-connection attacks peak at 0.9 to 2.1 GiB, where they reached 3.2 to 3.5 GiB
  or were killed
  ([decision](docs/decision-history.md#a-refused-connection-drops-at-most-64-kib-before-its-reset)).

## v0.8.3 (2026-12-17)

Smaller io_uring rings. Goose `v2026.6`, goose-hash `v0.0.6`, goose-tls `v0.0.10`, and
goose-compress `v0.1.7`, as in v0.8.2.

Changed:

- `Config.ring_entries` is 512, where it was 1,024: a worker's io_uring rings take
  68 KiB of kernel memory instead of 132 KiB. Plod's HttpArena entry, 64 workers: 57 to
  51 MiB idle and about 6 MiB less at the static-h2 and async peaks, at the same rate
  ([decision](docs/decision-history.md#rings-of-512-entries)).

## v0.8.2 (2026-12-17)

Timed waits answered in smaller passes on the io_uring loop. Goose `v2026.6`,
goose-hash `v0.0.6`, goose-tls `v0.0.10`, and goose-compress `v0.1.7`, as in v0.8.1.

Changed:

- `serve`'s io_uring loop answers at most 64 due waits a pass, and the next pass
  doesn't block while more are due. At 1,000 connections a worker on `/delay/10`, a
  pass that answered every due wait sent them in one enter, the clients' next requests
  waited unread behind it, and the connections bunched into one wave a cycle while the
  worker idled between waves. With 4 workers and 4,000 connections the rate rose from
  242,000 to 368,000 requests a second and latency fell from 16.3 to 10.7 ms; with 8
  workers, and on `/baseline11`, it is unchanged
  ([decision](docs/decision-history.md#a-pass-answers-at-most-64-due-waits)).

Added:

- `http::expire_at_most(t, now, most)`: `expire` for at most `most` due timers.

## v0.8.1 (2026-12-17)

One inotify instance for a process's file cache. Goose `v2026.6`, goose-hash `v0.0.6`,
goose-tls `v0.0.10`, and goose-compress `v0.1.7`, as in v0.8.0.

Changed:

- `serve_cached`'s workers share one inotify instance for the process, where each
  worker opened one. `fs.inotify.max_user_instances` is 128 a user by default, so 64
  workers, or two such servers, could run out, and each worker without one ran a `stat`
  on its files at every request. With the limit at 40 and 64 workers, 0.84 `statx`
  calls a static-h2 request became 0.002, and at the default limit the rate and the
  CPU a request are the same. Where the watch can't be set up for such a limit, the
  process now says so once on stderr.

## v0.8.0 (2026-12-17)

Less memory a worker, fewer copies and less memory traffic on h2 over TLS, and one
copy of a cached file for the process. Goose `v2026.6`, goose-hash `v0.0.6`, goose-tls
`v0.0.10`, and goose-compress `v0.1.7`.

Added:

- `Config.h2_pass`, how much an h2 connection on `serve` seals before it sends: 1 MiB
  by default (below).

Changed:

- goose-compress `v0.1.7`, whose level 1, the default for compressed responses, is 6
  to 10 percent faster and 2.5 to 3.8 percent smaller on 4 to 8 KB JSON bodies.

- The io_uring loop has goose-tls encrypt a TLS connection's responses straight into the
  buffer it sends (`tls::seal`), rather than into goose-tls's queue and then copy them
  out, with goose-tls `v0.0.10`. On HttpArena's static-h2 over TLS: 4.1% fewer user
  instructions a request and 9% fewer user cycles, with the kernel's share and the
  memory unchanged.
- `Config.ring_entries` is 1,024, where it was 4,096: a worker's io_uring rings take
  132 KiB of kernel memory instead of 516 KiB. Plod's HttpArena entry, 64 workers: 178
  to 141 MiB idle, with the same rate on static-h2 and async.
- `serve_cached` keeps one copy of each version of a file for the process, which each
  worker's cache holds, where each worker read in a copy of its own. A request copies
  the bytes from it with no lock and no atomic count. Plod's HttpArena entry, 64
  workers, static-h2: 233 to 243 MiB at the peak becomes 213 to 223 MiB, at the same
  rate ([decision](docs/decision-history.md#a-program-can-keep-small-files-in-a-workers-cache-that-follows-the-disk)).
- On `serve`, an h2 connection over TLS seals its frames 64 KiB at a time, and sends
  them once `Config.h2_pass`, 1 MiB, is sealed or the burst is answered, where it wrote
  a whole burst of streams into the write buffer and then sealed it into a second
  buffer as large. The loop goes on with the burst while the socket takes each send
  whole. Plod's HttpArena entry, static-h2 at 64 workers on 8 CPUs: 8% less CPU a
  request, 26% less memory traffic, and 259-262 to 221-227 MiB at the peak; the same
  CPU a request at 1 and 8 workers ([decision](docs/decision-history.md#an-h2-burst-is-sealed-in-pieces-and-sent-whole)).

Fixed:

- An HTTP/3 client may first send 1 MiB on a stream and 2 MiB on a connection, where
  v0.7.0 allowed 128 KiB and 256 KiB. On a connection already in use, an upload past
  128 KiB waited a round trip for each growth of its window: 900 KB took 336 ms instead
  of 159 ms at a 100 ms round trip. A connection still grows to 16 MiB only as its client
  sends ([decision](docs/decision-history.md#http3s-receive-windows-grow-with-what-the-client-sent)).
- The HTTP client no longer looks up `Content-Length` and `Transfer-Encoding` again
  after each response, which v0.7.0 added: 18% more instructions a request.
  `read_response` returns `READ_AT_CLOSE` for a response with both.
- A worker holds about 1 MiB less from its start. HTTP/3's send queue, its memos, and
  the buffer that files are read into in pieces, 495 KiB of fixed globals, grow on
  first use, and the datagram buffer at the first datagram. Every worker had two
  copies of each global committed whether or not it used it
  ([finding](docs/goose-findings.md#a-worker-holds-its-globals-twice-and-its-spawner-keeps-a-third-copy)).
  Plod's HttpArena entry, 64 workers: 178 to 110 MiB idle, 332 to 267 MiB serving
  static-h2, and 396 to 323 MiB serving async's 32,000 connections.

## v0.7.0 (2026-12-16)

Faster io_uring under many connections a worker, client and HTTP/2 and HTTP/3 fixes.
Goose `v2026.6`, goose-hash `v0.0.6`, goose-tls `v0.0.9`, and goose-compress `v0.1.6`.

Breaking:

- `http::client` and `http::forwarded_client` read only the field that the program says
  its proxy writes, `X-Forwarded-For` by default, where they read `Forwarded` whenever a
  request had one. To migrate, a program behind a proxy that writes `Forwarded` passes
  it: `http::client(req, out, trusted, "Forwarded")`. Without that, it now gets the
  proxy's address. A program behind a proxy that writes `X-Forwarded-For` changes
  nothing ([decision](docs/decision-history.md#the-program-names-the-field-its-proxy-writes)).

Fixed:

- The HTTP client bounds all it reads of a response: the 1xx responses before the final
  one to 8 KB together, and a chunk's line or the trailers to 8 KB past
  `Session.max_body`. They had no limit.
- The HTTP and WebSocket clients refuse a URL with any control byte, where they refused
  only CR, LF, and tab, and the HTTP client doesn't reuse a connection whose response
  had both `Content-Length` and `Transfer-Encoding`.
- h2 and HTTP/3 reset a request whose `host` differs from its `:authority`, other than
  in case, or that has more than one `host`, as RFC 9113 and RFC 9114 have it. The
  handler got the `host`.
- A stream that an h2 client's error makes the server reset before its answer spends the
  budget that the client's own RST_STREAM does, 512 at once and 32 a second, past which
  the connection ends with ENHANCE_YOUR_CALM.
- An HTTP/3 client may first send 128 KiB on a stream and 256 KiB on a connection, and
  more as its bytes are taken, up to the 1 MiB and 16 MiB it was allowed from the start,
  so the memory a connection holds follows what its client has sent
  ([decision](docs/decision-history.md#http3s-receive-windows-grow-with-what-the-client-sent)).
- An HTTP/3 connection gets its credit back for the bytes of requests that were stopped
  or reset. A connection whose whole window went to such requests stalled.
- On Linux 6.10 and later, the io_uring loop no longer leaves requests unread while
  its kernel work waits past the 20 items an enter runs: about 500 connections a
  worker, below saturation, went from 241,000 to 347,000 requests a second
  ([decision](docs/decision-history.md#a-wait-runs-the-kernels-deferred-work-past-its-cap)).

## v0.6.7 (2026-12-14)

Less memory per worker where Linux's transparent huge pages are `always`. Goose
`v2026.6`, goose-hash `v0.0.6`, goose-tls `v0.0.9`, and goose-compress `v0.1.6`. No
breaking changes.

Changed:

- A worker's mailbox keeps transparent huge pages out of its key table, 8 MB sized for
  `max_conns` of 65,536, of which only the pages of the keys in use should count. With
  huge pages `always`, the first key took 2 MB, and h2 streams' keys 2 MB more each in
  another part of the table. In Plod's HttpArena entry with 64 workers, idle memory
  falls from about 150 MB to 70 MB, and its peak at 4,096 h2c connections from 129 to
  175 MB to 101 to 104 MB, what it holds with huge pages at `madvise`, with requests a
  second within the runs' spread. Under `madvise` nothing changes.

## v0.6.6 (2026-12-13)

Less memory per h2 connection, and more kept heads for static files. Goose `v2026.6`,
goose-hash `v0.0.6`, goose-tls `v0.0.9`, and goose-compress `v0.1.6`. No breaking
changes.

Changed:

- An h2 connection keeps up to 24 response heads of up to 320 bytes to replay, where it
  kept 8 of up to 256, so a file's head, with its ETag and Last-Modified, fits, and so
  do 20 files taken in turn. On HttpArena's static-h2 profile, 6.2% more requests a
  second and 8.9% fewer user instructions a request.
- The heads and requests an h2 connection keeps before the last take a run of the
  worker's pool, which grows as the connection keeps more and goes back as it closes,
  where fixed arrays held room for all of them. A change in the HPACK table restarts
  the run, so the `Date` that changes each second doesn't walk it to its cap.
- Each HPACK table keeps its entries in a run of its thread's pool, which starts at 8
  entries and 256 bytes and doubles as the table needs, up to 128 entries and 8 KB,
  where each table held 8 KB whatever it held.
- Together, against the 24 heads in fixed arrays, an idle h2c connection takes 3.7 KB
  where it took 31.3 KB, and an idle h2 connection 6.8 KB where it took 34.4 KB. In
  Plod's HttpArena entry with 4 workers at 4,096 connections, baseline-h2c's memory
  falls from about 144 MB to 32 MB and json-h2c's to 53 MB, with requests a second
  within the runs' spread.

## v0.6.5 (2026-12-12)

Cheaper HTTP/3 requests. Goose `v2026.6`, goose-hash `v0.0.6`, goose-tls `v0.0.9`, and
goose-compress `v0.1.6`. No breaking changes.

Changed:

- goose-tls `v0.0.9`, from `v0.0.8`, for `tls::quic_seal_all`. A program that imports
  `http.tls`, `http.h3`, `http.client`, or `http.wsclient` declares it in its root file.
- Each worker remembers the last HTTP/3 request field section of up to 256 bytes that it
  accepted, and a request whose section has the same bytes reuses what was found in it,
  without QPACK's decoding and the field checks, as HTTP/1.1's field blocks do.
- HTTP/3 visits only the streams of a connection that have work, where it visited every
  open stream; a new request's stream is found without a scan, and a stream closes in
  place.
- A flush's QUIC packets are sealed in one `tls::quic_seal_all` call before any is sent,
  where each packet was sealed as it was built.
- Together, on HttpArena's baseline-h3 profile, 29% fewer user instructions a request and
  7% more requests a second; on static-h3, 12% fewer user cycles a request and 6% more
  requests a second.
- `docs/api.md` documents `http::file_pass`, which a program that calls `serve_cached`
  without a loop calls between requests so the next one sees a changed file.

## v0.6.4 (2026-12-12)

Cheaper h2 trailers, and `serve_cached`'s inotify watch read once a loop pass. Goose
`v2026.6`, goose-hash `v0.0.6`, goose-tls `v0.0.8`, and goose-compress `v0.1.6`. No
breaking changes.

Changed:

- h2 trailers that repeat, such as gRPC's `grpc-status: 0`, replay their kept HPACK block
  as response heads do, where they were parsed and encoded for every response. On
  HttpArena's unary-grpc and unary-grpc-tls profiles, 4-5% more requests a second.
- On Linux, the loop reads `http::serve_cached`'s inotify watch once a pass, after its
  wait, where each request read it. A request received before the wait returned is
  answered with any change made before it was sent, as before; one read later in the
  same pass can be answered from the last stat, and the next pass carries the change.
  On HttpArena's static-h3 profile, syscalls fall from 1.07 a request to 0.07 and the
  rate rises 3.8%; static-h2 and static-tls rise 3-8%.

## v0.6.3 (2026-12-11)

A faster router, and an inotify watch for `serve_cached` on Linux. Goose `v2026.6`,
goose-hash `v0.0.6`, goose-tls `v0.0.8`, and goose-compress `v0.1.6`. No breaking
changes.

Changed:

- The router compares a route's literal segment as it reads the path, and stops at the
  first byte that differs, where it scanned the path's segment for every route it tried.
  What a route matches is unchanged. On HttpArena's unary-grpc profile it cut 26% of the
  server's cycles a request and added 30% to its rate.
- On Linux, `http::serve_cached` watches its files and their directories with inotify,
  and a request stats again only after a change, in place of two stats a request. The
  worker stats each request as before where it can't watch: a path through a symbolic
  link, a filesystem whose changes the kernel may not report (NFS, CIFS, 9P, FUSE,
  virtiofs, and WSL's `/mnt/c`), or watches that ran out. On HttpArena's static-h2
  profile it added 19% to the rate. macOS and Windows stat as before.
- The stats ask `statx` for `AT_STATX_FORCE_SYNC`, so that on NFS or CIFS they go to the
  server rather than answer from attributes the client cached.
- The h3 send queue holds 256 datagrams, from 64, so a flush isn't split in the middle of a
  GSO run: 10% fewer kernel instructions a request.

Fixed:

- A worker closes its inotify instance when its loop returns, so a program that stops
  its loops with `http::stop()` and runs them again no longer keeps one instance a
  worker for each run.

## v0.6.2 (2026-12-11)

Newer goose-hash and goose-compress. Goose `v2026.6`, goose-hash `v0.0.6`, goose-tls
`v0.0.8`, and goose-compress `v0.1.6`. No breaking changes.

Changed:

- goose-hash `v0.0.6`, from `v0.0.5`, and goose-compress `v0.1.6`, from `v0.1.5`: its
  level 1 matches greedily, so a body compressed at level 1 may differ in size by a few
  bytes.

## v0.6.1 (2026-12-11)

h2 and HTTP/3 trailers, h2c on HTTP/1.1 ports, and `later` waits to the microsecond.
Goose `v2026.6`, goose-hash `v0.0.5`, goose-tls `v0.0.8`, and goose-compress `v0.1.5`.
No breaking changes.

Added:

- `http::end(out, trailers)` sends the trailers on h2 and HTTP/3, as a HEADERS frame
  after the body's DATA that ends the stream, as gRPC's `grpc-status` needs. They
  were dropped there.
- A plaintext HTTP/1.1 port serves h2c with prior knowledge too: a connection that
  opens with HTTP/2's preface is served over h2, so one port serves both, as
  HttpArena's gRPC profile needs ([api](docs/api.md#several-ports-and-h2c)).

Changed:

- goose-tls `v0.0.8`, from `v0.0.7`: a QUIC call on a connection whose `quic_accept`
  failed fails rather than crashes, and a QUIC key update that fails drops both keys.
- h2 copies a request body held while it gathers, or while its exchange waits, with
  `memmove`: a 4,000-byte h2c upload costs 47% fewer instructions.
- Each worker remembers the last HTTP/1.1 field block of up to 256 bytes that `parse`
  accepted, and a request whose block has the same bytes reuses what was found in it:
  a keep-alive `/plaintext` request costs 28% fewer instructions, a pipelined one 47%.
- `http::serve_cached` keeps files of up to 128 KB over TLS, h2, and HTTP/3, where it
  kept 64 KB: on HttpArena's static files, h2 answers 15% more requests a second, and
  HTTP/1.1 over TLS 6% more. Plain HTTP/1.1 keeps 64 KB, past which the loop sends a
  file without a copy.
- `http::serve_cached` doesn't look again for a `.br`, `.zst`, or `.gz` copy found
  missing until its original changes, which saves a stat or two a request for files
  without copies: h2 answers 2% more requests a second on HttpArena's static files.
- A `later` wait's timer counts microseconds, and the io_uring loop waits for the next
  one to the microsecond, where both counted whole milliseconds and many waits ended
  together, late: on `/delay/10` at 2,000 connections, io_uring answers at a mean of
  11.0 ms against 14.9 ms, and 36% more requests a second; HttpArena's async profile
  serves 38% more ([decisions](docs/decision-history.md#timers-fall-due-by-the-precise-monotonic-clock)).

Fixed:

- A `later` wait never ends before its time on Linux and macOS: its timer counts from
  when the handler returns. It counted from the loop pass's start,
  so on a busy worker most waits ended up to a millisecond early
  ([decisions](docs/decision-history.md#timers-fall-due-by-the-precise-monotonic-clock)).
- A QUIC packet without frames closes the connection with `PROTOCOL_VIOLATION`. It was
  taken as an empty packet.
- QUIC's STOP_SENDING or MAX_STREAM_DATA for a stream the server hasn't opened closes
  the connection with `STREAM_STATE_ERROR`, and STREAMS_BLOCKED past 2^60 with
  `FRAME_ENCODING_ERROR`. They were ignored.
- An HTTP/3 request with an `http` or `https` `:scheme` and neither `:authority` nor
  `Host` resets the stream with `H3_MESSAGE_ERROR`. It was served.
- A client's HTTP/3 SETTINGS frame that ends inside a setting closes the connection
  with `H3_FRAME_ERROR`, where it closed it with `H3_SETTINGS_ERROR`.
- A client's MAX_PUSH_ID that falls, or GOAWAY that rises, closes the HTTP/3
  connection with `H3_ID_ERROR`, and either frame with octets after its ID, or none,
  with `H3_FRAME_ERROR`. They were skipped.
- A client's QPACK encoder stream that sets a capacity past 30 closes the connection
  with `QPACK_ENCODER_STREAM_ERROR`. The capacity's integer was too large to read, and
  the stream waited for more.
- A client's QPACK decoder stream that sends an Insert Count Increment or a Section
  Acknowledgment closes the connection with `QPACK_DECODER_STREAM_ERROR`: the server
  inserts nothing to acknowledge. They were skipped.
- A client's control or QPACK stream that ends inside a frame or instruction closes the
  connection with `H3_CLOSED_CRITICAL_STREAM`. The connection stayed open.
- A client's HTTP/3 SETTINGS frame that carries a setting twice closes the connection
  with `H3_SETTINGS_ERROR`. It was accepted.
- An HTTP/2 request with an `http` or `https` `:scheme` and neither `:authority` nor
  `Host` resets the stream with `PROTOCOL_ERROR`, as on HTTP/3. It was served.

## v0.6.0 (2026-12-10)

Gathered bodies promised their bytes as they arrive, and HTTP/3's STOP_SENDING for a
request answered early. Goose `v2026.6`, goose-hash `v0.0.5`, goose-tls `v0.0.7`, and
goose-compress `v0.1.5`.

Breaking:

- `http::gather_head(g, req)` takes no `limit` and promises the head alone, and
  `http::gather_piece(g, data, limit)` takes the most bytes the run may hold and returns
  the status to answer, 200, 413, or 503, where it returned a bool. It promises the
  run's bytes as they arrive, and a framework that gathers with them answers 413 and
  503 as `http::gather` does. To migrate, a caller that promised its run up front with
  `gather_promise` passes that promise as `limit`, and checks the result against 200:
  413 is over `limit`, and 503 is the budget exhausted.

Fixed:

- `http::gather`, and a framework's run filled by `gather_piece`, are promised a body's
  bytes of the worker's gather budget as they arrive, at most twice what the run holds
  and never past its `limit`, where `gather_head` promised the whole Content-Length, or
  `limit` for a body without one, at the head. About 64 HTTP/1.1 connections that each
  announced 1 MiB and sent a byte every few seconds held a worker's 64 MiB, as did one
  h2 or HTTP/3 connection with 64 streams that each sent 8 KiB of 1 MiB, and every
  other body the worker gathered got 503 meanwhile. A piece the budget can't hold now
  gets 503 with `Retry-After: 1` then, and the connection closes
  ([decision](docs/decision-history.md#a-gathered-body-is-promised-its-bytes-as-they-arrive)).
- An HTTP/3 response that ends before its request does sends STOP_SENDING with
  `H3_NO_ERROR` for the rest of the request, as h2 resets such a stream with NO_ERROR,
  where it read the rest and dropped it.

## v0.5.23 (2026-12-10)

A fix for an h2 stream that freed its body twice, h2 and HTTP/3 connections and bodies
held only while they move, stricter h2 and HTTP/3 request checks, and HPACK block reuse.
Goose `v2026.6`, goose-hash `v0.0.5`, goose-tls `v0.0.7`, and goose-compress `v0.1.5`.
No breaking changes in the API; `write_ms` no longer applies to h2.

Changed:

- An h2 connection reuses the HPACK block of a response head with the same bytes as its
  last, and the decoding of a request block with the same bytes as its last, while the
  table is as that block left it. An h2c request on one connection takes half the
  instructions it did (task 014.01, "Reused blocks").
- TLS on the io_uring loop decrypts a receive into a buffer of its own and appends what
  it gets, where it grew the connection's input by 16 KB of zeros on every receive, and
  the ring loop copies received bytes by `memmove`.
- The epoll loop's held input and output, HTTP/1.1's unread bytes and gathered bodies,
  h2's request heads and queued DATA, and WebSocket fragments are copied by `memmove`,
  as HTTP/3's bytes are, since Goose's `copy_from` is a byte loop under gcc
  ([decision](docs/decision-history.md#c-where-goose-blocks-a-measured-cost-until-goose-has-a-way)). Chunked
  bodies stay on `copy_from`, so the parsers that `fuzz/build.sh` builds call no shim
  function and the fuzz build links.

Fixed:

- An h2 stream that closes gives back its runs in the spill pool once. Since h2c came in
  `v0.4.0`, closing worked on a copy of the stream, so a stream answered within its
  handler's call had its body's run freed twice. The pool could then hand a later
  stream's body the bytes of its request's fields, which corrupted that request: its
  handler saw them overwritten, and a field lookup could abort the server.
- A WebSocket holding part of a message is promised the bytes it holds of the gather
  budget, growing the promise as more arrive, up to `limit` and 131 bytes, where it was
  promised all of them at its first held byte. A connection that sent the first bytes of
  a frame head and then nothing took 64 KiB of its worker's 64 MiB until `idle_ms`, so
  about 1,000 of them made the worker's gathered bodies get 503. A message the budget
  can't hold now closes its connection with 1013 when its run must grow, which can be
  partway through it
  ([decisions](docs/decision-history.md#a-websocket-is-promised-its-bytes-while-it-holds-a-message)).
- An HTTP/3 connection whose handshake chose an ALPN protocol other than `h3`, as a
  context that also lists `h2` for TCP could, closes with `no_application_protocol`
  (0x178). It went on as HTTP/3.
- An HTTP/3 datagram with a packet that fails to seal isn't sent, and loss detection
  finds its packets lost. It went out as far as sealing had got, which could be the
  packet's plaintext.
- An HTTP/3 Initial packet in a datagram under 1,200 bytes is discarded for a
  connection that exists, as for a new one (RFC 9000, section 14.1). Its bytes counted
  toward the three times as many that the server may send before the client's address
  is validated.
- An HTTP/3 request's `content-length` is digits only, as HTTP/1.1's is. `+0` and `-0`
  were taken as 0.
- An HTTP/3 request's `:authority` and `Host` are checked as HTTP/1.1's `Host` is: a
  value with `@` or `/`, for example, resets the stream with `H3_MESSAGE_ERROR`.
- An HTTP/2 request's `content-length` is digits only, and its `:authority` and `Host`
  are checked as HTTP/1.1's `Host` is, as on HTTP/3. A malformed one resets the stream
  with `PROTOCOL_ERROR`; `+0` and `-0` were taken as 0, and any `Host` was taken.
- An HTTP/2 or HTTP/3 request body without a `content-length` is chunked, as
  HTTP/1.1's body of unknown length is, so `http::gather` gathers it up to its limit,
  and `http::whole` refuses one that doesn't come whole with 413. It was neither, with
  a length of 0, so `gather` answered 413 to any such body past about 8 KiB.
- An h2 connection closes `idle_ms` after its streams last moved, and an HTTP/3 one,
  with `H3_NO_ERROR`, 30 s after its request streams last moved. A PING a minute kept
  either open forever: a stalled upload's gathered body held the gather budget, so 64
  of them made every gathered body on the worker get 503, and a window of 0 kept
  responses queued. CONTINUATIONs don't move an h2 stream, and `write_ms` no longer
  applies to h2
  ([decisions](docs/decision-history.md#only-a-streams-progress-keeps-an-h2-or-h3-connection)).
- The docs give a `later` key's number about seven months at a million requests a
  second before it repeats in its slot, where they said years, and a Goose finding's
  expected behavior follows the spec: an untyped parameter given a fixed-size value is
  a copy. Known issues record that callgrind can't count a TLS request and cachegrind
  can, and `bench/httparena.sh` pins HttpArena at `58f6174`, which fetches zrk for arm64
  itself.

## v0.5.22 (2026-12-10)

A fix for a wait that finds no timer. Goose `v2026.6`, goose-hash `v0.0.5`, goose-tls
`v0.0.7`, and goose-compress `v0.1.5`. No breaking changes.

Fixed:

- An exchange that calls `later` when its worker has no timer free waits until the
  `TIMEOUT` it is then owed comes, later in the same pass, on every loop. It stopped
  waiting at once, so on h2 a response already begun could be offered `MORE` before its
  `TIMEOUT`.

## v0.5.21 (2026-12-10)

A move to Goose `v2026.6`, and WebSocket client masks and HTTP/3 connection IDs that
can't be predicted. Goose `v2026.6`, goose-hash `v0.0.5`, goose-tls `v0.0.7`, and
goose-compress `v0.1.5`. No breaking changes in the API; a program needs Goose
`v2026.5` or later.

Changed:

- The package and its dependencies build with Goose `v2026.6` without warnings:
  `copy_from` for `copy_into`, and each `extern fn` names its C symbol after the
  signature.

Fixed:

- `http.wsclient`'s opening key and frame masks come from the OS's random bytes, through
  the stdlib's `random_bytes`, as RFC 6455 §5.3 requires, where they came from std's
  `rng`, which is never for secrets. When the OS gives none, the call fails with call
  `random` and sends nothing, and a send leaves the connection open
  ([the client](docs/api.md#a-websocket-client)).
- HTTP/3's connection IDs come from the OS's random bytes, where a worker's `rng`, seeded
  once, let one CID predict the worker's later ones (RFC 9000 §5.1). When the OS gives
  none, the connection is refused.
- `http::deadline(ms)` saturates for a huge `ms`, where the sum overflowed to a negative
  value, which means no limit.

## v0.5.20 (2026-11-14)

Receives that find no buffer wait for one. Goose `v2026.3`, goose-hash `v0.0.4`,
goose-tls `v0.0.6`, and goose-compress `v0.1.4`. No breaking changes.

Changed:

- On io_uring, a receive that ends because its ring had no provided buffer free is
  queued again at the end of the pass, oldest first, only while its ring will have a
  buffer for it, where it was queued again at once and failed again while more
  connections had data than `Config.ring_buffers`. Past capacity with 64 buffers, Plod's
  $12 entry served 7% more requests a second at 6% less CPU a request; below capacity
  it is level ([decision](docs/decision-history.md#a-receive-that-found-no-buffer-waits-for-one)).
- A wait over several rings, with `Config.ring_direct`, reaps them starting at the next
  ring each call, so one ring's completions don't keep the others' waiting.

## v0.5.19 (2026-11-12)

Fewer wakes and more connections a worker on io_uring, and a WebSocket client. Goose
`v2026.3`, goose-hash `v0.0.4`, goose-tls `v0.0.6`, and goose-compress `v0.1.4`. No
breaking changes.

Added:

- `Config.ring_batch_us`: an io_uring wait that would block holds for more completions,
  up to this long, so a busy worker wakes once for many. 0 by default
  ([decision](docs/decision-history.md#a-wait-may-hold-for-more-completions-behind-configring_batch_us)).
- `Config.ring_direct`: io_uring connections as direct descriptors, past
  `RLIMIT_NOFILE`, in up to 16 rings a worker. Off by default
  ([decision](docs/decision-history.md#direct-descriptors-and-rings-past-the-first-behind-configring_direct)).
- A blocking WebSocket client on `http.client`'s session
  ([the client](docs/api.md#a-websocket-client)).

## v0.5.18 (2026-11-04)

A deadline for client requests. Goose `v2026.3`, goose-hash `v0.0.4`, goose-tls
`v0.0.6`, and goose-compress `v0.1.4`. No breaking changes.

Added:

- `Session.deadline` bounds each request in all, on the clock `http::deadline(ms)` reads,
  -1 by default for none. Each wait takes at most the time left, and a request still going
  at the deadline fails with `ETIMEDOUT`, so a server that sends a byte at a time can't
  hold it longer. See [the client](docs/api.md).

Changed:

- `http::connect(host, port, ms)` bounds the name lookup by `ms` too: with a limit,
  `getaddrinfo` runs on a detached thread of its own, which the call stops waiting for at
  the limit. With `ms` -1 the lookup blocks as before.

## v0.5.17 (2026-11-03)

A fix for TLS choosers that keep state. Goose `v2026.3`, goose-hash `v0.0.4`, goose-tls
`v0.0.6`, and goose-compress `v0.1.4`. No breaking changes.

Fixed:

- `http::tls_hello` was given a copy of the worker's chooser, so what it changed, such as
  a renewed certificate or a challenge taken from mail, was lost at the next hello, and
  each TLS read copied the chooser. It's given the chooser itself now, as
  [HTTPS](docs/api.md#https) describes.

## v0.5.16 (2026-10-30)

A security fix for replies held long. Goose `v2026.3`, goose-hash `v0.0.4`, goose-tls
`v0.0.6`, and goose-compress `v0.1.4`. No breaking changes.

Fixed:

- An exchange's `later` address no longer repeats: its key's 24-bit generation repeated
  after 2^24 accepts on one worker, or 2^24 h2 streams, and its request number after
  2^20 requests on one connection, so a reply held that long, as a subscriber list or
  a long poll holds one, could reach a later exchange, another client's after the
  accepts or streams. A key's 44 bits below
  its slot are now one number per worker, which a connection draws as it opens, each
  request on it counts up, and an h2 stream draws for itself, so none repeats in its
  slot until the worker has counted 2^44 requests and streams
  ([decision](docs/decision-history.md#a-later-keys-number-doesnt-repeat-in-its-slot)).

Added:

- `out.stream.later`, the exchange's address, is set from its first call to its last
  over HTTP/1.1, h2, and HTTP/3, and no other exchange of the worker has its key
  meanwhile, so a program can key its own per-exchange state by it
  ([api](docs/api.md#answers-that-wait)).

## v0.5.15 (2026-10-30)

A fix for programs run through the JIT. Goose `v2026.3`, goose-hash `v0.0.4`, goose-tls
`v0.0.6`, and goose-compress `v0.1.4`. No breaking changes.

Fixed:

- A program run through Goose's JIT, as `goose file.goose` runs one, failed to load
  `v0.5.14`'s library once it called into the package: two HTTP/3 tests declared an
  extern of goose-tls's with no sidecar of their own, so the package's library needed
  it. Each has a sidecar now, and `scripts/test.sh` runs a test through the JIT.

## v0.5.14 (2026-10-30)

One message to many connections, worker addresses, and security fixes. Goose
`v2026.3`, goose-hash `v0.0.4`, goose-tls `v0.0.6`, and goose-compress `v0.1.4`. No
breaking changes.

Added:

- Shared blobs (`import http.shared`): `http::shared_put` copies a message once into a
  counted, generation-checked blob that any worker can send with `http::send_shared`,
  from the blob itself, where every loop gathers it into its send; only what a socket
  doesn't take is copied ([decisions](docs/decision-history.md#shared-blobs-carry-one-message-to-many-workers),
  [api](docs/api.md#shared-blobs)).
- `http::worker_address()`, a worker's own address, whose mail calls the handler with
  `WORKER`, and `http::wake(to, tag)`, which wakes one of the worker's own exchanges
  without a mailbox slot ([decision](docs/decision-history.md#a-worker-has-an-address-of-its-own-and-wakes-its-exchanges-locally),
  [api](docs/api.md#worker-addresses)).

Changed:

- On epoll, a connection woken by mail isn't read again while its socket is known to be
  empty.

Fixed:

- A reply to an HTTP/1.1 exchange that had ended could reach another client's h2
  stream with the same key, and an h2 connection's streams that waited at once shared
  one live key, so a reply to any but the last found it stale. Every exchange's key is
  now its own ([decision](docs/decision-history.md#an-h2-stream-is-an-exchange)).
- An upgraded exchange's key stays live through `TIMEOUT`, as through `WAKE`.
- h2 and HTTP/3 trailers are bounded by `Config.max_head`, and their `:method` and
  `:path` are checked as HTTP/1.1's are.
- `http::file_path` with an empty `dir`, the working directory, refuses a name that
  starts at `/`, escaped or not.
- HTTP/3: a stream or CRYPTO holds no more bytes than its limit; received and
  acknowledged ranges never merge across a gap; the table of clients' first DCIDs is
  keyed with a per-worker SipHash; the idle period restarts only past the handshake;
  ACK Delay is capped before it's shifted; packets below dropped ACK ranges count as
  duplicates; ACK-only packets aren't recorded; a closed stream leaves its connection's
  ready list; a stopped request's bytes are credited once; and a datagram the kernel
  refuses is dropped rather than stalling the worker's queue.

On HttpArena's profiles in Docker Desktop on an M1 Pro, the goose entry on CPUs 0-2
with the load on 3-9, one 5 s run a round, four rounds alternating with `v0.5.13`:
baseline 612K to 670K requests a second against 587K to 656K, and pipelined,
limited-conn, async, and baseline-h2 within the rounds' spread. Under cachegrind in an
arm64 container, epoll `/plaintext` with one request in flight costs 3,181 to 3,182
instructions a request, against 3,173 to 3,179 before the h2 key change and 3,179 to
3,180 before d36d06c2.

## v0.5.13 (2026-10-27)

A macOS build fix. Goose `v2026.3`, goose-hash `v0.0.4`, goose-tls `v0.0.6`, and
goose-compress `v0.1.4`. No breaking changes.

Fixed:

- macOS: `shim/kqueue.c` compiles again. `v0.5.12` set `IPV6_DONTFRAG` on UDP sockets,
  which Apple's headers declare only with `__APPLE_USE_RFC_3542`, so every program
  failed to build there.

## v0.5.12 (2026-10-24)

Small files from memory, and larger HTTP/3 datagrams. Goose `v2026.3`, goose-hash
`v0.0.4`, goose-tls `v0.0.6`, and goose-compress `v0.1.4`. No breaking changes.

Added:

- `http::serve_cached` answers as `open_precompressed` and `serve_file` do, keeping
  files of up to 64 KB in the worker's memory, within a byte budget the program gives,
  and checking each against the disk with a `stat` on every request, so a replaced
  file's next answer carries its new bytes
  ([decision](docs/decision-history.md#a-program-can-keep-small-files-in-a-workers-cache-that-follows-the-disk)).

Changed:

- HTTP/3 probes each connection's path for datagrams of 1,452 bytes, or the client's
  `max_udp_payload_size`, once its handshake is confirmed, and sends them once the
  probe is acknowledged. A lost probe isn't congestion. macOS's UDP sockets now set
  DF, as Linux's do.

On HttpArena's profiles over loopback, Plod's entry on 4 workers, built as its image
builds it: static-h2 +60% requests a second with the cache (Plod's task 062);
static-h3 6.7% fewer instructions a request, and baseline-h3 +2% to +3%, with the
larger datagrams ([task 067](tasks/067-http3.md#round-3-2026-10-24)).

## v0.5.11 (2026-10-24)

Faster HTTP/3, in less memory. Goose `v2026.3`, goose-hash `v0.0.4`, goose-tls `v0.0.6`,
and goose-compress `v0.1.4`. No breaking changes.

Changed:

- HTTP/3 does less work a request: QPACK's static table found by name, a response
  head's field section kept for the next head like it, lists of each connection's
  streams to read and to send in place of visits to all of them, and its copies by
  `memmove`, since Goose's `copy_into` is a byte loop under gcc
  ([decision](docs/decision-history.md#c-where-goose-blocks-a-measured-cost-until-goose-has-a-way)).
- A connection with 64 KB of responses queued unsent takes no new request until they
  go out, as a TCP server stops reading on a full socket.

On HttpArena's h3 profiles over loopback, Plod's entry on 4 workers, built as its image
builds it (`-O3 -march=native`): baseline-h3 +25% requests a second, static-h3 +11%, and
static-h3's memory 193 to 119 MiB ([task 067](tasks/067-http3.md#tuning)). At Goose's
default `-O2`, static-h3 gains more, +38% before the queue, since gcc doesn't vectorize
`copy_into` there.

## v0.5.10 (2026-10-24)

HTTP/3. Goose `v2026.3`, goose-hash `v0.0.4`, goose-tls `v0.0.6`, and goose-compress
`v0.1.4`. No breaking changes.

Added:

- HTTP/3 (RFC 9114) over QUIC version 1, written in Goose, in the optional module
  `http.h3`, over goose-tls `v0.0.6`'s QUIC handshake and packet protection. It is off
  unless a listener asks (`Listener.h3`, beside `tls`), and a program that doesn't
  import the module opens no UDP socket ([API](docs/api.md#http3)). Linux's loops and
  macOS's kqueue; no `later`, 0-RTT, or migration yet.
- A listener with no address binds HTTP/3 to every address, IPv6's included, as its TCP
  listener does.

## v0.5.9 (2026-10-24)

A smaller worker, timers on time, and WebSockets up to `max_conns`. Goose `v2026.3`,
goose-hash `v0.0.4`, goose-tls `v0.0.5`, and goose-compress `v0.1.4`.

Changed:

- The loops' timers fall due by the precise monotonic clock on Linux and macOS, not
  the coarse one, which is up to a scheduler tick old: `/delay/10` at 64 connections
  answered in 12.2 ms, and now in 10.2 ms
  ([decisions](docs/decision-history.md#timers-fall-due-by-the-precise-monotonic-clock)).
- A timer table adds its cells as timers need them, up to its capacity, rather than
  writing every cell at open, and a box's table of live keys is left as `calloc`
  zeroed it. A worker with `max_waiting` at `max_conns`, 16,384, held about 0.8 MiB
  before its first wait; now it holds what its waits use.
- `Config.ring_buffers` is 64, down from 256: io_uring writes every provided buffer
  in turn, so each worker held 1 MiB of them at any load, and 64 serve as fast on
  Linux ([decisions](docs/decision-history.md#64-provided-buffers-a-ring)). On Windows, IOCP
  serves 1 to 7% fewer requests a second with 64; a program there that wants them
  back sets `ring_buffers: 256`.
- A WebSocket is promised bytes of the gather budget only while it holds part of a
  message, a message in fragments or a frame split across reads, not from its upgrade
  on. Idle connections and messages that arrive whole cost no budget, so a worker holds
  as many WebSockets as `max_conns` allows, where the defaults stopped it at 1,021.
  `ws_upgrade` no longer answers 503; a message the budget can't hold closes its
  connection with 1013 (Try Again Later)
  ([decisions](docs/decision-history.md#a-websocket-is-promised-its-bytes-while-it-holds-a-message)).

Removed:

- `http::ws_admit`. A program that called it before `ws_switch` drops the call; its
  WebSockets are then promised their bytes as `ws_upgrade`'s are.

## v0.5.8 (2026-10-23)

Compression from 256 bytes, and goose-compress `v0.1.4`. Goose `v2026.3`, goose-hash
`v0.0.4`, goose-tls `v0.0.5`, and goose-compress `v0.1.4`.

Changed:

- `http::Compression`'s `min_size` is 256 bytes, down from 1,024: gzip saves bytes on
  JSON from about 192 bytes on, and an 888-byte answer went out raw
  ([decisions](docs/decision-history.md#bodies-from-256-bytes-are-compressed)). A program
  that wants the old threshold passes `http::Compression { min_size: 1024, .. }`.
- goose-compress `v0.1.4`, whose DEFLATE level 1 matcher and symbol coder are C, with
  the same bytes: gzip at level 1 takes 12 to 15 percent less time on 4 to 8 KB JSON
  bodies.
- The drain example stops on SIGTERM, so its io_uring listener closes.

## v0.5.7 (2026-10-23)

An io_uring send fix, and goose-compress `v0.1.3`. Goose `v2026.3`, goose-hash
`v0.0.4`, goose-tls `v0.0.5`, and goose-compress `v0.1.3`.

Changed:

- goose-compress `v0.1.3`, whose CRC-32 uses the CPU's carryless multiply (PCLMULQDQ
  on x86-64, PMULL on arm64) in a C shim, and whose `load32` is inlined. Gzip and
  deflate responses are faster, with the same bytes; in Plod's HttpArena entry,
  json-comp serves 20% more requests a second.

Fixed:

- On io_uring, a send made at once, without the ring, reserves its completion before
  any byte goes out. Out of memory, it once returned an error after sending every byte;
  now it sends nothing.

## v0.5.6 (2026-10-23)

Fuzz targets for the parsers, and io_uring closes cancel by tag. Goose `v2026.3`,
goose-hash `v0.0.4`, goose-tls `v0.0.5`, and goose-compress `v0.1.2`.

Added:

- `content_type_of` knows `.map` (`application/json`), `.webmanifest`
  (`application/manifest+json`), and `.otf` (`font/otf`).
- `fuzz/`: libFuzzer targets for the request head and chunked body, HPACK, h2 frames,
  and multipart ([development](docs/development.md#fuzz-the-parsers)).

Changed:

- On io_uring, closing a connection cancels its receive and its send in flight by
  their tags, and only when they're queued, rather than everything on its fd, which
  the kernel finds by walking its whole poll table
  ([decisions](docs/decision-history.md#io_uring-cancels-a-closing-connections-requests-by-their-tags)).
- goose-compress `v0.1.2`, whose DEFLATE, gzip, and CRC-32 are faster.

Fixed:

- On io_uring, a file's send closed while it filled its pipe no longer leaves the
  pipe, with that piece in it, for the next file's send.

## v0.5.5 (2026-10-23)

Drain credits for publishers on upgraded connections. Goose `v2026.3`, goose-hash
`v0.0.4`, goose-tls `v0.0.5`, and goose-compress `v0.1.1`.

Added:

- `after_drain(out)` requests a `DRAINED` event when an upgraded connection's output
  reaches its socket, so a publisher can keep one bounded batch in flight. Pending
  mailbox waits stay armed; closing cancels the credit. The application still bounds
  its producer queue and batches ([API](docs/api.md#websocket)).

Fixed:

- On Windows, a `Config.backlog` below 200 stays as asked, rather than being raised
  to 200.

## v0.5.4 (2026-10-22)

A blocking HTTP/1.1 and HTTPS client. Goose `v2026.3`, goose-hash `v0.0.4`, goose-tls
`v0.0.5`, and goose-compress `v0.1.1`.

Added:

- The module `http.client`: HTTP/1.1 requests, plain or over TLS, on the blocking
  socket, for a lane's thread or a program without a loop. A session keeps its
  connection for the next request to the same host; `http::get`, `post`, `put`,
  `patch`, `delete`, and `request` take a block that adds header fields, a bearer
  token, or a body, `http::json` for a JSON one. It decodes chunked bodies, and
  doesn't follow redirects, keep cookies, or decode compressed bodies. A program that
  imports it declares goose-tls (`docs/api.md`, "An HTTP client").

## v0.5.3 (2026-10-22)

A TLS connection's context chosen per connection, for ACME's TLS-ALPN-01. Goose
`v2026.3`, goose-hash `v0.0.4`, goose-tls `v0.0.5`, and goose-compress `v0.1.1`.

Added:

- A TLS connection's context chosen at its ClientHello, as ACME's TLS-ALPN-01 needs:
  `http::tls_server(ctx, chooser)` gives a worker an `http::TlsServerOf<C>`, and on a
  context given to `tls::choose_context`, the handshake calls the program's
  `http::tls_hello(chooser, conn)`, which may move the connection with
  `tls::use_context`. `http::TlsServer` and `http::tls_server(ctx)` are unchanged,
  and add a check only where the handshake is advanced (`docs/api.md`, "HTTPS").

## v0.5.2 (2026-10-22)

Host names in the blocking `connect`, and goose-tls's faster server. Goose `v2026.3`,
goose-hash `v0.0.4`, goose-tls `v0.0.5`, and goose-compress `v0.1.1`.

Added:

- `http::connect(host, port, ms)`, the blocking connect for a thread without a loop,
  resolves a host name with the system's resolver, then tries its addresses in the
  resolver's order, up to 8, all within `ms`. The lookup itself isn't bounded by `ms`,
  and fails with `resolve`'s `ENOENT` for a name with no address or `EAGAIN` for one
  that failed for now. The loop's `http::connect_start` still fails a name with
  `ENOSYS`, since resolving blocks the loop.

Changed:

- goose-tls `v0.0.5`: the server's overhead cut, with one HKDF and one HMAC context
  reused through a handshake and records decrypted in place. In goose-tls's own
  measurements, 8.3% less CPU a json-like request, 2.7% a full handshake, and 11.8% a
  resumed one. No API change.

## v0.5.1 (2026-10-22)

h2 over TLS, goose-tls's own TLS 1.3 server, and outbound sockets released when an h2
stream ends. Goose `v2026.3`, goose-hash `v0.0.4`, goose-tls `v0.0.4`, and
goose-compress `v0.1.1`.

Added:

- h2 over TLS on both loops, chosen by ALPN: a TLS listener whose context lists `h2`,
  as `tls::server_files(chain, key, ["h2", "http/1.1"])`, serves h2 to a client that
  offers it and HTTP/1.1 to one that doesn't, on one port. No new name; a context
  that lists only `http/1.1` serves as before. h2spec passes over TLS on both loops.
  The benchmark server serves it from one context on both its TLS ports, the port + 1
  and the port + 363 (8081 and 8443 beside 8080, `TLS_PORT` and `H2_PORT`), and
  serves `/static/` as `/files/`, for HttpArena's static profiles.
- An idle h2 connection, h2c or over TLS, is sent GOAWAY before it closes, and over
  TLS close_notify after it.
- `http::file_tag(f)`, the `ETag` that `serve_file` sends, which `serve_file` now
  calls, so a program that answers a 304 or 416 itself can match it.
- `http::take_compressed(z, coding, c)`, which takes and resets an encoder from the
  worker's pool, and which `begin_compressed` now calls once it has written the head,
  so a program that writes its own head can stream compressed.
- `http::close_file(f)`, which closes a `File` that `open_file` opened and the
  program won't serve, the last of `open_precompressed`'s parts to be public.

Changed:

- goose-tls `v0.0.4`: the TLS server is goose-tls's own TLS 1.3 server in Goose over
  libcrypto, 2.9 KB per idle connection where libssl held 28.5 KB, with session
  tickets; a client offering ALPN without `http/1.1` now fails with
  `no_application_protocol`. The kTLS handoff is gone, with the benchmark server's
  `KTLS=1`.

Fixed:

- On io_uring, an h2 stream reset while it waits on `http::wait_socket`, or answered in
  the call that waited, cancels the socket's poll, which held a socket the handler hung
  up open until its next event or the connection's close. `test/outbound/` tests both
  over h2c on every loop where `wait_socket` works.
- On io_uring, an HTTP/1.1 handler that answers in the call that waited on
  `http::wait_socket` cancels the socket's poll too.
- An h2 stream refused with 413, for a body past `Config.max_body`, calls its handler
  with `CLOSED` when it was owed a call, as a reset does, so a socket it holds is hung
  up. `test/outbound/` tests both on every loop where `wait_socket` works.

## v0.5.0 (2026-10-22)

Conveniences split into public parts, a budget for the gather pool, and TLS and
outbound connections on the io_uring loop. Goose `v2026.3`, goose-hash `v0.0.4`, goose-tls `v0.0.3`, and
goose-compress `v0.1.1`.

Breaking:

- `http::ws_upgrade(req, ws, out)` and `ws_upgrade(req, ws, out, protocol)` take the
  connection's `WebSocket`, which they admit to the gather pool. Where the worker's
  budget can't hold it, the upgrade gets 503 with `Retry-After: 1`, and the connection
  stays open.
- `WebSocket.limit` defaults to 64 KiB, from 1 MiB.
- `WebSocket`'s `pending` and `message` are one run, `held`, whose first `joined`
  bytes are the message so far.
- `http::gather` answers a body its worker's budget can't hold with 503 and
  `Retry-After: 1` at its head, and closes the connection. A chunked body is promised
  its `limit`. `gather_head` takes the `limit` and returns whether it was promised, and
  `gather_piece` returns false past the promise.

Added:

- The gather pool has a budget in each worker, the most bytes it promises its runs at
  once: `http::GATHER_BUDGET`, 64 MiB, unless `http::gather_budget(bytes)` sets
  another. A body is promised its bytes at its head, a Content-Length's exact size or a
  chunked body's `limit`, and a WebSocket at its upgrade; a run admitted is never
  refused later. The pool's parts are public, for a framework's own runs under the same
  budget: an `http::Gather`'s bytes are `http::gathered[g.at..g.at + g.len]`, and
  `gather_promise`, `gather_piece`, `gather_clear`, `gather_head`, and
  `release_gather` promise, fill, empty, and give back a run. `http::ws_admit(ws)`
  promises a WebSocket its `limit` and `http::WS_SLACK`, 131 bytes, for a control frame
  not yet whole after a message nearly at the limit
  ([decision](docs/decision-history.md#the-gather-budget-counts-bytes-promised-and-refuses-at-admission)).
- WebSocket's parts: `http::ws_check(req, minor)` returns the upgrade's status, the
  key, and the fields a refusal must carry, and writes nothing; `http::ws_switch(out,
  key, protocol)` writes the 101 and switches the connection; and `http::ws_take(bytes,
  ws, out)` reads frames from bytes the program holds, with `ws_release` at `CLOSED`.
  `ws_upgrade` and `ws_read` compose them, and answer byte for byte as before
  ([api](docs/api.md#websocket)).
- A `TIMEOUT` given because no room was left to wait (`Config.max_waiting`) has the tag
  `http::NO_ROOM`, so a handler can answer 503 there and 504 for a time limit.
- `http::unrouted(r)` returns the status `otherwise` answers a request no route took,
  501, 400, 204, 405, or 404, and `otherwise` composes it.
  `http::unrouted(method, path, routable, allow)` gives the same status to a router of
  the program's own.
- `docs/api.md`'s "Parts" lists the checks and writers the helpers are made of, for a
  framework that answers in its own shape: `has_type`, `negotiate`, `known_method`,
  `is_routable`, `same_segment`, `field_in`, `parse`, `forwarded_client`, `H2_MINOR`
  and `switched`, `unrouted`, `field_at`, `same_name`, compression's `coding_for`,
  `coding_q`, `compressible`, `coding_field`, and `compress_whole`, `status_line`,
  `write_body`, `refuse`, `Stream` and `Framing`, and the gather pool's parts. A change
  to one is an API change
  ([decision](docs/decision-history.md#every-convenience-is-a-composition-of-public-parts)).
- HTTPS on the io_uring loop: `http::serve(cfg, server)` and `serve(cfg, fresh,
  server)` serve the listeners that ask for TLS, as `serve_epoll` does. An idle TLS
  connection that times out, or one a stop closes, sends close_notify. On Windows,
  `serve` still fails with `ENOSYS` on a TLS listener.
- Outbound connections on the io_uring loop: `http::wait_socket` waits on `serve` with
  io_uring as on `serve_epoll`, and the socket's poll is cancelled once the wait ends,
  so no stale `SOCKET_READY` reaches a later wait. The emulated ring and IOCP still
  fail it with `ENOSYS`
  ([decision](docs/decision-history.md#io_uring-cancels-a-sockets-poll-when-its-wait-ends)).
- kTLS on the epoll loop on Linux: a context that asks with goose-tls's
  `tls::use_kernel(ctx)` hands each connection's record layer to the kernel after its
  handshake. Handlers don't change, and io_uring's connections stay in user space.
  Parked since: 9% fewer cycles on small responses doesn't justify it yet
  ([retirement](docs/decision-history.md#no-ktls)).
- `docs/patterns.md` shows several processes on one port, each under the service
  manager, so a crash resets only its own connections.
- The benchmark server's TLS build serves on either loop, and HttpArena's entry runs it
  on io_uring with the Rust entries' key exchange (`TLS_GROUPS`). The README records
  HttpArena's json-tls and 8gbit against its Rust entries.

Not yet: h2 over TLS, kTLS on io_uring, and TLS on Windows.

## v0.4.3 (2026-10-20)

h2c's cost to HTTP/1.1 on the epoll loop removed, and `Config.require_ring`. Goose
master `f114b5a`, goose-hash `v0.0.4`, goose-tls `v0.0.1`, and goose-compress `v0.1.1`.

- The epoll loop's turn of reading, answering, and sending takes its answering as a
  block, one for HTTP/1.1 and one for h2c, so an HTTP/1.1 connection's copy no longer
  carries the h2 driver's state through every call. An HTTP/1.1 request costs about
  170 fewer user instructions on this repository's REST server and 210 fewer on
  goose-rest, unpipelined; tier A runs 2-4% faster on epoll. The io_uring loop and
  plaintext's count are unchanged.
- `Config.require_ring` makes `http::serve` fail with call `io_uring` where it would
  emulate the ring on epoll, before it opens a listener, so a server meant to run on
  io_uring doesn't run on epoll unnoticed. On macOS it always fails (`ENOSYS`).

## v0.4.2 (2026-10-20)

Bearer tokens and header lines scanned 16 bytes at a time. Goose master `f114b5a`,
goose-hash `v0.0.4`, goose-tls `v0.0.1`, and goose-compress `v0.1.1`.

- `http::bearer` checks a token's token68 bytes, and `http::field_at` finds a line's
  colon and its end, with std's `find_any`, where each scanned a byte at a time. What
  they accept is unchanged: the tests try a bad byte and an `=` at every position of
  tokens up to 48 bytes. On tier C, whose tokens are 560 bytes, a request costs about
  7,600 fewer user instructions on goose-rest, which calls both, and 3,100 fewer on
  this repository's REST server, which calls `field_at`; plaintext's count is
  unchanged.
- The REST benchmark server checks tier C's JWT shape with `find_any` too, as
  goose-rest's does, so both servers do the same work outside the framework: 6,100
  fewer user instructions per tier C request. Tier C templated runs 5-8% faster on
  both.
- Each test program gets a `TMPDIR` of its own, where a test that listens on a Unix
  socket puts it, so the suite passes from a checkout on WSL's `/mnt/c`.

## v0.4.1 (2026-10-20)

`v0.4.0`'s benchmark server back to `v0.3.7`'s cost. The package itself is unchanged.
Goose master `f114b5a`, goose-hash `v0.0.4`, goose-tls `v0.0.1`, and goose-compress
`v0.1.1`.

- The benchmark server echoes a WebSocket from a function outside its inlined handler,
  and keeps each WebSocket in a pool, with only an index in the request state. Inside
  the handler, the WebSocket's frame loop changed how Goose inlined the event loop's
  call to it, and cost about 140 user instructions per plaintext request that never
  upgrades. Plaintext counts 1,609-1,610 on epoll and 1,648-1,661 on io_uring, as
  `v0.3.7` does.
- The benchmark server's TLS listener is a build of its own, `server/server_tls.goose`
  (`TLS=1` in `scripts/build.sh`), so the plaintext epoll server doesn't map OpenSSL:
  3.8 MB of peak RSS where `v0.4.0`'s held 6.0 MB. HttpArena's image starts the TLS
  build when a certificate is mounted.

## v0.4.0 (2026-10-19)

HTTP/2 over TCP (h2c), HTTPS, WebSocket, outbound connections, `http::run`, and lanes
in the package. Goose master `f114b5a`, since no release has
[aardappel/goose#37](https://github.com/aardappel/goose/pull/37) yet, which `http::run`
and `http::lane_open` need; goose-hash `v0.0.4` for WebSocket, goose-tls `v0.0.1` for
TLS, and goose-compress `v0.1.1`.

- h2c, HTTP/2 with prior knowledge, in the epoll, kqueue, and io_uring loops and the
  ring's emulation: HPACK and HTTP/2's frames written in Goose, `Config.h2c` for the
  main port, and `Config.h2_max_streams`, `h2_stream_window`, and `h2_conn_window`.
  Handlers don't change: each stream is an exchange. Expect is answered on a stream, a
  handler that ends keep-alive ends the connection with a GOAWAY, and flood budgets are
  set from what h2load, nghttp, and curl spend. It passes h2spec, 146 of 146 cases, and
  147 of 147 with `-S`. Translating a response's head into HPACK takes one pass over
  it, and lowercases names in place
  ([api](docs/api.md#several-ports-and-h2c)).
- Several listeners per loop: `Config.listeners` adds up to `http::MAX_LISTENERS` (3)
  ports on the same address, each an `http::Listener { port, h2c, tls }`, served by the
  same workers. `http::ring_listeners()` says how many a ring takes; IOCP takes one.
- HTTP/1.1 over TLS 1.3 in `serve_epoll` on Linux and macOS, from the module
  `http.tls` with goose-tls over OpenSSL 3: `Config.tls` or a `Listener`'s `tls`,
  `http::tls_server(ctx)` per worker, and `http::release` after the loop
  ([api](docs/api.md#https)).
- WebSocket (RFC 6455) in the module `http.websocket`, over HTTP/1.1 and TLS:
  `http::ws_upgrade`, `ws_read`, `ws_send`, and `ws_close`, with pings, Close, and the
  protocol's errors handled by the package. It passes Autobahn's test suite, but for
  the extension sections ([api](docs/api.md#websocket)).
- Outbound connections, TCP or a Unix socket: `http::connect`, `send_all`, and `recv`
  with time limits block a lane's thread; `http::connect_start`, `wait_socket`,
  `connected`, `send`, and `recv` drive a socket from a handler on `serve_epoll`, where
  the exchange waits for it as for mail, with `WAKE` and `http::SOCKET_READY`
  ([api](docs/api.md#outbound-connections)).
- `http::run(cfg, worker)` spawns the workers, up to two values passed to each beside
  its `Config`, and returns once all have returned.
- Lanes are in the package: `http::lane_open` spawns a lane's threads, each with a box,
  `http::lane(box)` is a thread's loop, `lane_send` and `lane_send_value` send to the
  least busy, `lane_stop` stops and waits for them, `lane_of(box)` is a lane of one box
  for a test, and `lane_spawn` lets a package start lane threads of its own
  ([api](docs/api.md#lanes)).
- A `later` while waiting isn't configured (`Config.mail_slots` and `max_waiting` 0)
  gets `TIMEOUT` on the loop's next pass, and its address takes no message.
- The benchmark server serves h2c on its port + 2 (`H2C_PORT`), TLS on its port + 1
  with `LOOP=epoll` (`TLS_CERT`, `TLS_KEY`, `TLS_PORT`), `/ws`, and HttpArena's
  `/baseline2`. `bench/h2c.sh` runs HttpArena's h2c profiles.
- Removed: placement (`http::place_load`, seats, and `docs/tuning.md`), which hadn't
  been measured to help, and 32-bit ARM. aarch64 builds with Goose's default stack
  reserve.

Not yet: TLS and `wait_socket` on `http::serve`'s loops (io_uring, its emulation, and
IOCP) fail with `ENOSYS`, so Windows has no TLS; h2 over TLS and the kernel's TLS are
still to come; h2c is untested on Windows; host names other than `localhost` aren't
resolved.

## v0.3.7 (2026-10-19)

A lane stops with a flag a full box can't refuse, and threads can be placed on cores
from a file per machine, as an experiment. Goose `v2026.2` (`3ee3871`).

- `http::mail_stop(b)` stops a box from any thread, and `http::mail_stopped(b)` tells
  its owner that it is stopped and empty, with every message sent before the stop
  taken. A send to a stopped box returns `STALE`, `mail_live` is false, and
  `mail_slot_size` is -1. After a stop, `mail_wait` returns at once: true while
  messages are pending, false once the box is empty
  ([api](docs/api.md#answers-that-wait)). `examples/later` stops its lane.
- `http::mail_queued(to)` gives how many messages a box holds, from any thread, for
  picking the least busy of several.
- Placement, experimental until measured on real cores: a placement file, read by
  `http::place_load()` from `--place`, `--place=`, or `GOOSE_PLACE`, or from a path the
  program gives, maps roles to cores, `each` core of a set, `within` a set, or one
  `core`, with `exclusive` sets, `low` priority, and `incoming` (`SO_INCOMING_CPU`).
  Workers take their seats from `Config.place`, `http::place_ref(place)`, by
  `Config.role`, `"workers"` by default, and any other thread with
  `http::place_seat` and `http::take_seat`. A file's count for the workers' role
  replaces `Config.workers`. Nothing about the hardware stops the start: each
  shortfall prints a warning and the program runs without it; a file that doesn't
  parse ends it with exit code 2. Without a file, nothing changes
  ([tuning](https://github.com/kaitk/goose-http/blob/placement/docs/tuning.md), on the
  branch `placement` since it left `main`).
- `docs/tuning.md` covers worker counts, placement files, what each platform does, and
  what has been measured: on an M1 Pro, no layout beat the default.
- `bench/pinning.sh` measures a short route's latency beside a busy CPU lane in each
  layout of workers and lane.

## v0.3.6 (2026-10-16)

The store reads numbers and records by value, and the release builds with Goose
`v2026.2` (`3ee3871`) and goose-compress `v0.1.1`.

- `http::store_i64`, `store_u32`, `store_u8`, and `store_f64` read a little-endian
  value at a byte offset of a blob, and `http::store_record<T>(b, i, read)` reads record
  `i` of a flat fixed-size `T` through a C function the program declares for `T`. Each
  returns the value and whether the read was in range, with no buffer. A record read
  costs 2.6 ns on an M1 Pro, against 10.3 ns for `store_append` and `from_bytes`
  ([api](docs/api.md#the-store)).
- `docs/api.md` documents the store, `store_append` included.
- The REST benchmark server's application, its records, loaders, writers, templates,
  and tier D's body work, is `bench/rest/goose/app.goose`, which goose-rest's benchmark
  server imports.
- goose-compress `v0.1.1`, the same encoders built with `v2026.2`.

## v0.3.5 (2026-10-16)

A part of a multipart body read whole comes as slices of it. Goose `v2026.1` (`ac759c3`).

- `http::find_part(req, body, name)` gives the first part named `name` of a whole
  `multipart/form-data` body: its content and its head fields, both slices of the body,
  and a status, `PART_FOUND`, `PART_ABSENT`, `PART_TYPE`, or `PART_BAD`. It follows
  `each_part`'s rules, and doesn't read the parts after the one it finds.

## v0.3.4 (2026-10-16)

The emulated ring serves every connection under load. Goose `v2026.1` (`ac759c3`).

- The ring's emulation, over epoll where io_uring isn't available and over kqueue on
  macOS, collects the kernel's events on every wait. It returned the completions of its
  busy connections without them, so under load a connection waiting to send or to read
  could wait for seconds.

## v0.3.3 (2026-10-15)

JSON strings are written faster, an upgraded connection is read while it waits, and the
tests follow Goose's own convention. Goose `v2026.1` (`ac759c3`).

- `http::json_string` looks for a byte to escape 16 bytes at a time and appends the
  bytes between escapes whole. Its output equals `json::format_string`'s, and the
  examples and the benchmark servers write their JSON strings with it.
- `http::json_string` writes a newline, tab, carriage return, backspace, and form feed
  in their short forms (`\n`, not `\u000a`), as `json::format_string` does.
- An upgraded connection's bytes keep coming as `BODY` while its exchange waits with
  `later`, where they waited for the wait to end.
- The architecture is two pages: how goose-http works, for users, and the decisions
  behind it, for contributors.
- The tests are small programs by area under `test/`, each checked against a golden
  file, and `test/run_tests.py` runs them.

## v0.3.2 (2026-10-15)

A mailbox of one slot is refused, goose-compress is imported by its tag, and the
documentation is split by topic. Goose `v2026.1` (`ac759c3`).

- `http::mail_open` refuses fewer than two slots with `EINVAL`, and a `Config.mail_slots`
  of 1 stops the loop with that error. A box of one slot reported `SENT` for every send,
  overwriting the message not yet taken.
- `http.compression` imports goose-compress at `v0.1.0`, the same code as the commit
  v0.3.1 named. A program that compresses declares it at that tag.
- The API reference, server patterns (request bodies, long responses, mail, slow work,
  limits, and shared state), development setup, and known issues are pages of their
  own.
- Builds with the official Goose release that `scripts/goose.sh` pins.

## v0.3.1 (2026-10-14)

A send to an exchange that no longer waits says so at once, so a service can stop
working for a client that has gone. Goose `46356c2`.
[Release notes](https://github.com/kaitk/goose-http/releases/tag/v0.3.1).

- `http::mail_send` returns `STALE` for a reply to an exchange whose client closed or
  whose wait timed out, where it returned `SENT` and the loop dropped the message.
- `http::mail_live(address)` checks, from any thread and without sending, whether an
  exchange still waits.
- A reply sent in pieces is never refused between pieces.
- Boxes of a program's own can track keys: `http::mail_open(slots, size, waker,
  live_keys, key_shift)` and `http::mail_mark`. The new parameters are optional.
- REST strings' JSON escapes are found 16 bytes at a time.

## v0.3.0 (2026-10-14)

A revised API, compression, files sent without copying on every loop, and a shared
store for immutable data. Goose `46356c2`.
[Release notes](https://github.com/kaitk/goose-http/releases/tag/v0.3.0), with the
migration from `v0.2.0`.

- Precompressed Brotli, Zstandard, and gzip files, and gzip, deflate, and Zstandard on
  the fly through `http.compression`.
- Large files sent without copying on io_uring, its epoll emulation, and IOCP.
- `http.store`: immutable byte blobs shared by every worker.
- `insert_field`, `file_path`, `fail_multipart`, typed mail helpers, and
  `exit_on_error`.
- API changes: request helpers take `const Request&`; `BodyReader`, multipart `Part`,
  and `Stream` framing are enums; `query_int` returns `(value, found)`;
  `stop_on_signals` returns `http::Error` and `mail_open` returns `(Box, Error)`.

## v0.2.0 (2026-10-12)

The HTTP/1.1 essentials: a strict parser, the router, bodies and responses of any size,
conditional and range requests, static files, cookies and `Basic` authorization, forms
and multipart, limits and timeouts, answers that wait, the client's address, IPv6, and
Unix sockets, on io_uring, epoll, kqueue, and IOCP.

## v0.1.0 (2026-10-11)

The first tag: an event loop per worker, `http::serve` (io_uring, IOCP, or a ring over
kqueue) and `http::serve_epoll`, with keep-alive. Requests and responses
are fixed in size: no header lookup, bodies read in pieces, or streamed responses.
