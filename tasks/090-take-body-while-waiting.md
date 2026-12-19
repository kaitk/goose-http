# 090: A wait may take a request's body

Status: in-progress (asked for 2026-12-19, Waddle's change C). The body during a wait is
built and tested; the instruction counts remain, and two parts wait for a need
([decision](../docs/decisions.md#a-wait-may-take-a-requests-body)).

Waddle's change C: "A handler gets a request's head at once, then its body in pieces,
and can wait for a socket and write its response meanwhile, or cut it off whether or
not the client takes more, over HTTP/1.1 and h2." An upstream that answered during an
upload wasn't heard until the upload ended, since a wait held the body back.

## The change

`http::take_input(out)`, called in the call that began a wait, makes the wait take the
body: `BODY` pieces, then `END`, while it stands, on HTTP/1.1 and h2. Writing the
response meanwhile, at `BODY` and `WAKE`, and ending it before the body has ended,
needed no change: HTTP/1.1 then drops the rest up to `Config.max_drain` or closes, and
h2 resets the upload once its response has gone. HTTP/3 can't wait at all yet.

Found in review, and fixed:

- A body refused during such a wait didn't end the wait, so `serve_epoll`'s sweep,
  which passes over a waiting connection, would have kept it.
- On h2, a body past `Config.max_body` once the response had begun was dropped without
  a word: 413 can't go out then, and `refuse_stream` did nothing. The stream is now
  reset with `CANCEL`. This held without a wait too, for a response begun at `REQUEST`.

Not done, with reasons in the decision: a small body's head before its body (an opt-in
before parsing), `MORE` during the upload, and an abort that drops output the client
hasn't taken.

## Acceptance criteria

- [x] A unit test: a taking wait gets `BODY`, `BODY`, `END`, holds the pipelined
      request until its `WAKE`, and a chunk past `max_body` ends the wait with 413
      (`test/http/wait.goose`). Without the `fail` fix the last fails.
- [x] `/upload` in `test/outbound/outbound_loop.goose`, on `serve_epoll`, `serve`'s own
      ring, and its emulation, over HTTP/1.1 and h2c: the client sends the start of a
      long body and stops, the proxy forwards a probe from its first piece, and the
      backend's answer comes back. With `take_input` a no-op, each times out with 504.
- [x] `/open-big` there over h2c: a body past `max_body` after the response began
      gets `RST_STREAM` with `CANCEL` on each loop; before the fix, nothing.
- [x] `test/run_tests.py` passes on macOS and in an arm64 Linux container (2026-12-20)
- [ ] Instructions per request unchanged (`holds_input` and `h2_holds` test `waiting`
      first, as before)
- [ ] An opt-in for a small body's head before its body, and an abort, if Waddle's
      proxy shows it needs them
