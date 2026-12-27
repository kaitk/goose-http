# 088: An upgraded exchange holds its client's bytes while it waits

Status: done (asked for 2026-12-19, Waddle's change D; done 2026-12-20).

An upgraded exchange gets its client's bytes as `BODY` while it waits
([decision](../../docs/decision-history.md#an-upgraded-connection-is-read-while-it-waits)). A
proxy relaying a WebSocket waits for its upstream to take more with
`wait_socket(out, up, WRITABLE, ms)`, and meanwhile the client's bytes keep coming:
it had to hold them without a bound, or close.

## The change

`http::hold_input(out)`, called in the call that began a wait, makes that wait hold the
client's bytes back, as a wait holds them for any exchange that isn't upgraded, until
its `WAKE` or `TIMEOUT`. The loops' path for held input is unchanged: `serve_epoll`
stops reading at a full read buffer, and `serve` stops receiving once it holds a read
buffer's worth, past it by the receives already completed, as for any held input. The hold lives in the sign of `Stream.wait_ms`, which each `later` sets
again ([decision](../../docs/decision-history.md#an-upgraded-connection-is-read-while-it-waits)):
no field, and no code on a path that doesn't wait. HTTP/1.1 only, as upgrades are.

## Acceptance criteria

- [x] A unit test: a held wait gets no `BODY`, gets it at its `TIMEOUT`, and the next
      wait, unasked, takes the bytes; the held wait's timer falls due at its time
      (`test/http/wait.goose`). With the hold ignored, or its time not decoded, it
      fails.
- [x] `/held` in `test/outbound/outbound_loop.goose` on `serve_epoll`, `serve`'s own
      ring, and its emulation: a piece sent during a held wait comes after the wait's
      end
- [x] `test/run_tests.py` passes on macOS and in an arm64 Linux container (2026-12-20)
- [x] Instructions per request: `http::answer`'s, counted in-process, unchanged but for
      gcc's layout, and +1 on a wait's path (task 090's table). `bench/gate.sh`
      couldn't run (task 086). On x86-64, the loops' own counts under perf, v0.8.9
      against `6b97902b`, moved by under 0.3% on io_uring and epoll (task 089's table,
      2026-12-20).
