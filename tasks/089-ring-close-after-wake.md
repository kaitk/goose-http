# 089: The ring closes a connection whose response ends short at a WAKE

Status: done (asked for 2026-12-19, Waddle's change H; done 2026-12-20).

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
- [x] Instructions per request unchanged on io_uring and epoll, v0.8.9 against
      `6b97902b`, on x86-64 (2026-12-20). `bench/gate.sh` couldn't count: its server,
      at either commit, stopped at startup with "cannot reserve data stack address
      space" under valgrind 3.26 in Docker Desktop's VM, with `--tool=none` too, as on
      the M1 (task 086). Counted instead with `ONLY=goose bench/build.sh` at each commit
      and `bench/instructions.sh` as root (`RUNS=3`, the servers interleaved): Ryzen 7
      5800X3D, WSL2 Ubuntu 26.04.1, kernel 6.18.58.1-microsoft-standard-WSL2, gcc
      15.2.0, Goose v2026.6, perf 7.0.14, one worker on CPU 0, wrk pipelined 16 deep
      at 256 connections. Medians of three runs, per request:

      | Loop | Count | v0.8.9 | `6b97902b` | Change |
      |---|---|---|---|---|
      | io_uring | instructions | 1,843 | 1,845 | +0.1% |
      | io_uring | user instructions | 859 | 861 | +0.2% |
      | epoll | instructions | 1,778 | 1,775 | -0.2% |
      | epoll | user instructions | 822 | 821 | -0.1% |

      `bench/count.sh` (user instructions of the server's process, 10 M requests, one
      run) agreed: io_uring 881.2 and 882.3, epoll 838.8 and 838.3.
