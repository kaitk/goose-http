# 090: A wait may take a request's body

Status: in-progress (asked for 2026-12-19, Waddle's change C). The body during a wait is
built, tested, and counted; two parts wait for a need
([decision](../docs/decision-history.md#a-wait-may-take-a-requests-body)).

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
- [x] Instructions per request: `http::answer`'s, which B, C, and D change, counted
      in-process, since `bench/gate.sh`'s server didn't start under callgrind here
      (task 086). A program called `answer` 20,000 and 40,000 times on one keep-alive
      connection, and the difference of cachegrind's totals (`--cache-sim=no`) over
      20,000 gave the count, exact to 0.1 across runs: M1 Pro, Docker Desktop's arm64
      VM (kernel 7.0.14-linuxkit), `ubuntu:26.04`'s gcc and valgrind 3.26, Goose
      v2026.6, one thread, 2026-12-20.

      | Request | v0.8.9 | after B | after D | after C |
      |---|---|---|---|---|
      | GET, answered at once | 1,391 | 1,388 | 1,390 | 1,391 |
      | POST with a body that came whole | 1,465 | 1,462 | 1,465 | 1,466 |
      | `later` at `REQUEST`, then `WAKE` | 1,738 | 1,740 | 1,741 | 1,742 |

      GET's path runs none of the changed lines, and moves by 3 with gcc's layout of
      `answer`; the wait's path gains 4, the checks B, C, and D added there. The
      loops' own costs on x86-64, under perf, v0.8.9 against `6b97902b`, which has B,
      C, and D: io_uring 1,843 and 1,845 instructions a request, epoll 1,778 and 1,775
      (task 089's table, 2026-12-20).
- [ ] An opt-in for a small body's head before its body, and an abort, if Waddle's
      proxy shows it needs them. Waddle's task 001 spike, on `6b97902b`, found one more
      (2026-12-20): `MORE` comes only once the request's body has ended, so a response
      that an upstream begins during an upload has no flow control to the client. A
      handler that waits for `MORE` there stalls until `body_ms`; the spike passes such
      a response on as it arrives instead. Waddle's task 004 decides whether it needs more
