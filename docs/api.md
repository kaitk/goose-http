# API

The package's API by topic, each with the example that shows it. The concepts come first
in the [README](../README.md#concepts), which pattern fits large bodies, long responses,
and slow work is in [patterns](patterns.md), and the examples are listed in
[examples/](../examples/README.md).

The package's functions are free functions in the namespace `http`, and Goose lets a
function be called on its first argument: `out.respond(200, "text/plain", s)` is
`http::respond(out, 200, "text/plain", s)`. These pages use the first form where that
argument is a value of goose-http's that the function acts on, such as the `Reply`
(`out`), the `Request` (`req`), a `Router`, a `Session`, or a `Socket`. Other calls keep
the namespace, such as `http::path_of(req.target)`, which takes text, `http::serve(cfg)`,
which takes settings, and `http::mail_send(address, tag, bytes)`, whose name says what
it takes. The text names a function as `http::respond`.

## Requests and responses

### Handler

Shown in `hello/` and `routes/`.

- **`req`**: the parsed head, `http::Request`. Slices into the read buffer, valid until
  the handler returns.
  - `req.field_of(name)`: a field's value, and whether it's there. Name is
    case-insensitive.
  - `req.each_field() { name, value => }`: all fields, repeats included.
  - `req.authority()`: the host and port, from an absolute-form target before
    `Host` (RFC 9112 §3.2.2).
  - `http::path_of(req.target)`, `http::query_of(req.target, key)`,
    `http::each_query(req.target) { key, value => }`: still percent-encoded.
  - `http::query_int(req.target, key)`: a query value as an integer, and whether it's
    there as one.
  - `http::decode(s, out)`: decodes one. With `plus` set, `+` is a space.
  - A target with a bad `%` escape gets 400.
- **`body`**: the whole body, if it fits in the read buffer with the head. Chunked is
  decoded. A longer body is dropped and `body` is empty, and a longer chunked body gets
  413, since the handler couldn't tell it from an empty one. To read one, gather it whole
  with `http::gather` ([Helpers for APIs](#helpers-for-apis)) or take it in pieces
  ([Streaming](#streaming)). A chunk's size line, extensions included, holds at most
  `http::MAX_CHUNK_LINE` (128) bytes before its CRLF, whole or in pieces: a longer one
  gets 400, or closes the connection once a response has begun, unless a limit met
  earlier in the body, such as `max_body`'s 413, has refused it. `max_body` counts
  decoded bytes, so this cap is what bounds a chunked body's framing. It is an
  implementation limit; RFC 9112 sets none.
- **`out`**: an `http::Reply`. One whole response, any size.
  - `out.respond(status, content_type, body)`, with no `Content-Type` for an
    empty `content_type`, as for a 204, or
  - `out.start(status)`, `out.field(name, value)`,
    `out.finish(fields, body)`. `fields` ends in `"Content-Length: "`, which
    `finish` follows with the body's length: `http::TEXT` and `http::JSON` add their
    `Content-Type`, `http::NO_TYPE` none, and a response with fields of its own writes
    them in one string, as `"Allow: GET\r\nContent-Length: "`.
  - `http::field` drops a field with CR, LF, or an invalid name, so request data can't
    split the response, and returns false; `http::is_field(name, value)` checks one
    before the response starts. `finish`'s `fields` are written as they are, for
    constant text.
  - Clear `out.keep_alive` before `start` to close after the response.
  - `out.common` is the fields `start` writes after each status line: `Date`, and
    `Server` where `Config.server` names one (none by default), which the loop
    renders once a second. To add fields to every response, as
    for CORS, set it to the loop's fields followed by yours, whole lines each ending
    in `\r\n`:

    ```rust
    var common: u8[>..] = [];
    common.append(out.common);
    common.append("X-Frame-Options: DENY\r\n");
    out.common = common;
    ```

    `out` is the handler's copy, so the change holds for each `start` after it, in the
    functions given `out` included, until the handler returns. The next call starts
    from the loop's fields again, and the responses the loop writes itself, such as a
    400 for a request it couldn't parse, don't get yours. `start` copies the bytes, so
    they need last only until then. Check a value from the request with
    `http::is_field` first.
  - `out.insert_field(mark, name, value)` adds a field to a response already
    written, for a value known only then, such as `Server-Timing`'s: `mark` is
    `out.buf.len` from before the response began. The field goes at the end of the
    head, and the body moves up. It's dropped as `http::field` drops one, and returns
    whether it was added.

A handler passed by name, `http::serve(cfg, route)`, should be an `inline fn`, as in
`server/routes.goose`. As a call, it keeps `http::start` from folding a constant status:
about 190 instructions per request in the benchmark server.

A handler written as a block can't `return`: a block's `return` returns from the
function the block is written in, the worker's `thread_fn`, which would end its loop.
The compiler refuses it: `handler_must_not_return_out_of_serve (linear i64) is still
held at this return`
([decision](decision-history.md#a-block-that-returns-out-of-a-loop-doesnt-compile)). A handler
that returns early is a function: passed by name, as `upload/` does, or called from the
block, as `api/` and `later/` do.

### Routes

Shown in `routes/`.

```rust
var r = http::router(req);
if r.on("GET", "/users/:id") { show(r.param("id"), out); }
else if r.on("PUT", "/users/:id") { update(r.param("id"), body, out); }
else if r.on("GET", "/files/*path") { file(r.param("path"), out); }
else { r.otherwise(out); }
```

- `:name` matches one segment, `*name` the rest of the path, last only.
- A `GET` route takes `HEAD` too.
- A literal segment matches an escape of an unreserved character (`/%75sers` is
  `/users`); an escaped `/` doesn't split a segment.
- A path with a `.` or `..` segment, escaped or not, or an escaped control byte, matches
  no route: a handler that checks access by a path's prefix can't be walked around.
- `http::otherwise`: 501 for a method the server doesn't know, 400 for a path the
  router refused, 204 for `OPTIONS *`, 405 with `Allow` from the routes whose path
  matched, 204 with it for `OPTIONS`, else 404.
- Parameters are slices of the target, still encoded, valid until the handler returns.
  Nothing allocates.

### Helpers for APIs

`respond_json` is shown in `routes/` and `api/`; media types, cookies, Bearer and Basic
credentials, forms, and the client's address in `api/`; multipart, `body_within`, and
`gather` in `upload/`.

The helpers that read a request take it as `const http::Request&`, so a call doesn't
copy it. Pass them a variable, such as the handler's `req`: Goose doesn't yet bind a
call's result to a reference parameter.

- Media types: `req.require_type(out, "application/json")` answers 415 for
  another `Content-Type`; `req.accept_or_406(out, ["application/json",
  "text/csv"])` picks an offer by `Accept`, or answers 406. `http::media_type` and
  `http::param_of` parse a type and its parameters.
- Cookies: `req.cookie_of(name)`, `req.each_cookie() { name, value => }`,
  and `out.set_cookie(http::Cookie { name: "sid", value: id, max_age: 3600,
  http_only: true, same_site: "Lax", .. })`, which returns false and writes nothing
  for a cookie `http::is_cookie` refuses.
- `req.authorization()`: the scheme and credentials. `req.basic_auth(decoded)`: the
  user and password. `req.bearer()`: a Bearer token.
  `out.challenge("Basic realm=\"api\"")`: 401.
- Forms: `http::form_value(body, key, out)` and `http::each_form(body) { key, value =>
  }`. Multipart: `req.start_multipart(st.parts)` at `REQUEST`, then
  `st.parts.each_part(ev.data) { part => }` for each piece of the body, where
  `part` is an `http::Part`: `Head { fields }`, `Data { bytes }`, or `End`. Use
  `http::disposition(fields)` for a part's name and filename. A check of your own,
  such as of a part's head, fails the body with `http::fail_multipart(st.parts)`.
  At `END`, the body is whole if `http::multipart_done(st.parts)`. An
  `http::Multipart` holds up to 2 KB of a part's head between pieces, and fails the
  body on a longer one. It's in the request's state, so every connection's slot holds
  those 2 KB, whichever route the connection is on. For a body already
  whole, `req.find_part(body, name)` returns the first part with that
  Content-Disposition name as slices of `body`: its content, its head fields (for
  `disposition` and `field_in`), and a status, `http::PART_FOUND`, `PART_ABSENT`,
  `PART_TYPE` (not `multipart/form-data`, or no usable boundary), or `PART_BAD` (a body
  `each_part` fails, a part without a form-data Content-Disposition, or one never
  closed). It stops at the part it finds.
- `out.respond_json(status) { b => json::format_key(b, "id"); ... }`.
  `http::json_string(b, s)` writes `s` as a JSON string, quotes included, into any
  builder with `push` and `append`. Its output is `json::format_string`'s: `\n`, `\t`,
  `\r`, `\b`, and `\f` in their short forms, and other control bytes as `\u00XX`. It
  looks for a byte to escape 16 bytes at a time, where `json::format_string` tests each
  byte.
- `Config.max_requests` caps an HTTP/1.x connection's requests; 0, the default, sets
  no limit. h2 and HTTP/3 connections take streams past it.
  `http::body_within(st.taken, ev, out, limit)` at `REQUEST` and each `BODY` answers
  413 past a route's own limit.
- `ev.gather(st.body, out, limit) { req, body, o => }`, called with every event
  of a handler with state, calls its block once with the whole body, however large, up
  to `limit` bytes. `st.body` is an `http::Gather` in the request's state. A body that
  came with its head goes to the block at `REQUEST`. A longer one is copied, with the
  head, into a run of the worker's gather pool as it arrives, and goes to the block at
  `END`. `CLOSED` frees what it held. Past `limit`, at most `Config.max_body`, it
  answers 413 and closes, as `body_within` does.
- `req.decoded_body(body, buf, limit)`, in the `http.compression` module, gives a whole
  body, such as `gather`'s, without its `Content-Encoding`, and a status. At 200 the data
  is `body` itself where it has no coding, or what its gzip decodes to, appended to
  `buf`. The other statuses are the ones to answer: 413 where the body or what it decodes
  to is longer than `limit`, 400 for damaged gzip, and 415 for another coding. The loops
  hand a body over as it came, and the handler checks the field, so a route that takes
  bodies without `decoded_body` gets a compressed one compressed. The `limit` bounds what
  a client can make the server hold: gzip decodes to as much as 1,032 times its size
  ([decision](decision-history.md#a-request-bodys-gzip-is-decoded-whole-in-the-compression-module)).

  ```rust
  ev.gather(st.body, out, limit) { req, body, o =>
      var buf: u8[>..] = [];
      let data, status = req.decoded_body(body, buf, limit);
      if status != 200 {
          o.start(status);
          if status == 415 { o.field("Accept-Encoding", "gzip"); }   // the coding it takes
          o.finish(http::NO_TYPE, "");
      } else {
          o.respond(200, "text/plain", str(data.len));
      }
  };
  ```
- The gather pool has a budget in each worker: the most bytes it promises its runs at
  once, `http::GATHER_BUDGET`, 64 MiB, unless `http::gather_budget(bytes)` sets another,
  in `main` before `http::run`, for every worker, or in a worker before its loop. A body
  is promised its head, and then its bytes as they arrive, at most twice what it holds,
  so a client that sends a body slowly holds only what it has sent. A head or a piece
  the budget can't hold gets 503 with `Retry-After: 1`, partway through the body if it
  comes there, and the connection closes; h2 resets the stream with NO_ERROR, and
  HTTP/3 sends STOP_SENDING. A WebSocket is promised the bytes it holds of a message
  ([WebSocket](#websocket))
  ([decision](decision-history.md#a-gathered-body-is-promised-its-bytes-as-they-arrive)).
- `out.peer()`: the connection's address and port. On Linux the first call for a
  connection makes a `getpeername`, and the rest, on later requests and h2 streams,
  read the address kept from it, 20 bytes a descriptor in blocks of 1,024 that every
  worker shares, allocated only once a program calls it, until the loop closes the
  socket; on macOS and Windows each call makes one. Over HTTP/3 it's the address the
  QUIC connection's packets come from, which its handshake validated and which doesn't
  change, in every call for a request, read without a system call. An IPv4 address is
  IPv4-mapped IPv6 on every protocol and listener. `req.client(out, trusted,
  field)`: the client a trusted proxy forwarded for, with `trusted` from
  `http::network("10.0.0.0/8")`, and `field` the one the proxy writes,
  `X-Forwarded-For` by default. Behind a proxy that writes `Forwarded`, pass
  `"Forwarded"`. Only that field is read: a proxy passes on the other as the client
  sent it ([decision](decision-history.md#the-program-names-the-field-its-proxy-writes)).
  `http::format_address(text, a)` writes an address.

### Conditional requests and ranges

`http::serve_file` uses these ([Files](#files)), as `files/` shows. `api/` answers
`If-None-Match` for a note with `not_modified` alone.

- `req.not_modified(etag, modified)`: whether a `GET` gets 304. `If-None-Match`
  first, else `If-Modified-Since`.
- `req.range_of(size, etag)`: the one byte range asked for, with 206, 416, or
  200 for the whole (for example when `If-Range` names another entity tag).
- `out.content_range(start, end, size)`: writes `Content-Range`.

### Parts

The checks and writers the helpers above are made of, for a program or a framework
that answers in its own shape
([decision](decision-history.md#every-convenience-is-a-composition-of-public-parts)).

- `req.has_type(want)`: whether `Content-Type` is `want`, the check
  `require_type` answers 415 for. `req.negotiate(offers)`: the index of the
  offer `Accept` prefers, or -1, the choice `accept_or_406` answers 406 for.
- `http::known_method(method)`: whether RFC 9110 defines the method, or it's PATCH;
  a server answers another with 501. `http::is_routable(path)`: whether a path has no
  dot-segment and no escaped control byte, which `router` checks.
  `http::same_segment(lit, seg)`: whether a pattern's literal segment matches a
  path's, still encoded.
- `http::field_in(fields, name)`: a field's value in field lines, as trailers or a
  head kept elsewhere; `field_of` reads the request's.
- `http::parse(buf, max_head, max_body, max_line, max_fields)`: the request head at
  the start of `buf`, and 200, `INCOMPLETE`, or the status to refuse it with, as for a
  head a program kept and reads again.
- `req.forwarded_client(peer, trusted, field)`: `client` for a peer the program
  already has, with the same default `field`.
- `out.minor == http::H2_MINOR` on an HTTP/2 stream, where `upgrade` answers 501.
  `out.switched()`: switches the stream to an upgraded protocol's bytes, once a
  101's head the program wrote itself is whole.
- `r.unrouted()`: the status `otherwise` answers a request no route took, 501,
  400, 204, 405, or 404; a 204 or 405 carries `r.allow` in `Allow` when it isn't
  empty. `http::unrouted(method, path, routable, allow)`: the same status for a
  router of the program's own, from the method, the path, whether `is_routable`
  holds for it, and the methods of the routes whose path matched.
- `http::field_at(fields, pos)`: the field line at `pos`, its name and value, and
  where the next starts, for walking fields. `http::same_name(a, b)`: whether two
  field names are the same, ignoring case.
- `http::file_tag(f)`: the `ETag` that `serve_file` sends for `f`, quoted, for a
  program that answers its 304 or 416 itself with `not_modified` and `range_of`.
- `open_precompressed`'s parts: `coding_q` weighs each coding, `open_file` opens each
  copy, the fresher by `f.modified` is kept, and `http::close_file(f)` closes a file
  passed over. A `File` the program makes this way sets `coding` to the copy's
  `Content-Encoding` and `vary` to true, which `serve_file` then sends.
- Compression's parts, which `respond_compressed` composes: `req.coding_for(c)`,
  the coding the response takes; `req.coding_q(coding)`, the weight
  `Accept-Encoding` gives a coding, in thousandths; `http::compressible(type)`,
  whether a body of that type is worth compressing; `http::coding_field(coding)`, its
  `Content-Encoding` line; and `http::compress_whole(data, out, coding, c)`, which
  appends `data` compressed. `begin_compressed`, for a response sent in pieces, adds
  `http::take_compressed(z, coding, c)`, which takes an encoder for `coding` from the
  worker's pool into a `Compressed` that holds none, and resets it, for a head the
  program writes itself; `send_compressed`, `end_compressed`, and
  `release_compressed` then work as after `begin_compressed`.
- `http::status_line(status)`: the status line with its CRLF, or "" for a status
  without a listed reason phrase. `http::write_body(out, fields, body, head_only)`:
  writes `fields`, which end in `Content-Length: `, the body's length, and the body.
  `http::refuse(out, status, common)`: the loops' refusal, with no body, after which
  the connection closes.
- `http::Stream` and `http::Framing`: a response's state in `out.stream`, which a test
  harness builds to call a handler without a loop.
- `out.closed_reply(sink, keep, st)`: the reply for a framework's own call to a handler
  with `CLOSED` or `DONE`, from the `out` it holds, as the loops build theirs. Nothing
  would end a wait there, so a `later` or `wait_on` finds no room. The call's writes go
  to `sink` and `keep`, and its stream is `st`, a copy of `out.stream`, so `out` stays
  as it was.
- The gather pool's parts, which `gather` composes, for a framework's own runs under the
  worker's budget. An `http::Gather` is a run and its promise: its bytes are
  `http::gathered[g.at..g.at + g.len]`, in `g.cap` bytes that never pass `g.most`.
  `http::gather_promise(g, most)` promises `g` up to `most` bytes, or returns false and
  promises nothing where the budget can't hold them, the refusal a program answers.
  `http::gather_piece(g, data, limit)` appends to a run that may hold `limit` bytes in
  all, and returns the status to answer: 200 once appended, 413 past `limit`, or 503
  where the budget can't hold the bytes, appending nothing for either. A run past its
  promise grows it as bytes arrive, to twice what it was or what the run then holds,
  never past `limit`, or to exactly what the run holds where the budget has no room for
  more; the run starts at 16 KB and doubles, up to the promise. `http::gather_clear(g)`
  frees the run and keeps the promise; `http::release_gather(g)` gives back both.
  `http::gather_head(g, req)` promises the head, rebuilt, and copies it in, or returns
  false where the budget can't hold it; `parse` reads it again, and the body's bytes
  follow through `gather_piece` with the head's length and the route's limit as its
  `limit`.

## Bodies and responses of any size

### Streaming

A handler with state is called once for each event of an exchange, below, so it can
read a body and write a response in pieces. When a route needs one:
[request bodies](patterns.md#request-bodies) and
[long responses](patterns.md#long-responses). Shown in `upload/`, and in `server/`:
`/upload`, `/echo`, `/bytes`, `/stream`, and `/upgrade`.

`st` is state of the program's own type, reset to `fresh` per request, kept in the
connection's slot. A handler that keeps none, but needs `WAKE` or `TIMEOUT`, passes
`false`, as `later/` does.

```rust
struct Upload { bytes: i64 = 0 }

thread_fn worker(cfg: http::Config) {
    let e = http::serve(cfg, Upload { .. }) { ev, st, out =>
        if ev.kind == http::REQUEST && !ev.whole {
            // The body comes in BODY pieces; answer at END.
        } else if ev.kind == http::REQUEST || ev.kind == http::END {
            st.bytes += ev.data.len;
            var text: u8[..24] = [];
            format(text, st.bytes);
            out.respond(200, "text/plain", text);
        } else if ev.kind == http::BODY {
            st.bytes += ev.data.len;
        }
    };
    http::report(e);
}
```

| Event | When |
|---|---|
| `REQUEST` | Head parsed, in `ev.req`. With `ev.whole`, the body is in `ev.data`, as it always is when it fits in the read buffer with the head, but for [`Config.head_first`](#clients-a-handler-knows). |
| `BODY` | A piece of a longer body, decoded if chunked, up to `Config.max_body`, on HTTP/3 at most `http::H3_BODY_MAX` bytes, with chunk size lines of up to `http::MAX_CHUNK_LINE` bytes, as for `body`. |
| `END` | The body is complete. Request trailers are in `ev.trailers`, here or at a whole body's `REQUEST`; `http::field_in` finds one. |
| `MORE` | A response is open, the body has ended or was dropped (`drop_input`), and the connection has room to send. |
| `CLOSED` | The connection closed while the handler was owed a call. Release what `st` holds. `ev.status` is the status of the refusal the loop wrote in the handler's place for the exchange, or 0 when it wrote none, as for a client that left: 413 for a body past `Config.max_body`, 400 for a bad chunk, 408 for a body that stopped coming, and 500 for an h2 or HTTP/3 stream the handler left unanswered, as after `drop_input`, or at `END` on HTTP/3. HTTP/1.x's 500 for a request left unanswered owes no `CLOSED`. On h2 and HTTP/3 `CLOSED` comes just before the refusal is written; on HTTP/1.x, as the connection closes after it. |
| `WAKE` | A message came to the address `later` returned: its bytes in `ev.data`, its tag in `ev.tag`. ([Answers that wait](#answers-that-wait)) |
| `REPLY` | A message came to the address `later_reply` returned, rather than to the exchange's own: as `WAKE` otherwise. |
| `TIMEOUT` | `later`'s time limit passed first. |
| `DRAINED` | An upgraded connection's output that `after_drain` asked about has reached the socket. ([WebSocket](#websocket)) |
| `WORKER` | Mail came to the worker's own address, `http::worker_address()`: its bytes in `ev.data`, its tag in `ev.tag`. It belongs to no exchange. ([Worker addresses](#worker-addresses)) |
| `STARTED` | The worker's loop has started: once per loop, before the handler sees any connection or request, as `WORKER` otherwise, with no bytes and tag 0. `http::worker_address()` is valid from here in a loop with a box. ([Worker addresses](#worker-addresses)) |
| `DONE` | With `Config.log`, the response is whole: `ev.status`, `ev.sent` bytes, and `ev.ms` from the head's first byte, for an access log. `ev.req` is the request only when it was answered at `REQUEST`. |

- `out.begin(status, length)` opens a response: `Content-Length`, or chunked
  for -1. HTTP/1.0 then closes at the end.
- `out.send(bytes)` writes a piece. `out.end()` ends it;
  `out.end(trailers)` adds trailer fields to a chunked one, and on h2 and
  HTTP/3 to any response with a body, as a HEADERS frame after its DATA, as gRPC's
  `grpc-status` needs. HTTP/1.1 drops them from a response with a `Content-Length`.
- `out.cut()` ends a begun response as failed, as a proxy does when its backend
  fails partway, so the client doesn't take what it got for the whole response.
  HTTP/1.1 closes the connection once what was sent has gone, without a chunked body's
  last chunk, and over TLS without close_notify, so a client that reads to the close
  and checks for close_notify (RFC 8446 §6.1) can tell a truncation (since v0.8.22).
  Any TLS connection that closes with its HTTP/1.x response unfinished, as after a
  `MORE` that does nothing, a file that ends early, or at the end of a stop's
  `grace_ms`, ends without close_notify too; an upgraded one closes as any other. On
  h2 and HTTP/3, the stream is reset (`INTERNAL_ERROR`, `H3_REQUEST_CANCELLED`): what
  the stream holds unsent is dropped, and the connection carries on. After an upgrade
  it is `end`. On HTTP/1.x, a response with a `Content-Length` that has all its bytes
  looks whole whatever ends it, and so does one that ends with the connection, as on
  HTTP/1.0, to a client that doesn't check for close_notify, or without TLS (since
  2026-12-20).
- The loop calls `MORE` only while the client takes what it's sent, so a slow client
  can't make the worker hold a whole response. A `MORE` that neither sends, ends, nor
  waits closes the connection. The client has fallen behind once the output queued for
  it passes the write buffer, on `serve_epoll`, or `Config.max_queued`, on `serve`.
- A response before the body has arrived drops the rest, up to `Config.max_drain`,
  then closes.
- `out.drop_input()` gives up the rest of the request's body, so that a response can
  go out while an upload still comes, as a proxy's does when its upstream answers
  early. The handler gets no more `BODY` or `END`, and `MORE` comes as the connection
  has room, from the call on, as for a body that has ended. On HTTP/1.x the connection
  closes after the response, and what the client sends meanwhile is read and thrown
  away until `Config.max_drain` bytes of it have gone: reading then pauses, and a
  client that writes its whole upload before it reads stalls once the socket buffers
  fill, until `Config.write_ms` ends it. After the response, the linger reads another
  64 KiB and what's left of `max_drain`, on the wire. The whole response reaches only a
  client that stops sending within those: one still sending when the response ends, or
  past them, can lose its tail to the close's TCP reset
  ([known issue](known-issues.md#a-dropped-uploads-client-must-stop-sending)). On h2
  the stream's DATA is counted against
  the connection's window and thrown away, the stream's window isn't opened again,
  and, if the client hasn't ended it, the stream is reset with `NO_ERROR` after the
  response. A handler that drops the body and answers nothing gets 500. Call it
  before `begin`, so that the head says `Connection: close`; a 100 Continue not yet
  sent then isn't, though one sent before a body gathered for `REQUEST` has gone. A
  body dropped while `send_file`'s file goes gets `MORE` after the file, with no `BODY`
  or `END`. It applies to a request's body, not to an upgraded connection's bytes:
  don't call it with `upgrade`. On HTTP/3 the client is told to stop at once, with
  `STOP_SENDING` of `H3_NO_ERROR`, unless its whole request was read; what still comes
  is thrown away unread, so a body that then doesn't match its content-length is no
  error, and gives the connection its credit back but not the stream. The response goes
  on, also past a client's `RESET_STREAM` that answers, and the connection stays
  ([decision](decision-history.md#a-handler-may-drop-a-requests-body)).
- A plain HTTP/1.x client that shuts its sending side after its requests, as OpenBSD's
  `nc -N` does, gets the responses its handler writes at once, whole or at `MORE`, and
  the connection closes after the last; one that doesn't read is closed after
  `Config.write_ms`. So does one that shuts its side partway through a body its
  handler dropped (`drop_input`). An h2c client that shuts its side gets what is already
  written and what streams under way write at `MORE`. Anything else takes the shutdown as the client gone once the loop
  sees it, and the handler gets `CLOSED`: a response that waits (`later`,
  `wait_socket`), whose deferred answer is lost when the loop sees the shutdown before
  the answer is ready, an upgraded connection, a body still to come, and TLS. Node and
  nginx do the same; Go's `net/http` sends a deferred answer too.
- `Expect: 100-continue` gets `100 Continue` unless the handler answers at `REQUEST`. Over
  HTTP/3 it does only with [`Config.head_first`](#clients-a-handler-knows).
- `req.upgrade_of()`: the protocol asked for, such as `websocket`.
  `out.upgrade(protocol)` answers 101. After that, bytes come as `BODY`,
  `http::send` writes them raw, and `http::end` closes. `BODY` keeps coming while the
  exchange waits with `later` ([answers that wait](#answers-that-wait)), unless the
  wait holds them: `out.hold_input()`, in the call that began the wait or in any call
  while it stands, as at `BODY`, makes it hold the client's bytes back, as any other
  exchange's wait does, and they come as `BODY` after its `WAKE` or `TIMEOUT`. A proxy
  whose upstream can't take more holds them until `wait_socket` says it can, and past
  about a read buffer's worth, the client's sends wait in the socket instead of in the
  proxy's memory. The next wait takes them
  again unless it holds them too; a `later` while the exchange waits, a second in the
  call or one at `BODY`, keeps the hold, as it keeps `take_input`'s. `hold_input` pauses
  a request's body that a wait takes the same way
  ([answers that wait](#answers-that-wait)). `upgrade` answers at `REQUEST`, or at the `WAKE` or
  `TIMEOUT` of a wait that began there, once the request's body has ended, as a proxy
  answers after its upstream's 101: the bytes the client sent meanwhile then come as
  `BODY` too.
  [WebSocket](#websocket) is built on this.

### WebSocket

Shown in `server/`: `/ws` echoes each message, as HttpArena's echo-ws profiles ask.

RFC 6455, in the optional module `http.websocket`. Its handshake's SHA-1 comes from
goose-hash, which a program that imports the module declares in its root file:

```rust
import http from "github.com/kaitk/goose-http@<tag>";
import hash from "github.com/kaitk/goose-hash@v0.0.10";
import http.websocket;

struct St { ws: http::WebSocket = http::WebSocket { limit: 1 << 16, .. } }

thread_fn worker(cfg: http::Config) {
    let e = http::serve(cfg, St { .. }) { ev, st, out =>
        if ev.kind == http::REQUEST {
            ev.req.ws_upgrade(st.ws, out);
        } else {
            ev.ws_read(st.ws, out) { op, data, o => o.ws_send(op, data); };
        }
    };
    http::report(e);
}
```

- `req.ws_upgrade(st.ws, out)` at `REQUEST`: answers a `GET` that asks for
  `websocket` with 101 and `Sec-WebSocket-Accept`, computed for this request, and
  returns true; the connection then carries frames into `st.ws`. Otherwise it answers
  and returns false: 426 with `Upgrade: websocket` to a request that doesn't ask for
  it, 426 with `Sec-WebSocket-Version: 13` for another version, 400 for another method
  or a `Sec-WebSocket-Key` that isn't 16 bytes in base64, and 501 on an h2 stream.
  `req.ws_upgrade(st.ws, out, protocol)` names a subprotocol in
  `Sec-WebSocket-Protocol`: one of those the client offered, which
  `req.field_of("sec-websocket-protocol")` gives.
- A WebSocket is promised bytes of the worker's gather budget
  ([Helpers for APIs](#helpers-for-apis)) only while it holds part of a message: the
  fragments of one, or a frame split across reads. Then it's promised what it holds,
  the promise doubling as it fills, up to `limit` and 131 bytes: a message at the limit
  and a control frame not yet whole after it. It gives the promise back once the
  message is whole. A frame that arrives whole holds nothing, so idle connections and
  small messages cost no budget, and a worker holds as many WebSockets as
  `Config.max_conns` allows. A message the budget can't hold closes its connection with
  1013 (Try Again Later), in a Close first, when its run must grow, which can be partway
  through it.
- `ws_upgrade` is two parts, for a program that answers a refusal in its own shape.
  `req.ws_check(out.minor)` answers nothing and returns the status, `ws_upgrade`'s
  101, 426, 400, or 501; for 101, the request's `Sec-WebSocket-Key`; and otherwise the
  fields the refusal must carry, whole lines ending in `\r\n`, which a 426 needs.
  `out.ws_switch(key, protocol)` then writes the 101 and switches the
  connection. It leaves out a `protocol` that isn't a valid field value, where
  `ws_upgrade` answers 400; neither checks that the client offered it, which is the
  program's choice. Here in a function the handler calls:

  ```rust
  let status, key, fields = req.ws_check(out.minor);
  guard status == 101 else {
      out.start(status);
      out.buf.append(fields);
      out.finish(http::JSON, "{\"error\":\"no_websocket\"}");
      return;
  }
  out.ws_switch(key, "");
  ```

- `ev.ws_read(st.ws, out) { op, data, o => }` with every later event: at `BODY`
  it reads each frame the bytes complete, all those that arrived together in one call,
  and calls the block with each whole message, `op` `http::WS_TEXT` or
  `http::WS_BINARY`. A message in fragments comes joined. `data` lasts until the block
  returns. At `CLOSED` it gives back what `st.ws` holds; other events, such as `WAKE`,
  are the handler's.
- `ws_read` is `http::ws_take(bytes, st.ws, out) { op, data, o => }` at `BODY`, which
  takes the connection's next bytes from wherever the program holds them, and
  `http::ws_release(st.ws)` at `CLOSED`.
- Without the program, a ping gets its pong, and the client's Close gets a Close with
  the same code, after which the connection closes. A frame the protocol forbids
  closes it with 1002 (unmasked, an RSV bit set, an unknown opcode, a control frame in
  fragments or longer than 125 bytes, a continuation out of place, a bad close code),
  text that isn't UTF-8 with 1007, and a message longer than `WebSocket.limit`, 64 KiB
  by default, with 1009, and one the gather budget can't hold with 1013, each with a
  Close first. A frame's length is checked from its head, before its payload arrives.
- `out.ws_send(op, data)` sends a message in one frame, at any event of the
  connection's, such as `WAKE` for one from another thread. Text must be UTF-8.
- `out.after_drain()`, after `send` or `ws_send` on an upgraded connection, asks
  for one `DRAINED` once that output has reached the socket, not the peer. A publisher
  sends its next bounded batch there, which may call `after_drain` again; a slow
  client then holds one batch, not a growing queue. It returns false with nothing
  sent since the last request, which stays pending, or without an open upgraded
  stream. A `later` wait stays armed meanwhile, and a connection that fails gets
  `CLOSED` instead. Sends that don't wait for `DRAINED` aren't limited: the program
  bounds its own batches and queues
  ([broadcasts](patterns.md#broadcasts-to-upgraded-connections)).
  `examples/drain.goose` sends one 8 KiB batch per `DRAINED`.
- `out.ws_close(st.ws, code, reason)` starts the close: 1000 and no reason by
  default. Messages that arrive after are dropped, and the connection closes when the
  client's Close comes, or after `Config.idle_ms`.
- On a TLS listener ([HTTPS](#https)) the same handler serves `wss://`: the frames
  travel inside TLS like any upgraded bytes.
- No extension, such as permessage-deflate, is negotiated, so a frame with an RSV bit
  set is a protocol error. Autobahn's test suite passes but for its extension
  sections, which aren't run (`scripts/test-autobahn.sh`).

### Files

Shown in `files/`, and in `server/`: `/files/NAME` serves the directory in `FILES`, and
so does `/static/NAME`, as HttpArena's static profiles ask.

- `http::open_file(path)`: opens a regular file, or 404 or 403.
- `req.open_precompressed(path)`: the same, or in its place `path.br`,
  `path.zst`, or `path.gz`, whichever the request's `Accept-Encoding` weighs highest,
  and not older than `path`. `serve_file` then adds `Content-Encoding`, `Vary`, and an
  `ETag` of the copy's own. Dynamic gzip, deflate, and zstd use the optional
  `http.compression` module, as [`compress/`](../examples/compress/compress.goose) shows;
  `serve_file` does not compress a file on the fly.
- `req.serve_file(out, f, http::content_type_of(path), st.file)`: answers `GET`
  or `HEAD` with 200, 206, 304, or 416, with `ETag`, `Last-Modified`, and
  `Accept-Ranges`.
- `out.send_file(st.file)` at each `MORE` until false, then `out.end()`.
  With a `Content-Length` of 64 KB or more, it hands the file to the loop, which sends
  it without copying it through the program: `sendfile` on the epoll loop and the
  emulated ring, splice through a pipe on io_uring, and `TransmitFile` on IOCP. Client
  editions of Windows run two `TransmitFile` calls at a time across the system, so many
  downloads at once may queue there. A smaller file, which one read and a send serve
  faster, and a chunked response read up to 64 KB with `pread` per call. On
  `serve_epoll`, a `WAKE`, `REPLY`, or `TIMEOUT` can be lost only while a file handed
  to the loop hasn't gone: while the socket hasn't taken the file, or the bytes queued
  before it. Buffered output without such a file keeps the event. A lost event's wait
  gives back its timer and `later_reply` address as at a return; the exchange's own
  address is `STALE` until the next `later`, so the handler starts a fresh `later` or
  `later_reply` at the next `MORE` rather than `wait_on`. `send_file` hands the file
  over and returns false at once, so a response that waits after a file waits from the
  `MORE` that comes once the file has gone, not in the call that handed it over
  ([known issues](known-issues.md#serve_epoll-loses-a-waits-event-while-a-file-waits-for-the-socket)).
- `http::close_body(st.file)` at `CLOSED`.
- `req.serve_cached(out, path, content_type, budget, st.file)`: answers as
  `open_precompressed` and `serve_file` do, from the worker's cache: files of up to
  128 KB over TLS, h2, and HTTP/3, and up to 64 KB over plain HTTP/1.1, are read in
  once, while the cache holds at most `budget` bytes, and sent whole in the request's
  turn. The workers share one copy of each version of a file, and `budget` bounds what
  each worker's cache holds of them. Each request stats the files it tries, and reads a file again when its size,
  modification time, or inode changed. On Linux, the worker watches those files and
  their directories with one inotify instance that the workers share, which the loop
  checks once a pass, and a request stats
  again only after a change (one read in the pass after the loop's wait can bring a
  request answered from the last stat, up to one pass late); the
  paths it watches take up to another `budget` bytes. Where the watch can't be set up
  for a limit of the system, such as `fs.inotify.max_user_instances`, the requests stat
  their files and the process says so once on stderr. A copy found
  missing isn't looked for again until its original changes. Larger files, and files
  past the budget, come from the disk, with `send_file` at each `MORE` as above.
  Returns 200, or 404, 403, or 500 with nothing answered
  ([decision](decision-history.md#a-program-can-keep-small-files-in-a-workers-cache-that-follows-the-disk)).
- `http::file_pass()`: checks the inotify watch for changes, as the loop does after each
  wait. A program that calls `serve_cached` without a loop, such as a test, calls it
  between requests so the next one sees a file changed before it.
- `http::file_path(dir, name, path)`: appends to `path` the file in `dir` that `name`
  names, such as a route's `*name` parameter, decoded. False for a bad escape or a
  path that would leave `dir` lexically, which `http::is_safe_path` checks: it
  rejects `.` and `..` segments, an empty segment other than the last, NUL,
  backslashes, and colons, escaped or not. The check is lexical only: opening the
  path follows symlinks, so a link inside `dir` that points outside it is served,
  as nginx and Go's `http.FileServer` do by default
  ([decision](decision-history.md#a-program-can-keep-small-files-in-a-workers-cache-that-follows-the-disk),
  which rejected opening relative to a root descriptor). False for an escaped `/`
  too, so that a name's directories are the segments a route's pattern sees. An
  empty `dir` is the working directory.

## Answers that wait

A handler with state can hand a request to another thread, or wait for a timer, and
answer later without blocking its worker. How to shape that work, with a diagram of
`later/`: [slow work](patterns.md#slow-work). Shown in `later/`, and in `server/`:
`/later` and `/events` wait for a lane with a timer table of its own
(`server/backend.goose`), with `MAIL_SLOTS` set, as does `/upgrade?delay=D` once
upgraded, and `/delay/MS` waits for a timer.

`Config.mail_slots` and `Config.max_waiting` turn waiting on; both are 0 by default, and
then a loop opens no box and arms no timer: no `later` has room to wait.

```rust
// At REQUEST: the reply's address, with a time limit the handler must give. With no
// room to wait, later says so at once, and the job isn't sent.
let job = Job { reply: out.later(5000), .. };
guard out.stream.waiting && http::lane_send_value(lane, JOB, job) == http::SENT
else { out.respond(503, "text/plain", "busy"); return; }

// At WAKE: ev.data and ev.tag are what the lane sent to reply.
// At TIMEOUT: the limit passed first; answer 504.
```

- `out.later(ms)` makes the exchange wait for a message to the address it
  returns, then calls the handler with `WAKE` or `TIMEOUT`. After `begin`, or at
  `MORE`, it pauses an open response, for Server-Sent Events and long polling. A call
  that writes a whole response doesn't wait.
- `later` books the wait's timer when it's called. A worker holds at most
  `Config.max_waiting` exchanges waiting at once; past it, or with waiting off,
  `later` finds no room, and the exchange doesn't wait: `out.stream.waiting`
  is false after the call, and the address returned takes no message. The handler
  answers then, as one that can't hand its work on does, with 503 rather than the 504
  of a time limit. One that ignores it and answers nothing gets 500, as any handler
  that answers nothing, and an open response whose `MORE` neither sends nor waits
  closes, so a wait asked again without room is never called again and again
  ([decision](decision-history.md#later-books-its-timer-in-the-call-and-a-reply-has-an-address-of-its-own)).
- `later` at `CLOSED`, or at `DONE`, finds no room too: the exchange is over, and
  nothing would end its wait. `out.stream.later` is still the address it had, for a
  handler's table of exchanges.
- `out.wait_on()` waits again until the limit the wait was booked with, to the
  microsecond, and returns the exchange's address, as `later` does. The timer stays
  booked through the `WAKE` or `REPLY` call, so a handler woken by mail that wasn't
  what it waited for waits on without moving its limit, however often it's woken; a
  `later` there starts a new limit. An exchange whose limit has passed, at `TIMEOUT` or
  at mail the loop took before its `TIMEOUT` came, or that hasn't waited, finds no
  room: `out.stream.waiting` is false after the call, and the handler answers as at
  `TIMEOUT`; one that doesn't gets 500 for a request whose body has ended and whose
  response hasn't begun. The refusal ends the wait in the call: its timer, its sockets
  on `http::serve`'s ring, and `later_reply`'s address go back, so a wait the handler
  starts next in the call is a new one, and the old reply address is `STALE`. On an
  upgraded exchange, a `wait_on` at `BODY` or `DRAINED`
  after the limit ends the wait there, and no `TIMEOUT` follows.
- `out.later_reply(ms)` is `later`, but returns an address of the wait's own, for a
  job's reply: mail to it calls the handler with `REPLY`, and mail to the exchange's
  address, as a publisher's wake, still comes as `WAKE`, so neither is taken for the
  other. The reply's address stays live while the exchange waits, through `WAKE` and
  `REPLY` while the handler calls `wait_on` or `later` again: a handler woken during
  the wait waits on for the reply, and a reply can come in pieces. `TIMEOUT`, the end
  of the wait, and the next `later_reply` make it stale, so a reply too late for its
  wait returns `STALE`, and one already queued is dropped, rather than reach the next
  wait. So a handler woken during a reply wait waits on with `wait_on`, not
  `later_reply`: that asks for a new reply, and the job's own then finds its address
  `STALE`.

```rust
// At REQUEST, a stream that has given out.stream.later to a publisher asks a lane.
let job = Job { reply: out.later_reply(5000), .. };
guard out.stream.waiting && http::lane_send_value(lane, JOB, job) == http::SENT
else { out.respond(503, "text/plain", "busy"); return; }

// At WAKE: the publisher's, while the job runs; wait on for the reply, in the same limit.
// Past the limit, before its TIMEOUT, it finds no room: answer as at TIMEOUT.
out.wait_on();
if !out.stream.waiting { out.respond(504, "text/plain", "timeout"); return; }
// At REPLY: ev.data and ev.tag are the job's reply.
```

- Requests pipelined behind a waiting exchange wait in the read buffer, and reading
  stops once it's full.
- A request's body waits too, unless the call that began the wait also called
  `out.take_input()`: the body's pieces then come as `BODY`, and `END` after
  them, while the wait stands. A proxy sends an upload on to its
  upstream as it comes, and waits on the upstream's socket for an answer, which may
  come before the upload ends. The wait still ends as any does: with `WAKE`,
  `TIMEOUT`, a whole response, `end`, or `CLOSED`; its limit stands in for
  `Config.body_ms` meanwhile. On HTTP/1.1 the next request waits for its end.
  `Config.max_body` still holds: a body past it gets 413, or once the response has
  begun, closes the connection, and on h2 and HTTP/3 resets the stream with `CANCEL` or
  `H3_REQUEST_CANCELLED`. On h2, the
  pieces that come after a whole response, before its last DATA goes, still come as
  `BODY`. `100 Continue` goes out as for any wait, unless the handler has begun its
  response. The next wait holds the body again unless it takes it too.
  `out.hold_input()` in any call while the wait stands, as at a `BODY` whose piece the
  upstream can't take yet, holds the rest until the wait's `WAKE`, `REPLY`, or
  `TIMEOUT`, without booking the wait again: on HTTP/1.1, past about a read buffer's
  worth, the client's sends wait in the socket instead of in the proxy's memory, and
  on h2 and HTTP/3 the stream's window bounds what's held. In one call the last of `take_input`
  and `hold_input` counts. After the wait, the rest comes in order as `BODY` to a
  handler that waits again with `take_input`, or goes on without waiting or answering
  in full; a whole response then drops it, as an early answer does. A `BODY` can't be
  taken in part: one released after a hold may be as large as the read buffer on
  HTTP/1.1, the stream's window (`Config.h2_stream_window`) on h2, or
  `http::H3_BODY_MAX`, 65,535 bytes, on HTTP/3, so a proxy whose
  upstream takes only part of it keeps the rest, and that is its memory per stream. Two
  edges: on HTTP/1.1, the piece that ends a Content-Length body is followed by `END`
  in the same pass, held or not, and on h2 the DATA held comes as one `BODY`, which
  the stream's window bounds, since held DATA gets the client no stream credit. The
  connection's credit still goes back, so other streams move, and `Config.max_body`
  is still checked as DATA arrives. On HTTP/3 no `BODY` is longer than
  `http::H3_BODY_MAX`, whether the body was held, gathered, or neither, though the
  stream's window holds 1 MiB, and `later` or `hold_input` at one holds the next: the
  limit is h2's default stream window, so a buffer that takes what h2 releases there
  takes this. A whole body, `REQUEST` with `ev.whole`, isn't cut. A held body gives back neither
  credit until the handler takes it, so held uploads that fill the connection's
  window, 2 MiB at first, stop that client's other uploads. A body that
  fits the read buffer with its head, on h2 `Config.max_head` and half the
  stream's window, or on HTTP/3 `Config.max_head`, is gathered before `REQUEST` as ever, so `take_input` matters for a
  longer one
  ([decision](decision-history.md#a-wait-may-take-a-requests-body)).
- An upgraded connection is read while it waits, unless the wait holds its bytes
  (`hold_input`): the client's bytes still come as `BODY`, and the handler can answer
  them with `http::send`, then `WAKE` or `TIMEOUT` comes when the reply or the limit
  does. A `later` at `BODY` starts the limit again, and `http::end` stops the wait and
  closes. A client that closes meanwhile gets the handler `CLOSED`, and the reply then
  finds the address `STALE`.
- A plain HTTP/1.x client that shuts its sending side while its exchange waits gets no
  answer once the loop sees the shutdown before the answer is ready: it takes the
  client as gone, the handler gets `CLOSED`, and the reply finds the address `STALE`,
  as Node and nginx do; Go's `net/http` answers. The loop sees it only after the bytes
  before it, so a client whose pipelined requests fill the read buffer may still get
  every answer; neither is to be counted on. An answer written at `REQUEST` still goes
  ([handler](#handler)).
- A send to an exchange that no longer waits returns `STALE`. A message already
  queued or in flight when the wait ends can still be dropped by the loop. At stop,
  a waiting exchange gets `Config.grace_ms`, then `CLOSED`.
- An ended exchange's address, or an old `later_reply` address, stays stale until its
  slot has drawn 2^43 − 2^20 numbers counted from the address's own; then it can reach
  the exchange that waits in that slot. Each `later_reply` while the exchange lasts
  draws one of them, so less of that time is left once the exchange ends. A slot is an
  HTTP/1.x connection's place in the worker, or an h2 or HTTP/3 stream's, and all are reused.
  Each request on an HTTP/1.x connection, each h2 or HTTP/3 stream, and each `later_reply` that
  waits draws one number from its slot, in a loop with a box: a refused `later_reply`
  draws nothing, nor does any exchange without a box. Other slots' traffic and the
  order connections close don't count. At a million draws a second in one
  slot, its numbers come round after about 102 days; at 100,000, 2.8 years; at
  10,000, 28 years; at 1,000, 279 years. So drop an address once its exchange gets
  `CLOSED` or a send to it returns `STALE`, rather than keep it
  ([decision](decision-history.md#each-slot-counts-its-own-exchange-and-reply-keys)).
- The exchange's address is `out.stream.later` from its first call to its last, over
  HTTP/1.1, h2, and HTTP/3, and no other exchange of the worker has its key in that
  time, so a worker's own table of exchanges can be keyed by it. Without a box, the next exchange in the slot can get an ended exchange's key at once:
  no mail reaches it, since sends to those addresses return `STALE`, but a table keyed
  by the address must drop the entry once the exchange answers or gets `CLOSED`.
- `http::mail_live(address)` tells any thread whether the box accepts that key now,
  so a lane can skip work for a client that is no longer waiting. It is a snapshot:
  a later send can still return `STALE`. The key stays live through `WAKE` while the
  handler calls `later` again, so a reply can go in pieces back to back; it is
  cleared once the handler returns without waiting, and before `TIMEOUT` or
  `CLOSED`. After an upgrade a `TIMEOUT` is a tick that ends nothing, so the
  exchange's key stays live through it as through `WAKE`; `later_reply`'s doesn't.
- A thread owns a box: `http::mail_open(slots, size)`, which returns the box
  and an `http::Error`, `http::mail_wait(box, ms)`, `http::mail_take(box) { key, tag, bytes => }`. `http::mail_send(address, tag,
  bytes)` returns `SENT`, `FULL` (no slot free), `TOO_LONG` (longer than a slot), or
  `STALE` at once, from any thread, and never blocks. `http::mail_slot_size(address)`
  gives a sender the box's slot size, or -1 for a `STALE` address, a stopped box
  included; `mail_live` is false for a stopped box too.
- `http::mail_wait(box, ms)` spins for a few microseconds before it sleeps, so a
  thread that answers mail a sender waits on answers sooner. A thread nobody waits on,
  such as an access log's writer, calls `http::mail_wait(box, ms, false)`, which sleeps
  at once and leaves the CPU to the workers that share it.
- `http::mail_stop(box)` stops a box, from any thread. The stop is a flag in the box,
  not a message, so a full box can't refuse it, and it wakes the owner's `mail_wait`.
  From then on, sends return `STALE`, and what the box already holds is still taken.
  Once the box is stopped, `mail_wait` returns at once on every call, `false` when
  nothing is pending, so a lane's loop ends on `http::mail_stopped(box)`. In the
  owner, `mail_stopped` is true once the box is stopped and holds nothing, or is
  closed. It first waits out a send in flight across the stop, so a job sent before
  the stop is never left behind. A second stop does nothing.
- A box's slot count is a power of two of at least 2. `mail_open` refuses any other
  count with `EINVAL`, including 1: the ring tells a full slot from a free one by its
  sequence number, which takes at least two slots.
- `http::mail_send_value(address, tag, v)` sends a flat value, such as a struct
  holding the reply's address, as its `to_bytes` image, and `http::mail_value(bytes,
  v)` reads it back into `v`, verified by `from_bytes`, or returns false. A limited
  array's image takes its whole capacity: size the box for that.
- `http::timer_table(n)`, `http::arm`, `http::cancel`, and `http::expire` are the
  loops' timers, for a worker's own. `t.expire_at_most(now, most)` fires at
  most `most` of the due ones and leaves the rest due.
- Generic boxes can opt into key tracking with
  `http::mail_open(slots, size, waker, live_keys, key_shift)`. Only their owner calls
  `http::mail_mark(box, key, live)`: a nonzero key selects entry `key >> key_shift`,
  and sends require the whole key to match. Clearing an old key preserves a newer
  key in the same entry. With `live_keys = 0`, the default, any key is accepted.
- A worker's own box, which replies come to, has `Config.mail_slots` slots of
  `Config.mail_size` bytes, 256 by default. A `Config.mail_slots` that `mail_open`
  refuses stops the loop with that error.

### Shared blobs

A publisher that sends one message to many connections on several workers can encode it
once, with `import http.shared`, and mail each worker a handle, eight bytes, instead of
the message ([decision](decision-history.md#shared-blobs-carry-one-message-to-many-workers)).

```rust
let b, err = http::shared_put(body, 1);        // the publisher's reference
http::shared_retain(b, 1);                     // one for each worker it mails b.h to
// In the worker, at WAKE:
out.send_shared(b, 0, http::shared_len(b));
http::shared_release(b);
```

- `http::shared_put(data, refs)` copies `data` into a new blob with `refs` references
  and returns it and 0, or -code: `EINVAL` for `refs` below 1 or past 2^32 - 1, and
  `ENOMEM`, also past 16M blobs at once.
- `http::shared_retain(b, n)`, `http::shared_release(b)`: every reference is released
  once, the creator's included; the last release frees the blob. Hand a reference to
  another thread only through something that orders memory: a box, a queue,
  `thread_spawn`. Retain before sending, and release if the send fails.
- `http::shared_len(b)`, and `http::shared_append(b, from, to, out)`, which copies a
  range into a buffer.
- `out.send_shared(b, from, to)` sends a range on an upgraded connection, as
  `http::send` does, and `after_drain` counts it. False, sending nothing, for a range
  outside the blob, a handle that isn't a blob's, or a stream that isn't open and
  upgraded. Every loop sends the range from the blob, holding a reference until the
  socket takes it: with the output in one `sendmsg` on epoll, and in the ring's send
  on io_uring, the emulated ring, and IOCP. Only what the socket doesn't take is
  copied. Over TLS, and into a `Reply` whose buffer isn't the loop's own, the range
  is copied into the output. Deferred ranges count toward `Config.write_buffer`
  ([decision](decision-history.md#shared-ranges-go-out-from-their-blobs)).
- A handle is checked as `handle.goose`'s are: one used after its blob's last
  release, or one never put, is refused, even once its slot holds another blob,
  rather than read. A blob's bytes never change.

### Worker addresses

A publisher that serves readers on several workers can mail each worker once, rather
than one of each worker's exchanges, and let the worker wake its own readers.

```rust
// At STARTED: tell the publisher where this worker is, before any request.
// A HELLO lost to a full box would leave this worker out for good.
guard http::mail_send_value(publisher, HELLO, http::worker_address()) == http::SENT
else { write_stderr("publisher's box is full\n"); exit(1); }
// At WORKER: wake the readers this message is for, without a mailbox slot each.
for to in st.readers { to.wake(ev.tag); }
```

- `http::worker_address()` is the calling worker's own address while its loop runs,
  in a loop with a box. Mail to it calls the handler with `WORKER`, with a copy of
  `fresh` for that call, and a reply that sends nothing: keep the worker's own state
  in the worker thread's locals or globals.
- Each loop, `serve` and `serve_epoll`, with TLS or HTTP/3 or without, calls the
  handler with `STARTED` once, after its listeners and box are open and before the
  handler sees any connection or request, as it calls it with `WORKER`. The kernel
  may already hold connections for it in the listener's backlog. With
  `Config.mail_slots` or `max_waiting` 0, the defaults, the loop has no box: `STARTED`
  still comes, and `worker_address()` is an address every send finds `STALE`.
- Workers start on their own: one may serve requests before another's `STARTED`,
  so a publisher can't assume it has every worker's address until each has
  written. A send to a full box fails, as any send does: check it, since a lost
  registration isn't sent again. A handler that blocks at `STARTED` leaves its
  worker's listeners unserved until it returns.
- `http::open_connections()` is the number of client connections the worker's loop
  holds, HTTP/1.x, h2, and HTTP/3 alike, closing ones included, in its handler at
  `WORKER`, and 0 at `STARTED`; elsewhere, -1. A worker can answer a scrape of its
  counts with it.
- A handler that ignores kinds it doesn't know, as `serve(cfg)`'s does, ignores
  `STARTED`. One whose `else` takes every kind not named before it gets `STARTED`
  there too.
- `to.wake(tag)` is `http::mail_send(to, tag, "")`, but from the worker that
  owns `to` it takes no slot: the exchange gets `WAKE`, or `REPLY` where `to` is a
  `later_reply` address, once the call that asked
  returns, right after the worker's mail or at the end of the loop's pass. `STALE`
  for an exchange that doesn't wait. Past 512 wakes waiting, and from another
  thread, it's `mail_send`, and returns what that does.
- The box has one slot of keys more than `Config.max_conns`, for the worker's
  address. A key's slot has 20 bits, so a loop stops with `EINVAL` for a `max_conns`
  of 2^20 or more with a box, or past 2^20 without one; and for one below 1, which
  would accept nothing. That bound is HTTP/1.x's: h2 streams take the slots past the
  connections' and the worker's, so near it h2 has few or none, and a stream past
  them is refused with `REFUSED_STREAM`. Where a listener may speak h2, the box has one
  for each stream the connections may open at once too, up to 2^20 slots in all
  ([decision](decision-history.md#an-h2-stream-is-an-exchange)). Each slot has two keys, the
  exchange's and `later_reply`'s, 16 bytes of address space that the box commits as
  keys reach its pages.

### Lanes

A lane is the threads that do one kind of slow work, each with a box of its own. `main`
opens it before `http::run`, passes it to the workers, and stops it once `run` returns,
as `later/` does:

```rust
thread_fn counter(box: http::Box) {
    http::lane(box) { tag, bytes => /* the job */ };
}

fn main() {
    let primes = http::lane_open(http::LaneConfig { threads: 2, .. }, counter);
    http::run(cfg, primes, worker);
    http::lane_stop(primes);
}
```

- `http::lane_open(cfg, thread)` spawns `cfg.threads` threads, 1 by default and 64 at
  most, each the `thread_fn` `thread(box: http::Box)` with a box of `cfg.slots` slots
  of `cfg.size` bytes, 64 of 256 by default. `http::lane_open(cfg, a, thread)` passes
  `a` too, to `thread(box: http::Box, a: A)`. A box that fails to open ends the
  program. The `http::Lane` it returns is flat, so it crosses `thread_spawn` and
  `http::run`.
- `http::lane_spawn(cfg) { b => thread_spawn(thread, b, ...) }` is `lane_open`'s
  work: it opens each box, calls the block to start that box's thread, and keeps the id
  the block returns. It is for a package whose lane threads take other parameters than
  `lane_open` passes, as Plod's typed lanes do; a program opens its lanes with
  `lane_open`.
- `http::lane(box) { tag, bytes => }` is the thread's loop: it calls the block with
  each job, in the order sent, until the lane is stopped and its box empty, then closes
  the box. A `return` in the block doesn't compile, as in a [handler](#handler).
- `http::lane_send(lane, tag, bytes)` and `http::lane_send_value(lane, tag, v)` send a
  job from any thread to the least busy of the lane's threads, and to the others in turn
  while each is full. Each returns at once: `SENT`, `FULL` when every box is full,
  `TOO_LONG`, or `STALE` once the lane is stopped.
- `http::lane_stop(lane)` stops every box and waits for the threads, each of which
  first takes what its box holds. The stop is a flag in each box, not a message, so a
  full box can't refuse it.
- `http::lane_of(box)` is a lane of one box and no thread, for a test that plays the
  lane: the route sends to it, and the test takes the jobs with `mail_take`.
- `http::write_fd(fd, bytes)` writes all of `bytes` to a descriptor, such as 1 for
  stdout, with `write(2)`, again after a short write or `EINTR`, and returns the bytes
  written, fewer than all when an error came after some went, or `-code` when none
  did. On a blocking descriptor, as stdout usually is, it blocks while the descriptor
  does, so it's for a lane's thread, as an access log's writer, never a handler's. On
  a nonblocking one it stops once the descriptor takes no more, returning what went,
  or `-EAGAIN` if nothing did. It blocks `SIGPIPE` in the calling thread, and leaves
  it blocked, so a pipe whose reader has gone gives `-EPIPE` rather than ending the
  process. Threads the caller spawns afterwards, and processes it starts,
  inherit that mask, so call it from the lane's thread, not from `main`. Goose's
  `write_stdout` is stdio's, whose lock a thread blocked by a full pipe would hold
  through the flush at exit, which then never returns. On Windows it takes 0, 1, or
  2, and writes the process's standard handle with `WriteFile`, untranslated; another
  descriptor is `-EBADF`.

A lane thread that does work of its own between jobs, such as `server/backend.goose`'s
timers, writes the loop that `http::lane` is, with its own time limit on the wait:

```rust
while !http::mail_stopped(box) {
    http::mail_wait(box, ms);
    http::mail_take(box) { key, tag, bytes => /* the job */ };
    // the thread's own work
}
http::mail_close(box);
```

## Outbound connections

Connections the program opens to another server, such as a database: TCP, or a Unix
socket on Linux and macOS. Shown in `test/outbound/`:
`outbound_blocking.goose` for a lane's thread, `outbound_loop.goose` for a handler on
`serve_epoll` and on `serve`.

An `http::Socket` is the connection, `fd` -1 for none. A host is `localhost`, an IPv4
or IPv6 address, bracketed or not, or `unix:PATH`, whose port is ignored. The blocking
`http::connect` also takes a name, which it resolves with the system's resolver;
`http::connect_start` fails one with `ENOSYS` from `resolve`, since resolving blocks
the loop.

### On a thread without a loop

A lane's job blocks on the socket, each call up to a time limit in milliseconds, -1 for
none:

```rust
let s, e = http::connect("127.0.0.1", 5432, 5000);
guard e.code == 0 else { /* e.call, e.code: ECONNREFUSED, ETIMEDOUT, ... */ }
let sent = s.send_all(request, 5000);
let n = s.recv(buf, 5000);   // bytes into buf; 0: the server closed
s.hangup();
```

- `http::connect(host, port, ms)` returns the socket, connected, or `Socket { fd: -1 }`
  and an `http::Error`: `connect`'s `ECONNREFUSED`, `ETIMEDOUT` past `ms`, and the like,
  or `connect_start`'s. A name is resolved first, within `ms` too: `resolve`'s `ENOENT`
  for a name with no address, `EAGAIN` for a lookup that failed for now, or `ETIMEDOUT`
  past `ms`. With a limit, the lookup runs on a thread of its own, which the call stops
  waiting for at the limit and which ends alone when the resolver gives up. Its
  addresses are tried in the resolver's order, up to 8, all within `ms`, and the error
  is the last one's.
- `http::resolve(host, ms)` returns a name's addresses, `http::Address[>..]`, without
  connecting, for a lane that looks a name up for a worker's loop, whose
  `http::connect_start(address, port)` takes each. An address or `localhost` is its
  own, without a lookup. Its errors are `connect`'s for a name, and `EINVAL` for text
  that can't be one. `http::format_address(text, a)` writes one as text.
- At most `http::RESOLVE_THREADS` (64) lookups with a limit, `resolve`'s and
  `connect`'s, run at once in the process, those whose calls timed out included: past
  them, a lookup fails with `EAGAIN` at once. A resolver that hangs thus leaves 64
  threads at most behind calls that timed out, and a caller treats the `EAGAIN` as a
  failed lookup. A call with no limit (`ms` -1) looks up on its caller's thread,
  uncounted, and blocks it until the resolver answers.
- `s.send_all(data, ms)` sends all of `data` within `ms` in all, and returns an
  `http::Error` whose code is 0, `ETIMEDOUT`, or the send's, such as `EPIPE` once the
  server has closed.
- `s.recv(buf, ms)` waits up to `ms` for bytes and puts up to `buf.len` into
  `buf`: how many, 0 once the server has closed its side, `-ETIMEDOUT`, or `-code`.
- `s.hangup()` closes the socket and sets `s.fd` to -1; it does nothing for a
  socket already closed.

### On the worker's loop

A handler with state on `serve_epoll`, or on `serve`, drives a socket without blocking:
the worker that
asked owns it, and the exchange waits for it as it waits for mail
([answers that wait](#answers-that-wait)), so `Config.mail_slots` and
`Config.max_waiting` must turn waiting on:

```rust
// At REQUEST:
let s, e = http::connect_start("127.0.0.1", 5432);
guard e.code == 0 else { /* refused at once, or a host it can't take */ }
st.s = s;
guard out.wait_socket(st.s, http::WRITABLE, 1000).code == 0 else {
    st.s.hangup();                  // EAGAIN: no room to wait, and no WAKE comes
    out.respond(503, "text/plain", "");
    return;
}

// At WAKE, with ev.tag == http::SOCKET_READY:
let c = st.s.connected();           // once, after the connect's WAKE
let n = st.s.send(query);           // what the socket took, or -EAGAIN
let n = st.s.recv(buf);             // what it held, 0, or -EAGAIN
guard out.wait_socket(st.s, http::READABLE, 1000).code == 0 else { /* as above */ }

// At TIMEOUT: the limit passed first. At CLOSED: st.s.hangup().
```

- `http::connect_start(host, port)` starts a connect and returns the socket without waiting.
  Its connect may still be going on; an `http::Error` for a host it can't take, or a
  connect that failed at once, which a refused one on loopback can be.
- `out.wait_socket(s, events, ms)` makes the exchange wait, after this call to
  the handler, until `s` is ready for `http::READABLE`, `http::WRITABLE`, or both, or
  for at most `ms`. The handler is then called with `WAKE`, whose `ev.tag` is
  `http::SOCKET_READY`, or with `TIMEOUT`. A message to the exchange's address ends the
  wait too, as after `later`. Its `http::Error` is 0, or the error of watching the
  socket, such as `ENOSYS` on IOCP, where the exchange doesn't wait and the handler
  answers. With no room to wait, as without waiting turned on, it's `EAGAIN`, the
  exchange doesn't wait, and nothing watches the socket. A call that fails leaves a
  wait the exchange already has as it was, its limit included. A socket has one wait at a
  time: on
  epoll, kqueue, and the emulated ring, a second `wait_socket` on it replaces the
  first's events and exchange.
- A wait that ends another way, by `TIMEOUT`, by mail, or at `CLOSED`, leaves the
  socket armed on `serve_epoll`'s loop: its event can still come as a `WAKE` with
  `SOCKET_READY` in the exchange's next wait, which the handler treats as "try again".
  `serve`'s ring, io_uring or its emulation, drops the socket's readiness as the wait
  ends, as the handler answers in the call that waited, and as an h2 stream that waits
  is reset or refused, so no such `WAKE` comes there.
- `SOCKET_READY` means the socket was ready: by the time the handler reads, it may not
  be, so `recv` and `send` can still give `-EAGAIN`, and the handler waits again. A
  socket closed or failed is readable, and its `recv` gives 0 or `-code`. Keep
  `SOCKET_READY` out of the program's own mail tags.
- `s.connected()`: how `connect_start`'s connect went, once the socket is writable: code
  0, `EINPROGRESS` while it goes on, or its error, such as `ECONNREFUSED`, reported
  once.
- `s.recv(buf)` and `s.send(data)` take and give what the socket has now:
  a count, `recv`'s 0 once the server has closed, `-EAGAIN` when it would wait, or
  `-code`, such as `-EPIPE`.
- The program owns the socket, and closes it with `http::hangup`: at `CLOSED`, at
  `TIMEOUT`, or when the loop returns, for one kept across requests, such as a pool's.
  A socket kept between requests is read by whichever exchange waits on it next; the
  loop reads nothing of it meanwhile.
- `http::hangup` stops watching the socket, on every loop. An exchange still waiting on
  it isn't woken by it, except by readiness the loop had already read, and gets
  `TIMEOUT` unless mail or another socket ends its wait first. The socket closes at
  once, except on io_uring while the kernel holds the socket's poll: the loop submits
  its cancel at the next wait, and the socket closes once the kernel ends the poll.
  Hang up a socket on the worker that waits on it, through the variable that owns it:
  a copy of the `Socket` keeps the fd, which by then may be another socket's.
- A socket kept for another request, as a pool keeps one, is reused only while a
  one-byte `s.recv(byte)` gives `-EAGAIN`; anything else, a byte or the
  server's close, means it can't be, and the program hangs it up. A server that closes
  it after that check fails the request it carried, which the program doesn't send
  again. goose-http keeps no pool and doesn't watch idle sockets: how many a worker
  keeps, and for how long, is the program's choice
  ([decision](decision-history.md#outbound-connections-blocking-on-a-lane-readiness-on-the-workers-loop)).

`http::serve` watches sockets on io_uring and on its emulation, which macOS always runs
and Linux runs where io_uring is blocked. On IOCP `wait_socket` fails with `ENOSYS`, and
only the blocking calls work.

### What a socket's queue holds

Three calls limit or tell what the kernel keeps for a TCP socket the program opened itself,
such as a proxy's upload to a server that doesn't read. They're for no other socket: the
loop looks after its clients'. None does anything to a direct descriptor of Linux's
(`Config.ring_direct`).

- `http::net_file_lowat(s.fd)` sets a threshold of 16 KiB on the bytes the kernel holds
  unsent (`TCP_NOTSENT_LOWAT`), for the rest of the connection. Bytes sent and not yet
  acknowledged don't count, so the socket can hold more. On Linux a send stops taking bytes
  near the threshold. On macOS only `http::WRITABLE` waits for it, and one send can take far
  more. On Windows it does nothing. An error is ignored.
- `http::net_unacked(s.fd)` is the number of bytes the socket holds that the server hasn't
  acknowledged, sent or not, so 0 means that all has arrived. Only Linux tells: it's a
  negative error for a direct descriptor and elsewhere, `-ENOSYS` on macOS and Windows.
- `http::net_reset(s.fd)` makes the next close, `s.hangup()`, abort the connection: the
  server gets a reset, and what's still queued is dropped. A plain close leaves the kernel
  sending it. It closes nothing itself, and returns 0 or a negative error.

### Reading a response

The module `http.response` reads an HTTP/1.1 response from bytes as they arrive, for a
handler that drives its own socket, such as a proxy's on the worker's loop. It makes no
system call: the program reads the socket and gives the reader what it holds, and the
reader says what it found and how many of the bytes it used. `http.client` reads its
responses with it. Shown in `test/outbound/`: `response_reader.goose` on bytes alone,
and `proxy_loop.goose`, a proxy on `serve_epoll` and `serve`.

```rust
import http.response;

// In the exchange's state: the reader, the bytes read, and how many it used.
st.rr = http::ResponseReader { head_request: method == "HEAD", .. };

// At each WAKE, after http::recv appended to st.held:
loop {
    let p = st.rr.read_part(st.held[st.used..]);
    st.used += p.used;
    if p.kind == http::RESPONSE_MORE { break; }   // recv more; at its 0, st.rr.read_closed()
    if p.kind == http::RESPONSE_HEAD { out.begin(st.rr.status as i32, st.rr.length); }
    else if p.kind == http::RESPONSE_BODY { out.send(p.data); }
    else if p.kind == http::RESPONSE_END { out.end(p.data); break; }
    else if p.kind == http::RESPONSE_ERROR { break; }   // st.rr.error: 502 before the head, http::cut after
}
```

The loop above isn't for a response to an upgrade: after a 101, bytes pass both ways
([upgrades](#streaming)), so a proxy that sends its client's `Upgrade` on handles that
head apart.

| `p.kind` | What it found |
|---|---|
| `RESPONSE_MORE` | Nothing more yet: the bytes after `p.used` are the start of a part, which the program keeps |
| `RESPONSE_INTERIM` | A 1xx head other than 101: `rr.status`, and its fields as for the final head |
| `RESPONSE_HEAD` | The final head: `rr.status`, `rr.minor`, `rr.length`, and its fields |
| `RESPONSE_BODY` | A piece of the body, decoded if chunked, in `p.data`, a view of the input |
| `RESPONSE_END` | The end of the response; `rr.keep_alive` says whether the connection may carry another request, and `p.data` holds a chunked body's trailer fields, a view of the input |
| `RESPONSE_ERROR` | A response it refuses, which `rr.error` names; it reads nothing more |

- `rr.read_part(input)` reads one part from `input`, the bytes the program holds
  that no call has used. After the final head, call it again even with nothing new: a
  body with no bytes still ends with `RESPONSE_END`. A reader serves one response;
  make a fresh one for the next.
- `rr.read_closed()` says what the connection's end means once `read_part` wants
  more: `RESPONSE_END` for a body that ends with the connection, or `RESPONSE_ERROR`,
  "closed early", for a response cut short.
- The reader copies each head into its own storage, up to `MAX_RESPONSE_HEAD` (8 KB)
  and `rr.max_fields` fields (100 by default): `rr.header(name)`,
  `rr.each_field() { name, value => }`, and `rr.head_fields()`, the field
  lines, read them: an interim head's until the next `read_part`, the final head's as
  long as the reader. `p.data`, a body piece or the trailers, is a view of the input,
  which lasts as long as the program keeps those bytes. Up to `MAX_INTERIM` (16) 1xx
  heads may come before the final one. A chunk's size line must hold at most
  `MAX_CHUNK_LINE` (128) bytes before its CRLF, as a request's must, or the response
  is malformed ("chunk"). It and the trailers wait whole in the program's bytes, the
  trailers up to 8 KB, so its buffer has room for 8 KB past what was used.
- `rr.length` is the body's `Content-Length`, 0 for a response without a body, or -1
  for a chunked body or one that ends with the connection, as `http::begin` takes it.
  `rr.wire` counts the body's bytes as sent, chunk framing and trailers included, for
  a limit on what a server may send beside the decoded body.
- Framing follows RFC 9112 §6.3: a response to HEAD, a 1xx, a 204, and a 304 have no
  body, and a 101 ends at its head, the bytes after it the new protocol's. What a proxy
  couldn't pass on unchanged is refused, in interim heads too: a transfer coding other
  than one `chunked`, or any in HTTP/1.0; both `Transfer-Encoding` and
  `Content-Length`; and lengths that differ, in one field or several, or aren't a
  decimal number that fits. A bare LF, a folded line, and whitespace before a field's
  colon are refused, as in requests.
- A response to CONNECT isn't one it reads: it doesn't know the request's method but
  HEAD, so a 2xx to CONNECT would be read as a body that ends with the connection.
- `rr.keep_alive` is false after an HTTP/1.0 response, `close` in any `Connection`
  field of any head, interim ones included, a body that ended with the connection, a
  101, and bytes in the input past the response. Whether the request was all sent is
  the program's to add.

### An HTTP client

The module `http.client` makes HTTP/1.1 requests, plain or over TLS, on the blocking
socket, so it runs where the blocking calls do: on a lane's thread, or in a program
without a loop. A program that imports it declares goose-tls in its root file, as for
[HTTPS](#https). Shown in `test/client/`.

```rust
import http from "github.com/kaitk/goose-http@<tag>";
import tls from "github.com/kaitk/goose-tls@v0.0.12";
import http.client;

var session = http::session();
let response, err = session.post("https://api.example.com/v1/login") { req =>
    req.bearer(api_key);
    req.header("X-Device-Id", device_id);
    req.json(credentials);
};
guard err.code == 0 else { /* err.call names the step that failed */ }
let token, found = response.header("X-Token");
session.free();
```

| Call | Does |
|---|---|
| `http::session(ms)` | A session whose TLS trusts OpenSSL's store of certificate authorities, with a limit of `ms` milliseconds on each wait, 30,000 by default (-1: none) |
| `http::session_trusting(ca, ms) -> Session, bool` | A session whose TLS trusts only the certificates in `ca`, PEM text, and whether its context was made |
| `s.free()` | Closes the session's connection and frees its TLS context |
| `s.get(url) { req => ... }`, `post`, `put`, `patch`, `delete` | Sends the request once the block has added to it, and returns the `http::ClientResponse` and an `http::Error` |
| `s.get(url)`, `s.delete(url)` | The same, with nothing to add |
| `s.request(method, url) { req => ... }` | Any other method |
| `req.header(name, value)` | Adds a header field |
| `req.bearer(token)` | Adds `Authorization: Bearer token` |
| `req.json(v)` | Makes `v` the body, as `v`'s `format` overload writes it, with `Content-Type: application/json` |
| `req.body(media, bytes)` | Makes `bytes` the body, with `Content-Type: media`, or without the field if `media` is empty |
| `r.header(name) -> const u8[:], bool` | A response field's value, as `field_of` finds a request's |

A `ClientResponse` holds `status`, `fields`, its header field lines, each ending in CRLF,
and `body`. `Session.max_body`, 16 MB by default, is the most body a response may have,
decoded; as sent, chunk framing and trailers may take 8 KB more. The head, the 1xx
heads before it, and the framing have [the response reader's](#reading-a-response)
limits. `Session.via` is an address to
connect to in place of the URL's host and port, such as `unix:/run/app.sock`; TLS still
checks the URL's host.

`Session.ms` limits each wait, the lookup and connect, the TLS handshake's reads, each
send, and each read, so a server that sends a byte at a time can hold a request for as
long as it likes. `Session.deadline` bounds the request in all: a time on the clock
that `http::deadline(ms)` reads, -1 by default for none. Each wait then takes at most the
time left, and a request still going at the deadline fails with `ETIMEDOUT`, its
`call` the step it was in. A deadline set once covers every request the session makes
until it changes, such as each of a redirect's hops:

```rust
session.deadline = http::deadline(10000);   // these requests, all within 10 s
```

- A session keeps its connection, and reuses it for the next request to the same scheme,
  host, and port, unless the response ruled that out, as `rr.keep_alive` says, such as
  one that said `Connection: close` or was HTTP/1.0, or the server has closed it since.
  It doesn't send a request again on a connection that fails.
- It writes `Host`, `User-Agent: goose-http`, `Accept: */*`, `Content-Type`, and
  `Content-Length` itself, and decodes a chunked body. It skips a 1xx before the final
  response, and refuses the framing the response reader refuses, such as both
  `Transfer-Encoding` and `Content-Length` (since 2026-12-20). It doesn't follow
  redirects, keep cookies, or decode a compressed body.
- Under TLS, a connection that ends without close_notify fails with `recv`, so a body
  that ends with the connection can't be cut short unnoticed.

A request that fails returns status 0 and an `http::Error`, whose `call` names the step:

| `call` | When |
|---|---|
| `url` | The URL isn't `http://` or `https://` with a host, or has a user or a bad port |
| `method` | The method is empty or isn't a token |
| `header` | A field name isn't a token, a value or `body`'s media type holds a control byte such as CR or LF, or the block set `Host`, `Content-Length`, `Transfer-Encoding`, or `Connection` |
| `body` | The block set a second body |
| `resolve`, `connect`, `send`, `recv` | The socket's, with its code, as [on a thread without a loop](#on-a-thread-without-a-loop) |
| `tls` | The handshake failed, such as for a certificate the session doesn't trust, or a TLS record did; `tls::error_text()` says why |
| `response` | The response is malformed, or past `max_body` or another limit |

The calls are compositions of parts a program can call on its own:
`http::parse_url(url) -> Url, bool`, `http::write_request(out, method, u, req)`, which
appends the request's bytes, `http::read_response(raw, closed, head, max_body, r)`, which
reads a response from the bytes so far (`READ_COMPLETE`, `READ_AT_CLOSE` for one after
which the connection can't be reused, `INCOMPLETE`, or `READ_MALFORMED`), and
`s.exchange(method, url, req)`, which carries one request on the session's
connection.

### A WebSocket client

The module `http.wsclient` opens one WebSocket from a lane's thread, or from a program
with no loop. It opens the connection as [the HTTP client](#an-http-client) does, with
a session's `ms`, `deadline`, `via`, and TLS context, so a `wss` URL trusts what the
session trusts. The frames use `http.websocket`'s opcodes, `WS_TEXT` and `WS_BINARY`. A
program that imports the module declares goose-tls and goose-hash in its root file.
Shown in `test/client/ws_client.goose`.

```rust
import http from "github.com/kaitk/goose-http@<tag>";
import tls from "github.com/kaitk/goose-tls@v0.0.12";
import hash from "github.com/kaitk/goose-hash@v0.0.10";
import http.wsclient;

var session = http::session();
var conn, err = session.ws_client_connect("wss://example.com/ws");
guard err.code == 0 else { /* err.call names the step */ }
http::ws_client_text(conn, "hello");
let msg, err = http::ws_client_recv(conn);
http::ws_client_close(conn);
session.free();
```

| Call | Does |
|---|---|
| `s.ws_client_connect(url)` | Connects to a `ws://` or `wss://` URL with session `s`'s settings and finishes the opening handshake. The session keeps its TLS context, so free it after the WebSocket closes |
| `http::ws_client_text(conn, data)` | Sends one masked text frame |
| `http::ws_client_binary(conn, data)` | Sends one masked binary frame |
| `http::ws_client_recv(conn)` | Returns the next whole text or binary message and an `http::Error`. A ping is answered with a masked pong and is not returned |
| `http::ws_client_close(conn)` | Sends a Close with code 1000, waits for the peer's Close or the end of the connection, and closes the socket |

`WsMessage.op` is `WS_TEXT` or `WS_BINARY`, and `WsMessage.data` is the payload. One
send is one frame. A received message may arrive in several frames, and
`ws_client_recv` joins them. `WsClient.limit`, 64 KiB by default, is the longest
message. `conn.session` holds the connection's own copy of the settings: its `deadline`
bounds every call on the WebSocket until the program changes it.

The opening request has no extension field. It does not offer permessage-deflate.
A frame with an RSV bit set fails the connection. A frame from the server must be
unmasked. Text is checked as UTF-8. The opening key and every frame's mask come from
the OS's random bytes, through the stdlib's `random_bytes`, since RFC 6455 §5.3
requires masks that can't be predicted.

A failure is an `http::Error`. `call` names the step. A `frame` or `text` failure
first sends the server a Close with 1002, 1007, or 1009, and a Close from the server
is answered with its code.

| `call` | When |
|---|---|
| `url` | The URL is not `ws://` or `wss://` with a host |
| `random` | The OS gave no random bytes for the opening key or a frame's mask. Nothing was sent, and a send leaves the connection open |
| `resolve`, `connect`, `send`, `recv` | The socket failed, with its code, as [on a thread without a loop](#on-a-thread-without-a-loop) |
| `tls` | The TLS handshake failed, or a TLS record did. `tls::error_text()` says why |
| `handshake` | The reply is not 101, `Sec-WebSocket-Accept` does not match, or the reply names an extension |
| `frame` | A frame breaks RFC 6455, or a message is longer than `limit` |
| `text` | Text is not UTF-8 |
| `close` | The peer sent a Close. `code` is that close code, 1005 when the frame has none, or 1006 when the socket ended with no Close |

## The store

Used by the benchmarks' REST server, `bench/rest/goose/rest.goose`.

`import http.store` gives byte blobs that `main` writes before it starts the workers,
and every worker then reads: one copy for the process
([architecture](architecture.md#the-store)).

- `http::store_put(bytes)` copies bytes into a new blob and returns an `http::Blob`
  and 0, or a blob with id -1 and `-EPERM` after the freeze or `-ENOMEM`.
- `http::store_freeze()` ends the puts. Call it before any other thread reads, and
  hand the blobs on through a queue, `thread_spawn`, or `thread_wait`.
- `http::store_len(b)`: the blob's length, or -1 for a blob the store doesn't have.
- `http::store_append(b, from, to, out)` appends bytes `from..to` to `out`, such as
  `out.buf` for a response, or returns false with nothing appended for a range
  outside the blob or a blob the store doesn't have.
- `http::store_i64(b, at)`, `http::store_u32(b, at)`, `http::store_u8(b, at)`, and
  `http::store_f64(b, at)` return the value at byte `at`, little-endian as
  `bytes_of` writes it, and true, from one C call with no buffer. A value that
  doesn't fit inside the blob, or a blob the store doesn't have, gives 0 and false.
  A column is one blob, read at `i * 8` for an `i64`:

  ```rust
  let prices, err = http::store_put(bytes_of(price_column));   // an i64[>..]
  let price, ok = http::store_i64(prices, i * 8);
  ```

- `http::store_record<T>(b, i, read)` returns record `i` of a blob of flat
  fixed-size `T`s end to end, such as `bytes_of` an array of them gives, by value,
  and true; or `default<T>()` and false for an `i` outside the blob or a blob the
  store doesn't have. `read` is the program's own C function for `T`, since an
  `extern fn` can't be generic (spec §7.10). It copies the record with
  `store_record_at`, which the package's C provides:

  ```rust
  struct Item { id: i64, price: i64, stock: i32 }
  extern fn item_read(id: i64, i: i64, out: Item&) -> i32 = "app_item_read";
  let item, ok = http::store_record<Item>(items, i, item_read);
  ```

  ```c
  /* app.c, named by the program's sidecar: c_sources = ["app.c"]; */
  #include <stdint.h>
  #include <string.h>

  #pragma pack(push, 1)  /* Goose structs have no padding */
  typedef struct { int64_t id, price; int32_t stock; } item;
  #pragma pack(pop)
  _Static_assert(sizeof(item) == 20, "Item's size in Goose");

  const uint8_t *store_record_at(int64_t id, int64_t i, int64_t size);

  int32_t app_item_read(int64_t id, int64_t i, item *out) {
      const uint8_t *p = store_record_at(id, i, sizeof *out);
      if (!p) return -1;
      memcpy(out, p, sizeof *out);
      return 0;
  }
  ```

  The C needs only the record's size, but declaring its fields lets
  `_Static_assert` catch a struct that changed on one side. Nothing verifies the
  bytes, as `from_bytes` would, so the blob must hold `T`s as `bytes_of` wrote them,
  and `T` no references, whose links would come back unproven.

A scalar read costs half of a `store_append` of the same 8 bytes into a buffer, and a
record read half of a `store_append` of the record. Rebuilding the record in Goose
from its `store_append` image with `from_bytes` costs four times the C read
(task 040, `bench/store.sh`).

## Running a server

### Config and shutdown

The stop on Ctrl+C is shown in `routes/`.

`http::Config`: address, port, workers, limits, timeouts, buffer sizes. All have
defaults. `http::worker_count(cfg)` returns the worker count: `Config.workers`, or for
0, the default, one worker per hardware thread the process may use, which `taskset` or
a cpuset lowers. On macOS the default is one per performance core's logical CPU (8 on
an M1 Pro), and each worker takes the user-interactive QoS class. A CPU quota without a
mask, such as Docker's `--cpus` or a Kubernetes CPU limit, leaves the count at the
host's hardware threads, so set `Config.workers` to the quota.

`Config.max_body`, 1 MiB by default, is the longest body a request may have, decoded:
a longer one gets 413, on HTTP/1.x, h2, and HTTP/3. For no limit, set it to `1 << 62`.
No body reaches that: a `Content-Length` has at most 18 digits, and a chunked or h2
body counts only the bytes that have come. A route that wants a limit below it passes
its own to `http::body_within` or `ev.gather`.

`Config.memory_budget` bounds what clients that don't take their responses hold: each
such connection keeps the kernel's send and receive buffers, which autotuning grows to
megabytes unless the budget caps the receive buffer (below). 0, the default, is the
smallest finite cgroup v2 `memory.max` on the process's cgroup path, such as a
container's limit, and no budget where there's none. A positive value is that many
bytes, or the cgroup's limit if smaller, and -1 is no budget. `http::run` works out each
worker's share once, before it spawns them: three quarters of the budget, less what the
process holds then, over `http::worker_count(cfg)`. A loop a program starts itself works
out its own, over `Config.workers` or 1. The cgroup's limit covers every process in the
cgroup, and each process takes three quarters of it for itself, less its own resident
memory. A connection is charged 3 MiB of its
worker's share when queued dynamic output (including TLS ciphertext) reaches
`Config.max_queued` on `serve`, or when `serve_epoll` watches for writability with
buffered bytes left. Only a file sent directly from the file costs no charge: the
remaining bytes wait in the file, and on Linux `TCP_NOTSENT_LOWAT` limits unsent socket
data. A file over TLS goes out as sealed dynamic bytes and is charged. With
`Config.ring_direct`, the socket gets no low-water mark, so a file wait there can hold a
full send buffer, uncharged.
The charge returns when the writer falls below the threshold on `serve`, empties
its buffer on `serve_epoll`, or closes. When the share is full, the worker resets
the connection that has held its charge longest, one [marked](#clients-a-handler-knows)
last, to free its socket buffers at once;
with `Config.ring_direct`, it gets an ordinary close.

An h2 connection is charged as well for the bytes of its responses that wait for its
client's windows, and of those that handlers write at `WAKE` or `TIMEOUT` once 1 MiB
waits for the socket, until they're all sent or the stream ends. It's charged too for the
bytes of request bodies that a worker holds, until the handler takes them: a body gathered
to come whole at `REQUEST`, up to `Config.max_head`, and what comes while the handler waits
(`later`), up to `Config.h2_stream_window` a stream. Those are up to 1 MiB and 8 MiB a
connection at the defaults, since the connection's credit goes back as bytes come. So
under pressure a client whose upload waits on a slow handler can lose its connection, and
its handlers get `CLOSED`. The worker makes room before
it stores more, and a connection keeps its place in the order while it's charged for
either. So under pressure a slow h2 client can lose its connection, every stream of it,
though its socket takes all it's sent. Without pressure one that opens its window a byte
at a time keeps its response: there's no minimum rate. A connection whose waiting bytes,
with the 3 MiB if its socket is blocked too, come to more than the share by themselves is
reset. Send a response that may be that large in pieces, at `MORE`. **With no
budget, nothing bounds what h2 clients' windows hold** but `Config.h2_max_streams`
responses for each connection, which `write_ms` ends only where a client opens no window,
and what uploads hold is bounded for each connection only
([decision](decision-history.md#what-h2-holds-for-a-window-is-charged-in-bytes)).

A worker that serves HTTP/3 counts what its HTTP/3 clients hold against the same share, so
either protocol's clients can cost the other's a connection
([below](#http3-under-a-memory-budget)). A positive budget whose share is too small for one charge stops the loop at its start with call `memory_budget` and
`EINVAL`; a cgroup limit that small means no budget, with a line on stderr that says why.
Under a budget, on Linux, each TCP listener's `SO_RCVBUF` is 32 KiB, so every connection
holds a receive buffer of 64 KiB as the kernel counts it, with no autotuning. That
bounds the clients the loop hasn't read yet, but limits one upload over a long path:
about 0.4 to 0.8 MB/s at 80 ms, an estimate from window over RTT. Set -1 for
autotuned receive buffers
([decision](decision-history.md#blocked-writers-are-charged-to-a-per-worker-memory-budget)).
Each TCP connection also gets a `TCP_NOTSENT_LOWAT` of 16 KiB there: the kernel takes
what the client's window lets out and about that much more, and the rest of a response
waits in the loop, where the budget charges it
([decision](decision-history.md#under-a-memory-budget-what-a-client-doesnt-read-waits-in-the-loop)).
`http::cgroup_limit()` returns that limit: the smallest finite cgroup v2 `memory.max`
from the process's cgroup up to the root, in bytes, or -1 where there's none, as under
cgroup v1 and outside Linux. A program sizes its own caps from it the same way. It
reads `/proc` and `/sys` each call, so call it at startup, not per request.

`Config.write_ms` closes an HTTP/1.1 connection whose client takes none of its response
for that long. The socket taking a send counts as the client taking some, and on Linux
so do the bytes it acknowledges, which the sweep reads about once a second, and up to 2
s apart on a quiet worker: Linux takes more of a full socket only once about a third of
its buffer, up to 4 MB, is free, which a slow reader can take far longer than `write_ms`
to free. The sweep counts acknowledgements once they add up to 16 KiB, so a client that
takes less than about 16 KiB per `write_ms` is closed as one that takes nothing is. This
holds for a response that closes its connection too, such as one to `Connection: close`.
How slow a client may be depends on what makes it slow. In tests on Linux at the default,
clients on a slow network that read at once kept their responses at about 2 KiB/s. A
client whose program reads slowly acknowledges only as its receive buffer empties, so it
needs more the larger that has grown: about 12 KiB/s with Linux's initial buffer, 48
KiB/s with one of about 1 MiB, and over 100 KiB/s with the 10 MiB or more that a fast
start over a path of 80 ms can leave. Raise `write_ms` for slower clients. A deadline
moves from the second sample on, so with `write_ms` below about 2 s a slow
reader keeps its response only where the first sample comes in time.
`Config.ring_direct` and Windows don't sample, and close such a reader at `write_ms`;
macOS doesn't sample either ([decision](decision-history.md#a-slow-readers-acknowledgements-are-progress)).

`http::run(cfg, worker)` spawns `http::worker_count(cfg)` workers, each a `thread_fn`
that calls a loop with its own copy of `cfg`, and returns once every one has returned.
Up to two of the program's values go between `cfg` and the worker, which takes them
after its `Config`: `http::run(cfg, app, worker)` spawns
`thread_fn worker(cfg: http::Config, app: App)`. The worker comes last because Goose
passes a function value after a call's other arguments (spec §7.6). A program that picks
a loop at run time calls `run` once per choice, as `server/app.goose` does. An abort in
any thread ends the process ([crashes](patterns.md#a-crash-ends-the-process)).

`Config.address` is where to listen: empty for every IPv4 address (127.0.0.1 on
Windows), an IPv4 or IPv6 address, `"::"` for every address, IPv4 too unless
`Config.ipv6_only`, or `"unix:/run/app.sock"` for a Unix socket on Linux and macOS,
whose path fits in 104 bytes on macOS and 108 on Linux. The server removes a socket file
left at the path before it binds, and its own when it stops. Where it's empty, an h3
listener's UDP socket takes every address, IPv6 too: a QUIC client that resolves
`localhost` to `::1` first doesn't fall back to `127.0.0.1`, as a TCP client does when
refused. On every address, HTTP/3 answers a client from the one it asked.

Each worker opens its own listeners, so a port that can't be had ends it after others
may have started. `http::open_listeners(cfg)`, called in main before `http::run`, opens
them for all `worker_count(cfg)` workers, and the UDP sockets of listeners with `h3`.
The loops then take them, with no change to the worker:

```rust
fn main() {
    let cfg = http::Config { address: "::", port: 8080, .. };
    http::exit_on_error(http::open_listeners(cfg));
    http::run(cfg, worker);
}
```

- It returns an `http::Error` whose code is 0, or the one that failed, with nothing of
  `cfg`'s left open. `call` is `"listen"` for TCP and `"udp"` for UDP, and `port` is the
  port, which `http::report` prints: `listen on port 443: Permission denied`. A loop's
  own failures carry the port too.
- A port that another socket has is `http::EADDRINUSE`, a second copy of the program
  too. Without the call, Linux lets a copy run by the same user share the port. Two
  copies that start at the same instant can still both pass the check.
- With `"::"` where the system has no IPv6, the code is `http::EAFNOSUPPORT`. To go on
  with IPv4 alone, call it again with `address: "0.0.0.0"`: the empty address still opens
  UDP on `::`. Where IPv6 is only disabled, by Linux's `disable_ipv6`, `"::"` opens and
  serves IPv4.
- Clients that connect before the workers start wait in the backlog and are served.
- Call it once for each `Config` where a program runs several, each on ports of its own.
- `http::close_listeners()` closes what no loop has taken, for a program that gives up
  before `run`. Run as many loops as `worker_count(cfg)` says, with the same `Config`: on
  Linux each socket has a backlog of its own, and clients in one that no loop takes wait
  until it closes.

A loop returns:

- when a call fails, with an `http::Error`. `http::report` prints it to stderr.
- after `http::stop()`, with error code 0. The listener and idle connections close.
  Each other connection gets `Connection: close` on its next response. The loop returns
  when they close, or after `Config.grace_ms`.

`http::stops()` is how many times `http::stop()` has run in the process, from any thread
or a signal. A stop is final: a loop started after one, as when a signal comes before the
workers are up, returns the same `http::Error` at once, with no call to the handler. A
process that has stopped doesn't serve again.

`http::stop_on_signals()` makes `SIGTERM` and `SIGINT` stop the loops, and returns an
`http::Error` whose code is 0 when it can. `http::exit_on_error(e)` prints an error to
stderr and ends the process with status 1, and does nothing for code 0:

```rust
fn main() {
    http::exit_on_error(http::stop_on_signals());
    http::run(http::Config { port: 8080, .. }, worker);
}
```

Each connection takes a file descriptor, and a proxied one two. `Config.ring_direct`
(below) frees only the client's: the ring has no connect, so an upstream socket is an
ordinary descriptor. Listeners, the ring's and the wakers' descriptors, and files being
served count too. At the soft `RLIMIT_NOFILE`, often 1,024 on Linux and 256 on macOS, a
worker stops accepting (`EMFILE`) and new clients wait in the backlog. At
`Config.max_conns`, each client accepted takes the place of the connection quiet
longest, idle or silent, which closes, an h2 one with GOAWAY and a TLS one with
close_notify. With none quiet, clients wait in the backlog, or, those `serve`'s
accepts took already, held by the worker
([decision](decision-history.md#at-max_conns-idle-connections-give-way-to-waiting-clients)).
A server whose clients show who they are can keep places for them
([below](#clients-a-handler-knows)).
`http::raise_open_files(need)` raises the soft limit to `need`, or as far as the hard
limit lets it (on macOS, also `kern.maxfilesperproc`), and, called from one thread,
never lowers it. It returns the soft limit then in force, so a result below `need` is
the program's cue to warn, or `-code` on failure, `EINVAL` for a negative `need`; 0 only
reads the limit. Windows has no such limit, and every other `need` gets `i64`'s largest
value. `serve` doesn't call it: the program does, from one thread, before it starts its
loops. Pass what the program needs, with headroom for the descriptors above, rather
than the hard limit: child processes inherit the raised limit, and with
`Config.ring_direct` each ring's file table has a slot for each file the limit allows,
up to 2^20 - 1, each slot about 8 bytes of kernel memory and a 24-byte record in the
ring ([decision](decision-history.md#the-program-raises-its-open-file-limit)):

```rust
fn main() {
    let need = 4096;
    let got = http::raise_open_files(need);
    if got < 0 {
        http::report(http::Error { call: "setrlimit", code: -got });
    } else if got < need {
        write_stderr(str("open files limited to ", got, "\n"));
    }
    http::run(http::Config { port: 8080, .. }, worker);
}
```

A server on io_uring that a signal kills instead leaves its listener open briefly after
it exits, and a successor on the same port can lose connections to it
([known issues](known-issues.md#a-killed-io_uring-servers-listener-outlives-it)).

### Clients a handler knows

Clients that show nothing can take every connection of a worker, and hold each for
`request_ms` or `body_ms`. Two options, off by default, keep them from shutting out
those a handler knows:

- **`Config.max_trusted`** is how many of a worker's `max_conns` TCP connections the
  handler may mark, below `max_conns`. A marked connection never gives way to another
  client.
- **`Config.head_first`** calls the handler with `REQUEST` once a request's head is there,
  before a body that fits in the read buffer has come, and before `100 Continue`. The
  body then comes in `BODY` and `END`, with `ev.whole` false, unless all of it came with
  the head. It needs a handler given state: `http::serve(cfg)` with one that takes whole
  requests stops with `EINVAL`. `http::gather` works with it.
  On HTTP/1.1 such a body then has `body_ms` between its pieces, as a longer one does,
  where without the option it shares the head's `request_ms` in total. So a client the
  handler lets in can send a small body slowly, and hold its connection for longer.

```rust
fn handle(ev: http::Event, st: St&, out: http::Reply) {
    if ev.kind == http::REQUEST {
        guard known(ev.req) else {
            http::respond(out, 401, "text/plain", "");
            return;
        }
        http::trust(out);
    }
    http::gather(ev, st.body, out, 1 << 20) { req, body, o => store(body, o); };
}

let cfg = http::Config { max_conns: 64, max_trusted: 32, head_first: true, .. };
```

`http::trust(out)` marks the request's connection, and returns whether it's marked: false
with `max_trusted` marked already, which leaves it as it was. Mark once the credential is
checked. The connection's next request ends the mark as soon as its head has come, even
one the loop refuses itself, and its handler marks it again or doesn't:

- **A client whose credential was revoked** loses its mark at its next request. Until then
  its connection keeps the place as long as the loop keeps the connection: an idle one for
  `idle_ms`, and one in an exchange for that exchange's limits.
- **A long exchange**, such as a WebSocket, keeps the mark while it lasts.
  `http::trust(out, false)` takes it off, at any of its events, and ending the exchange
  closes the connection.
- **On HTTP/2** the mark is the connection's, not a stream's. A new request's head ends it,
  whatever the other streams do, and any stream's call of `trust` sets it, one begun
  earlier included. A proxy that sends many clients' requests over one connection has the
  mark of whichever came last.
- **Without `head_first`**, a client whose body is still coming isn't marked yet, since the
  handler hasn't been called.

A handler can take back a mark it gave another connection, to hold each client to a share
or to make room once a credential ends:

- **`http::mark(out)`** is the `http::Mark` of the request's connection, a small value to
  keep in the worker's state.
- **`http::marked(m)`** says whether that mark still holds, and **`http::unmark(m)`** takes
  it off and returns whether it held. The connection stays open, and may give way from then
  on, whatever it's doing.

```rust
// At most 4 for each client, whose oldest gives way to the new one.
retain(app.marks) { http::marked(it) };
if app.marks.len == 4 { http::unmark(remove_at(app.marks, 0)); }
if http::trust(out) { app.marks.push(http::mark(out)); }
```

A `Mark` is one mark, not the connection: it ends with the head of the connection's next
request, with `trust(out, false)`, or as the connection closes, and marking the connection
again makes another. A place is used again once its connection has closed, but a `Mark` never
matches a later one, so it's safe to keep for as long as the worker runs: once it has ended,
`marked` and `unmark` return false. It means nothing on another worker, so don't send it to one.

#### Who gives way

With `max_trusted` set, a full worker makes room for a client it accepts by closing a
connection that isn't marked, the first there is of:

1. One that was answered in full, with the answer sent and nothing of a next request
   received.
2. The one accepted, or that lost its mark, longest ago, of those that are quiet, as
   without the option, and those that began a handshake or a request and have had 500 ms
   (`http::GUEST_MS`).

So **a long download or upload of a client you don't mark can be cut short** while the
worker is full. As for a client that leaves, the handler gets `CLOSED` if it was owed a
call.

#### What it guarantees

- A marked connection doesn't give way to a waiting client. It still ends at the usual
  limits, and under a [memory budget](#config-and-shutdown) that nothing else can meet: blocked
  responses of unmarked connections, and HTTP/3's connections, are ended first, and then
  those of marked ones, since the budget is a hard limit.
- `max_conns - max_trusted` places or more can be taken over. After 500 ms, whatever an
  unmarked client does there no longer keeps its place.

It doesn't bound how long a new client waits. That depends on how many are ahead of it in
the listener's backlog, how many come to the server's other listeners, and how busy the
worker is. To plan for it: silent clients give way as soon as they're found, and so do ones
refused at the head, once the refusal has been sent. Those that stop in a handshake or a request, or
don't take their refusal, hold a place for 500 ms, so 32 places take about 64 of them a
second, and 300 waiting ahead take about 5 s.

A full worker looks through its connections about every 10 ms while clients wait, not at
every change. So a place may be taken up to about 20 ms after it could be, and the order
above holds among the connections that the last look found or that were answered since.
On Windows the loop's clock moves every 15.6 ms: a place may take up to about 35 ms, a
silent client gives way at the next step after it was accepted, and of those accepted in
one step, any may go first. A client there that reads slowly can also
[lose the rest of its answer](known-issues.md#on-windows-a-close-can-lose-an-answer-that-was-sent)
as its connection gives way.

It doesn't help where:

- A new client's handshake and head take longer than 500 ms, as over a slow link. It can
  lose its place while others wait, and has to connect again.
- A flood fills the backlog or the network, and never reaches the worker. To limit each
  address, use the firewall or a proxy.
- A known client is past `max_trusted`: it's treated as a stranger. Leave room for
  connections that known clients left behind, which last for `idle_ms`.

**HTTP/3 has no marks.** `http::trust` returns false there, `max_trusted` leaves its
connections alone, and a worker with `max_conns` of them takes no more until one ends.
`head_first` works there, and only with it does the loop send `100 Continue` over HTTP/3.

### Event loops

The program calls one. Goose compiles a generic function only where it's called, so the
other isn't in the binary.

| Loop | Linux | macOS | Windows |
|---|---|---|---|
| `http::serve` | io_uring, kernel 6.1+ | ring emulated on kqueue | IOCP |
| `http::serve_epoll` | epoll | kqueue | `ENOSYS` |

- `http::serve` is the default. On Linux 12-22% faster than epoll, at 2-5 times the
  peak RSS, 10-16 MB with 4 workers. Where `io_uring_setup` fails, as under Docker's
  default seccomp profile, it emulates the ring on epoll; `http::ring_probe()` says why.
  With `Config.require_ring`, `serve` fails with call `io_uring` and that error
  instead, before it opens a listener, so that a server meant to run on io_uring
  doesn't run on epoll unnoticed. On macOS it always fails (`ENOSYS`); on Windows the
  completion port is the platform's own.
- `http::serve_epoll` is faster on macOS, and on Linux uses a quarter of the memory.
- `Config.ring_batch_us`, on io_uring: a wait that would block holds up to this many
  microseconds for more completions, up to a pass's 256, never past the next timer. A
  busy worker then wakes once for many, at up to this much added latency when load is
  light. 0, the default, answers the first completion at once.
- `Config.ring_direct`, on io_uring: connections are direct descriptors, slots in the
  ring's file table, so a worker holds more connections than `RLIMIT_NOFILE`, adding
  rings as tables fill, up to 16. A connection's fd in `Reply.fd` then isn't one for
  system calls; `http::peer` works. The emulated ring ignores it.
- `Config.h2_pass`, on `serve`: about the most bytes of h2 frames a connection answers
  before it sends them. 0, the default, is 2 MiB over the workers, from 64 KiB to
  1 MiB in whole 64 KiB pieces: 1 MiB up to 2 workers, 256 KiB at 8, and 64 KiB from
  32. A burst of streams goes out in sends of about this many, each sealed 64 KiB at a
  time over TLS, and each but the last with `MSG_MORE`. A send costs more than its
  bytes, which few workers feel most; a pass competes for the cache that many workers
  share ([decision](decision-history.md#an-h2-burst-is-sealed-in-pieces-and-sent-whole)).
  On `serve_epoll`, once this much waits for the socket, a connection's new streams and
  bodies wait too.

The benchmark server links both. `LOOP` picks: `uring` (`iocp` on Windows), `epoll`,
or `uring-epoll`. See
[architecture](architecture.md#completion-loop).

### Several ports, and h2c

Both loops serve h2c, HTTP/2 over TCP with prior knowledge: each connection must open
with HTTP/2's preface, as `curl --http2-prior-knowledge`, `h2load`, and gRPC clients
send it. Every plaintext HTTP/1.1 port serves it too: a connection that opens with the
preface is served over h2, and any other is HTTP/1.1's, so one port serves both
([why](decision-history.md#one-port-serves-http11-and-h2c-with-prior-knowledge)). There is no
`Upgrade: h2c`, and a TLS port leaves the choice to ALPN ([HTTPS](#https)). On Windows,
`http::serve` takes one listener, since its ring keeps one accept, and fails with
`ENOSYS` on `Config.listeners`; `http::ring_listeners()` says how many a ring takes.
h2c on Windows is untested.

- `Config.h2c` makes `Config.port` serve only h2c, with no HTTP/1.1.
- `Config.listeners` adds up to `http::MAX_LISTENERS` (3) more ports on the same
  address, each an `http::Listener { port, h2c, tls }`, served by the same workers. It
  can't be used with a Unix socket address. `tls` is [HTTPS](#https)'s.
- `Config.h2_max_streams` (128, up to 256) is the most streams a client may have open
  on a connection. `Config.h2_stream_window` (65,535) and `Config.h2_conn_window`
  (1 MiB) are what it may send on each stream, and on the connection, before the
  server gives the window back.

```rust
thread_fn worker(cfg: http::Config) {
    let e = http::serve_epoll(cfg) { req, body, out =>
        out.respond(200, "text/plain", "Hello, World!");
    };
    http::report(e);
}

fn main() {
    var cfg = http::Config { port: 8080, .. };
    cfg.listeners.push(http::Listener { port: 8082, h2c: true });
    http::run(cfg, worker);
}
```

Handlers don't change: each stream is an exchange, called with the events an HTTP/1.1
request gets, and the response a handler writes, head and body, is sent as HEADERS and
DATA frames under HTTP/2's flow control. Trailers given to `http::end` follow as a
HEADERS frame that ends the stream, in place of END_STREAM on the last DATA
([why](decision-history.md#h2-and-http3-send-a-responses-trailers)). A body that fits in
`Config.max_head` and in half the stream window comes whole at `REQUEST`; a longer one,
or any with `Config.head_first`, comes in pieces, and one without a `content-length` is chunked, as HTTP/1.1's body of
unknown length is. A stream
that waits (`later`) holds back no other. A handler that clears `out.keep_alive` ends
the connection with a GOAWAY once its open streams are done, and at a stop each h2c
connection gets a GOAWAY. `upgrade` answers 501 on a stream.

A connection closes `Config.idle_ms` after its streams last moved: a HEADERS frame or a
DATA payload taken, a HEADERS or DATA frame sent, or DATA that begins to wait for the
client's window. PING, SETTINGS, WINDOW_UPDATE, and
other control frames don't extend it, nor do CONTINUATIONs, so a stream that stops
moving, a response that a window of 0 holds, or a header block sent a byte at a time
ends there at the latest. While part of a response waits for the socket, only the socket taking some of
it extends the time: a client that reads slowly stays, and one that stops reading is
closed, whatever the handler writes or the client sends meanwhile. While a stream waits
(`later`) and the connection has nothing unsent, its own limit applies instead
([why](decision-history.md#an-h2-response-has-idle_ms-for-the-socket-to-take-some-of-it)).
This limits inactivity, not memory: a handler that writes faster than its client reads
grows the connection's output.

A stream whose response the client's flow control holds, with DATA waiting for its
window or the connection's, or a response begun with `begin` that `MORE` would be
offered for, is reset with `CANCEL` once the sweep, about once a second, has found it
held for `Config.write_ms` with no DATA of its own sent meanwhile, as an HTTP/1.1 client
that stops reading is closed. Its handler gets `CLOSED` if it was owed a call; a
response written whole is dropped with no call. The other streams and the connection
go on. A WINDOW_UPDATE that lets no DATA go doesn't count, and a stream that waits with
nothing unsent isn't held. The limit is sampled: a reset comes `write_ms` and up to a
few seconds after the window shut. A sweep resets at most 8 streams of a connection, so
past 8 held at once the rest wait for the next sweeps: N held streams are all reset by
about `write_ms` plus N/8 seconds, 100 of them by 23 s at the default, and each keeps its
unsent response until its reset. While output waits for the socket, `Config.max_queued` of
it on `serve`, neither loop acts on the client's credit, so that time doesn't count, and a
client that has output waiting at every sweep keeps its streams
([why](decision-history.md#an-h2-stream-that-flow-control-holds-for-write_ms-is-reset)).

The benchmark server serves h2c on its port + 2, 8082 beside 8080, on every loop but
IOCP. `H2C_PORT` names another port, and `H2C_PORT=0` turns it off.

### HTTPS

Both loops serve HTTP/1.1 and h2 over TLS 1.3 on the listeners that ask for it, with
[goose-tls](https://github.com/kaitk/goose-tls)'s TLS 1.3 server, written in Goose over
OpenSSL 3's libcrypto. Only a program that imports the module `http.tls` needs
goose-tls, which its root file declares, and it builds with CMake and OpenSSL's headers
([goose-tls's setup](https://github.com/kaitk/goose-tls/blob/main/docs/development.md#openssl)):

```rust
import http from "github.com/kaitk/goose-http@<tag>";
import tls from "github.com/kaitk/goose-tls@v0.0.12";
import http.tls;

thread_fn worker(cfg: http::Config, ctx: tls::Context) {
    var server = http::tls_server(ctx);
    let e = http::serve(cfg, server) { req, body, out =>
        out.respond(200, "text/plain", "Hello, World!");
    };
    server.release();
    http::report(e);
}

fn main() {
    let ctx, ok = tls::server_files("server.crt", "server.key", ["h2", "http/1.1"]);
    guard ok else { write_stderr(str(tls::error_text(), "\n")); exit(1); }
    var cfg = http::Config { port: 8080, .. };
    cfg.listeners.push(http::Listener { port: 8443, tls: true });
    http::run(cfg, ctx, worker);
    tls::free(ctx);
}
```

- `Config.tls`, or a `Listener`'s `tls`, makes a port serve TLS; the others go on
  serving HTTP/1.1 or h2c, from the same workers.
- `http::tls_server(ctx)` gives a worker its `http::TlsServer`, with its own reference
  to the context, which `server.release()` frees once the loop has returned.
  The context is goose-tls's: a certificate chain and key, from PEM files or text,
  TLS 1.3 only, and the ALPN protocols to offer, in the order the server prefers them.
- ALPN chooses each connection's protocol, from the context's list. Where it lists
  `h2`, as above, a client that offers `h2` gets h2, and one that offers only
  `http/1.1`, or no ALPN, gets HTTP/1.1, on the same port. With `["http/1.1"]` every
  client that connects gets HTTP/1.1. A client that offers ALPN but none of the list,
  such as one offering only `h2` to `["http/1.1"]`, is refused with
  `no_application_protocol` (RFC 7301 §3.2). The `Config.h2_*` settings apply to h2
  over TLS as to h2c, and so does the rest of [h2c](#several-ports-and-h2c)'s
  behavior: handlers don't change, and a stop sends GOAWAY.
- A loop's TLS listeners share its one context, and so one ALPN list. A program that
  wants `h2` on one port and only `http/1.1` on another runs a second set of workers
  with a second context. A connection can move to another context at its ClientHello
  ([below](#https)).
- `http::serve(cfg, server) { req, body, out => ... }` and
  `http::serve(cfg, fresh, server) { ev, st, out => ... }` are the two `serve`s with
  the TLS of the listeners that ask for it, and `http::serve_epoll` takes the same
  arguments. Without a context, or with `tls` on an h2c listener, the loop fails with
  `EINVAL` before it listens, as either loop without a `TlsServer` does on any TLS
  listener. On Windows, `http::serve` fails with `ENOSYS` on a TLS listener.

Handlers don't change, and neither do the limits and timeouts, but for the handshake:
a client has `Config.request_ms` from its connection to finish it. A connection that
closes after its response sends close_notify, and so does an idle one that times out
or is closed by a stop; an h2 connection sends GOAWAY first. Files are read in pieces
rather than sent by `sendfile` or splice.

The benchmark server's TLS build (`scripts/build.sh` with `TLS=1`) serves h2 or
HTTP/1.1 over TLS, as ALPN chooses, with either loop, when `TLS_CERT` and `TLS_KEY`
name a PEM certificate chain and its key: on its port + 1 and its port + 363, as
HttpArena's 8081 and 8443 are beside 8080, from one context
([decisions](decision-history.md#the-benchmark-server-offers-h2-on-both-tls-ports)).
`TLS_PORT` and `H2_PORT` name other ports, and 0 turns either off.

**A context per connection.** A program can move a connection to another context at its ClientHello, from the name
the client sent in SNI and the protocols it offered in ALPN: a certificate per host
name, a renewed certificate for new connections while open ones keep theirs, or
ACME's TLS-ALPN-01 challenge (RFC 8737), where a client offering `acme-tls/1` for the
challenged name gets the challenge certificate and every other client the server's,
on the same port
([decisions](decision-history.md#the-program-chooses-a-connections-context-at-its-clienthello)):

```rust
struct Chooser { challenge: tls::Context }

// Called for each connection paused at its ClientHello; without use_context the
// connection keeps the context it was accepted from. False refuses it.
fn http::tls_hello(c: Chooser&, conn: tls::Conn) -> bool {
    guard tls::server_name(conn) == "example.com" else { return false; }
    if tls::offers(conn, "acme-tls/1") { tls::use_context(conn, c.challenge); }
    return true;
}

thread_fn worker(cfg: http::Config, ctx: tls::Context, c: Chooser) {
    var server = http::tls_server(ctx, c);
    let e = http::serve(cfg, false, server) { ev, st, out => ... };
    server.release();
    http::report(e);
}

fn main() {
    let ctx, ok = tls::server_files("server.crt", "server.key", ["h2", "http/1.1"]);
    tls::choose_context(ctx);      // once, before any worker accepts
    let challenge, cok = tls::server(cert, key, ["acme-tls/1"]);
    http::run(cfg, ctx, Chooser { challenge: challenge }, worker);
}
```

- `tls::choose_context(ctx)`, goose-tls's, makes each handshake from `ctx` pause
  after the ClientHello. Call it once, before the workers start.
- `http::tls_server(ctx, chooser)` gives a worker an `http::TlsServerOf<C>`, which
  holds the chooser, a value of the program's own type `C`; `http::TlsServer` is the
  one without a chooser. `server.release()` frees the server's reference to
  `ctx`; the contexts the chooser holds are the program's to free.
- At the pause the handshake calls `http::tls_hello(chooser, conn)`, which the program
  declares in the namespace `http` for its chooser's type. True goes on with the
  handshake. False refuses the client: it gets a fatal `unrecognized_name` alert, and
  the connection closes. A client that connects by IP address sends no name, and
  `tls::server_name` is empty.
  `tls::server_name(conn)`, `tls::offers(conn, protocol)`, and `tls::use_context(conn,
  other)` are goose-tls's ([its architecture](https://github.com/kaitk/goose-tls/blob/main/docs/architecture.md#a-context-per-connection)).
  The context moved to answers with its own certificate and ALPN list, so an
  ACME client moved to one that lists only `acme-tls/1` gets the challenge's.
- A connection whose ALPN chose `acme-tls/1` ends once its handshake is done, with
  close_notify, as RFC 8737 asks. No request on it reaches the handler, even one that
  came with the client's last flight.
- The chooser is the worker's own and changes only in `tls_hello`, so a challenge or
  a renewed certificate from another thread reaches it as the program arranges: for
  instance, mail to each worker that `tls_hello` takes at the next hello.
- With a chooser, a worker calls `serve` or `serve_epoll` with `fresh`: the forms
  without it take only an `http::TlsServer`.

### HTTP/3

HTTP/3 (RFC 9114) over QUIC version 1 is off unless a program asks for it: a listener
with `h3` serves it on a UDP socket on its own port, beside its TLS over TCP, from
the module `http.h3`. Only a program that imports that module has it. QUIC's
handshake and packet protection are goose-tls's, so h3 needs a TLS listener, and the
context's ALPN list must include `h3`:

```rust
import http from "github.com/kaitk/goose-http@<tag>";
import tls from "github.com/kaitk/goose-tls@<tag>";
import http.tls;
import http.h3;

thread_fn worker(cfg: http::Config, ctx: tls::Context) {
    var server = http::tls_server(ctx);
    var h3 = http::h3_server();
    let e = http::serve_epoll(cfg, server, h3) { req, body, out =>
        out.respond(200, "text/plain", "Hello, World!");
    };
    server.release();
    http::report(e);
}

fn main() {
    let ctx, ok = tls::server_files("server.crt", "server.key", ["h3", "h2", "http/1.1"]);
    guard ok else { write_stderr(str(tls::error_text(), "\n")); exit(1); }
    var cfg = http::Config { port: 8080, .. };
    cfg.listeners.push(http::Listener { port: 8443, tls: true, h3: true });
    http::run(cfg, ctx, worker);
    tls::free(ctx);
}
```

- `Config.h3`, or a `Listener`'s `h3`, serves HTTP/3 on that listener's port too. It
  needs `tls` on the same listener, and the forms of `serve` and `serve_epoll` that
  take an `http::H3Server` beside the `TlsServer`; without them the loop fails with
  `EINVAL` before it listens.
- `http::h3_server()` gives a worker its `http::H3Server`, for the forms whose
  handler takes the whole request, and `http::h3_server(fresh)` an
  `http::H3ServerOf<S>` for the forms with state, whose `fresh` it takes. Its
  connections use the `TlsServer`'s context.
- A `TlsServer` with a chooser asks it for each QUIC connection too, once per
  ClientHello, however many packets carry it: the one chooser value the worker's TCP
  connections ask. The context the chooser leaves the connection on gives the
  certificate, and its ALPN list must include `h3`, which one list for both may do: a
  TCP client that offers `h3` gets the next protocol it shares. The context the connection was
  accepted from needs neither to fit. A `false` closes the connection with
  `CRYPTO_ERROR` 0x170, unrecognized_name, and a context without `h3`, as one for
  `acme-tls/1`, with 0x178, no_application_protocol.
- The handler is the one HTTP/1.1 and h2 call, with the same events: each request
  stream is an exchange, its response is turned into HEADERS and DATA frames, with
  trailers given to `http::end` in a HEADERS frame after the DATA, and
  files are read in pieces at `MORE`, as over TLS. `Reply.minor` is `H2_MINOR`, and
  `Reply.fd` is below 0: a request on a UDP socket has no socket of its own.
  `out.peer()` and `req.client(...)` work as over TCP.
- goose-http adds no `Alt-Svc` field. A browser finds h3 where the program's
  responses over TCP name it, such as `Alt-Svc: h3=":8443"; ma=86400`.
- A client may have 128 request streams open at once, and send 1 MiB on each and 2
  MiB on the connection before more credit comes; the credit goes back as the handler
  takes the bytes, and the connection's grows with them to 16 MiB
  ([decision](decision-history.md#http3s-receive-windows-grow-with-what-the-client-sent)). A worker holds at most `Config.max_conns` QUIC connections, and
  an idle one closes after 30 s. At that limit a new client takes the place of the one
  quiet longest, as over TCP: past its handshake, with no request unfinished or waiting.
  That one is closed with `H3_NO_ERROR`, and a request on its way then is lost. The new
  client is sent a Retry first, one more round trip, so a flood of false addresses ends
  no connection. With none quiet it hears nothing, and connects as one becomes so, if it
  still tries
  ([decision](decision-history.md#at-max_conns-idle-connections-give-way-to-waiting-clients)).
- A connection has at most 4 MiB unacknowledged, which bounds one client's speed by its
  round trip: about 840 Mbit/s at 40 ms, 335 at 100 ms, and 170 at 200 ms. It queues
  about 1 MiB more, over all its streams, before their `MORE` waits. A memory budget
  lowers both.
- A QUIC client may write any address as its own until it answers from there. A
  connection whose client hasn't closes 10 s after its first packet. Once a worker
  holds a quarter of `max_conns` of them, or 1,024, a new client is sent a Retry first,
  one more round trip, and gets a connection when it comes back with the Retry's token,
  so a flood of false addresses leaves room for clients that are there.
- A client may reset 512 requests not yet answered at once, and 32 a second after that,
  as on h2; one past that has its connection closed with `H3_EXCESSIVE_LOAD`. Requests
  reset for the client's own errors, such as a malformed head, count too. A request
  answered before its body ended keeps its place among the 128 until the client ends or
  resets it, as STOP_SENDING asks.
- A connection also closes, with `H3_NO_ERROR`, 30 s after its request streams last
  moved: a request's head or trailers whole, new bytes of its body, or bytes of a
  response acknowledged. PINGs, ACKs, and other frames keep QUIC's idle timeout but
  don't extend this, nor do the bytes of a head that isn't whole or of an unknown
  HTTP/3 frame, so a stream that stops moving, or a head sent a byte at a time, ends
  there unless another stream moves. While an exchange waits (`later`), the connection
  stays: the 30 s then reset only the streams whose response the client has left
  unacknowledged, with `H3_REQUEST_CANCELLED`, and don't run at all while no response
  has bytes unacknowledged. Halfway to the idle timeout, the shorter of 30 s and the
  client's, goose-http sends such a connection a PING, so a wait lasts to its own limit
  with a client that answers, and a client that's gone is dropped at the timeout
  ([why](decision-history.md#only-a-streams-progress-keeps-an-h2-or-h3-connection)).
- A stream whose client holds its response for `Config.write_ms` is reset with
  `H3_REQUEST_CANCELLED`, as on h2, whatever moves beside it: bytes wait for the
  stream's window or the connection's, or went out and aren't acknowledged while the
  client moves other streams. Its handler gets `CLOSED` if it was owed a call. Any byte
  of the response acknowledged starts the time again, so a slow client that takes a
  little within each `write_ms` keeps its stream. A stream that waits with nothing
  unacknowledged isn't held, nor is one whose `MORE` the connection's full queue
  delays; a request that the full queue keeps from its handler has its own `write_ms`
  once it's answered. The limit is sampled about once a second, and at most 8 streams of
  a connection are reset each time, as on h2
  ([why](decision-history.md#an-h2-stream-that-flow-control-holds-for-write_ms-is-reset)).
- On Linux each worker has its own socket, with `SO_REUSEPORT`, and the kernel keeps
  a client's datagrams on one worker; runs of datagrams to one client go out
  together with GSO where the kernel can segment them. On macOS, `SO_REUSEPORT` gives
  every datagram to one of the workers' sockets. `http::serve` serves h3 over
  io_uring and its emulation; on Windows it fails with `ENOSYS`.
- An exchange waits as on h2, for mail, a socket, or its limit
  ([answers that wait](#answers-that-wait)). With a box, a request stream past the
  slots a key has room for, which takes a `max_conns` in the thousands with most of
  their streams open, is reset with `H3_REQUEST_REJECTED`.
- Not yet: no 0-RTT, no connection migration, and no QPACK dynamic table, which
  this side gives no capacity.

`scripts/test-h3.sh` checks `examples/h3` with aioquic, an HTTP/3 client with a QUIC
and TLS of its own, in a container.

### HTTP/3 under a memory budget

`Config.memory_budget` covers what HTTP/3's clients make a worker hold: responses not yet
acknowledged, uploads not yet read, the state of connections and streams, and the UDP
sockets' buffers. HTTP/3 counts the bytes in memory, where TCP counts 3 MiB for each
blocked connection and the bytes h2 holds for its clients' windows, and the two share one
amount. Past it, connections end until the rest
fits:

- The protocol that has more than half the share gives way. **So a TCP client that has
  stalled, or, where none has, one that reads slowly, can be reset because HTTP/3's
  clients need the room**, and an HTTP/3 client ended because TCP's do. TCP keeps 3 MiB,
  one blocked connection's charge, and HTTP/3 an eighth of the share. A lone h2 connection
  that holds more than 3 MiB can go.
- A stalled connection goes before one that moves, on either side, and the one stalled
  longest first. An HTTP/3 connection has stalled 2 s after it last moved an eighth of
  what it has outstanding, or 16 KiB if that's more, so a client can't keep its place by
  acknowledging a packet now and then. A TCP one has 2 s after its client last took
  something, as `write_ms` counts it.
- An HTTP/3 connection that's ended gets `H3_EXCESSIVE_LOAD`, its exchanges get `CLOSED`
  once, and its memory is free at once. Only one that holds 64 KiB, or the mean if that's
  less, is ended, and never the only one that does: a single response larger than the
  share is still sent.
- A connection has at most an eighth of the share unacknowledged, and a sixteenth queued,
  where that's less than 4 MiB and 1 MiB. A worker takes as many QUIC connections as fit
  a quarter of the share, about 18 KB each, where that's fewer than `Config.max_conns`:
  500 with a share of 36 MiB, which one worker has in a container of 64 MB.
- On Linux what's freed goes back to the system. On macOS, and where a page is larger than
  16 KiB, HTTP/3's memory stays at its highest and counts so, and TCP may be left half the
  share.

Without a budget nothing bounds the sum over connections, only each one's.

