# 087: Resolving names for the loop, with a bound on lookup threads

Status: in-progress (asked for 2026-12-19, Waddle's change E). Built and tested; Windows
and x86-64 Linux runs remain.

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
  ([decision](../docs/decisions.md#outbound-connections-blocking-on-a-lane-readiness-on-the-workers-loop)).
  A call with no limit runs on its caller's thread and isn't counted.
- The result is `Address`, flat data that `connect_start` takes without parsing again,
  rather than IP-literal text, which a list of strings would carry.

## Acceptance criteria

- [x] `test/outbound/outbound_blocking.goose`: addresses and `localhost` without a
      lookup, `LOCALHOST` resolved and connected with `connect_start`, a name with none,
      `EAGAIN` at a bound of 0, and a thread's place returned once it ends
- [x] `test/run_tests.py` passes on macOS and in an arm64 Linux container (2026-12-19)
- [x] `shim/net_win.c` compiles with Zig's MinGW target
- [ ] Run on Windows
- [ ] A test that a lookup which outlasts its call keeps its place until it ends. It
      needs a resolver that hangs on demand, which no platform gives a test portably:
      as of 2026-12-19 only the place's return is checked.
