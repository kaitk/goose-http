# 087: Resolving names for the loop, with a bound on lookup threads

Status: in-progress (asked for 2026-12-19, Waddle's change E). Built and tested,
on Windows and x86-64 Linux too; a test of a lookup that outlasts its call remains.

A proxy looks its upstreams' names up on a lane and connects on the worker's loop, but
the lookup lived only inside the blocking `connect`, and `connect_start` takes no name.
A lookup with a time limit runs `getaddrinfo` on a thread of its own, which the call
stops waiting for at the limit; nothing bounded how many such threads a resolver that
hangs would leave behind.

## The change

- `http::resolve(host, ms) -> Address[>..], Error` in `socket.goose`: a name's
  addresses in the resolver's order, up to `RESOLVED_MAX`; an address or `localhost` is
  its own, without a lookup. `http::connect_start(address, port)` takes each, and
  `http::format_address` writes one as text.
- `net_resolve` takes the most lookup threads allowed; each shim counts the threads
  running in the process (C11 atomics, `Interlocked*` on Windows), counted before the
  thread starts and released as it ends, and fails a lookup with `EAGAIN` at once at
  the bound. `resolve` and `connect` pass `RESOLVE_THREADS`, 64, fixed
  ([decision](../docs/decision-history.md#outbound-connections-blocking-on-a-lane-readiness-on-the-workers-loop)).
  A call with no limit runs on its caller's thread and isn't counted.
- The result is `Address`, flat data that `connect_start` takes without parsing again,
  rather than IP-literal text, which a list of strings would carry.

## Acceptance criteria

- [x] `test/outbound/outbound_blocking.goose`: addresses and `localhost` without a
      lookup, `LOCALHOST` resolved and connected with `connect_start`, a name with none,
      `EAGAIN` at a bound of 0, and a thread's place returned once it ends
- [x] `test/run_tests.py` passes on macOS and in an arm64 Linux container (2026-12-19)
- [x] `shim/net_win.c` compiles with Zig's MinGW target
- [x] Run on Windows: `outbound_blocking` passed at -O0 and -O2 at `6b97902b` (Ryzen 7
      5800X3D, Windows 11 Pro 10.0.26300, Git Bash, clang-cl 22.1.3, 2026-12-20)
- [x] `test/run_tests.py` on x86-64 Linux: 116 tests at -O0 and -O2 passed in WSL2
      (Ubuntu 26.04.1, kernel 6.18.58.1-microsoft-standard-WSL2, gcc 15.2.0, native
      io_uring), 2026-12-20
- [ ] A test that a lookup which outlasts its call keeps its place until it ends. It
      needs a resolver that hangs on demand, which no platform gives a test portably:
      as of 2026-12-19 only the place's return is checked.
