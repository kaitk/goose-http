# 089: The ring closes a connection whose response ends short at a WAKE

Status: in-progress (asked for 2026-12-19, Waddle's change H). Fixed and tested; the
instruction counts remain.

A proxy whose upstream fails mid-response ends the response short at the `WAKE` that
tells it. `end` writes nothing for a `Length` response with bytes left, and clears
`keep_alive`, so the connection closes. On `serve_epoll` the client then saw the close;
on `serve`, io_uring and its emulation alike, the connection stayed open and the client
waited for the rest. Waddle reproduced it with its task 001's spike, on v0.8.8.

## The cause

A connection that `answer` leaves `CLOSING` is shut down by `drain`, which `sent` calls
when a send completes. A close with nothing written queues no send, so nothing called
it. Nor did a close whose last send the socket took at once. `pump` now flushes and
drains when the connection leaves `OPEN`, and so does the sweep's 408. `drain` waits
while a send is queued, so output still unsent keeps the connection, as `3d790410`
decided. Only a connection that closes takes that path.

## Acceptance criteria

- [x] `/cut` in `test/outbound/outbound_loop.goose`: a request without
      `Connection: close` gets part of a response, and once its backend closes, EOF,
      on `serve_epoll`, `serve`'s own ring, and its emulation. Without the fix the
      ring and the emulation keep the connection open.
- [x] `test/run_tests.py` passes on macOS and in an arm64 Linux container, native
      io_uring included (2026-12-20)
- [ ] Instructions per request unchanged on io_uring and epoll
