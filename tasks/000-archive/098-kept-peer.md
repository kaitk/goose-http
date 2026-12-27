# 098: A connection's peer kept, and no body limit

Status: done (2026-12-23, in v0.8.23).

Three things a reverse proxy that tells its upstream the client's address on every
request (Waddle's tasks 008, 009, and 013) asked of goose-http; two are in:

- **A connection's peer, kept once asked for.** `http::peer` made a `getpeername` on
  each call, and Waddle calls it for each proxied request and h2 stream: 4.4% of a small
  `GET`'s instructions, user and kernel, against its 2% gate. On Linux, the shim's
  `net_conn_peer`, which `http::peer` now calls, keeps the address by descriptor once
  asked, in a table the workers share, and every close of a socket clears its entry
  ([decision](../../docs/decision-history.md#the-shim-keeps-a-connections-peer-once-its-asked-for)).
  The entry's fields are atomics, since the next connection on a descriptor may be
  another worker's. `net_peer` itself, which a program may call on a socket it closes
  itself, still asks each time. A program that never calls `peer` allocates no block
  and runs nothing new on a request's path: it has the 8 KiB table of block pointers,
  and each close a bounds check and the load of a null pointer. A program that calls it
  pays 20 bytes a descriptor, in 20 KiB blocks, once for the process. macOS and Windows
  still ask each call. A client that resets after its peer was kept still has its
  address on the requests in flight, where `getpeername` gave `ENOTCONN`.
- **No body limit, in `docs/api.md`.** `Config.max_body` had no documented "none". Set it
  to `1 << 62`: no body reaches it, since a `Content-Length` has at most 18 digits and
  a chunked or h2 body counts the bytes that have come. No code changes. A `-1` for
  none, as `Config.memory_budget` has, would be a check on the body's path.
- **Dropped: `send_compressed` with one call of `send`.** Waddle's task 008 found its
  plain `GET` 48 user instructions dearer once it called `send_compressed`, and took it
  for the C compiler inlining `send` less with more callers. `send_compressed` with one
  call, `send(out, if z.slot >= 0 { piece } else { data })` after the compression, cost
  Waddle's `get64` 18 more user instructions on io_uring and 12 on the emulated ring
  (below), and left goose-http's own server where it was, so it went.

## Acceptance criteria

- [x] `test-http.sh`'s `peers` and `h2-peers`, on every loop (io_uring, the emulated
  ring, direct descriptors, and `serve_epoll`), over TLS and plain: `/client` from
  127.0.0.2 and 127.0.0.3 in turn, on HTTP/1.1 and two h2 streams a connection, each gets
  its own connection's address and port. With `net_close`'s clearing taken out, both
  fail on the emulated ring and epoll, and with the io_uring close's, on io_uring.
- [x] `scripts/fixtures/peer_reuse.c`, in `test-drain.sh`: a kept peer outlives a
  client's reset, and once its descriptor is closed and given to a connection from
  another address, another thread reads the new address and port. It fails with
  `net_close`'s clearing taken out, and passes five runs each under ThreadSanitizer with
  gcc 16 and clang 21. It also reads descriptor 1,048,575, the table's last; 1,048,576,
  the first it doesn't keep, is past Linux's default `fs.nr_open` and skipped here.
- [x] `scripts/fixtures/peer_race.c`, in `test-drain.sh`: four threads accept and close
  5,000 connections from two addresses, each kept peer checked against `getpeername`.
  With `net_close`'s clear moved after `close(2)`, 500 connections caught it in 20 runs
  of 20.
- [x] `scripts/test.sh` on Tiamat: all passed. The fuzz targets from `fuzz/seeds/`, 120 s
  each: no finding.
- [x] Instructions per request unchanged for a request that doesn't call `peer`, and one
  `getpeername` fewer for one that does, below.

## Instructions per request

Tiamat (Ryzen 7 5800X3D, WSL2 kernel 6.18.58.1), 2026-12-23, no box, gcc, Goose
`v2026.6`. Before is `v0.8.22` (`40fe8ebb`); after, this change, with plain fields at
first and then with the atomics the release has.

goose-http's benchmark server, built by `bench/build.sh` with `ONLY=goose`, measured as
`bench/count.sh` does, with kernel instructions and system calls added to `perf stat`:
one worker on CPU 0, h2load on CPUs 4-15 with 8 threads, 256 connections, 16 in flight
each, 3,000,000 requests, two runs, which agreed within 0.1 user and 4 kernel
instructions. `/plaintext` calls no `peer`; `/client` calls `peer` twice, once itself and
once through `http::client`.

| Loop, target | User, before | Plain | Atomics | Kernel, before | After | Calls, before | After |
|---|---:|---:|---:|---:|---:|---:|---:|
| epoll, `/plaintext` | 829.4 | 829.4 | 829.4 | 1,023 to 1,028 | 1,025 to 1,028 | 0.126 | 0.126 |
| epoll, `/client` | 3,555.4 | 3,551.4 | 3,567.4 | 3,646 to 3,648 | 1,039 to 1,041 | 2.126 | 0.126 |
| io_uring, `/plaintext` | 884.8 | 884.8 | 884.8 | 959 to 961 | 959 to 961 | 0.002 | 0.002 |
| io_uring, `/client` | 3,606.3 | 3,602.3 | 3,618.3 | 3,559 to 3,561 | 966 to 969 | 2.002 | 0.002 |

The atomics cost 8 user instructions a kept read over the plain fields, four 4-byte
loads in place of one 16-byte copy, and `net_conn_peer` a call more.

`/client` went from 434k to 1.09M requests a second on epoll, and from 534k to 1.39M on
io_uring, in these runs.

Waddle at `cb78a03`, its `waddle.goose` importing each tree by path, `bench/counts.sh`
with `get64` (wrk, 64 connections, 5 s), one worker on CPU 0, six runs before, two with
this change's plain fields, two with the `send_compressed` change too, and two with the
atomics; per request:

| Ring | User, before | Plain | With send_compressed | Atomics | Kernel, before | After | Calls, before | After |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| io_uring | 15,238 to 15,240 | 15,234, 15,237 | 15,253 to 15,259 | 15,240, 15,248 | 34,826 to 34,888 | 33,519 to 33,568 | 4.06 | 3.06 |
| emulated | 15,625 to 15,634 | 15,629, 15,631 | 15,643 to 15,648 | 15,637, 15,637 | 36,272 to 36,398 | 34,944 to 35,004 | 8.06 | 7.06 |

User and kernel instructions together fall about 1,310 a request on both rings, 2.6%
of io_uring's 50,100: the `getpeername` a proxied request made, now made once a
connection.
