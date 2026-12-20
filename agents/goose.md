# Writing Goose, and recording what it lacks

- Write Goose the way the pinned release's `samples/` and `stdlib/` do: flat data,
  references into growing arrays, `return ... from` for errors, untyped parameters for
  generics.
- In `README.md`, `docs/api.md`, `docs/patterns.md`, and `examples/`, call a goose-http
  function on its first argument where that is a goose-http value the function acts on:
  `out.respond(200, "text/plain", s)`, `req.field_of(name)`, `r.on("GET", "/")`,
  `ev.gather(g, out, limit)`, `session.get(url)`, `s.recv(buf)`, `server.release()`.
  Prose names the function with its namespace, `http::respond`. These stay qualified
  (2026-12-20):
  - a function whose first argument isn't a goose-http type: none, text, bytes, a number,
    or another package's value, such as `http::path_of(req.target)`,
    `http::json_string(b, s)`, `http::body_within(st.taken, ev, out, limit)`, and
    `http::tls_server(ctx)`. Goose doesn't look in `http` for those;
  - a function that takes settings or an error: `http::run`, `http::serve`,
    `http::serve_epoll`, `http::worker_count`, `http::lane_open`, `http::lane_spawn`,
    `http::report`, and `http::exit_on_error`;
  - `http::router(req)`, `http::lane(box)`, and `http::connect_start(address, port)`,
    named after what they make or start;
  - a function whose name already says what it takes: `mail_*`, `lane_*`, `shared_*`,
    `store_*`, and `gather_*`, the `ws_client_*` that take a `WsClient`, `ws_release`,
    `close_file`, `close_body`, `file_tag`, `release_gather`, `take_compressed`,
    `release_compressed`, `multipart_done`, `fail_multipart`, and `coding_field`;
  - `http::tls_hello`, which a program declares for its own type.

  `test/`, `server/`, `bench/`, `fuzz/`, and the package's own source keep the qualified
  or plain form.
- When the compiler rejects something it should accept, miscompiles, or the stdlib
  lacks something, work around it here, and reduce it to a minimal program for
  `docs/goose-findings.md` only if it meets the bar that file's introduction sets.
- Every finding names the Goose commit it was found on, the pin at the time (for a
  release, its commit). When one lacks it, recover it from this repository's history:
  the pin in the commit that added the entry.
- `docs/goose-findings.md` lists bugs first and feature requests after, each part from
  the least work a fix is expected to take to the most. Place a new entry by that
  order, and delete an entry once the pin has its fix (2026-10-14).
