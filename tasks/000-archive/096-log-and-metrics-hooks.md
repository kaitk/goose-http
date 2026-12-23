# 096: What an access log and metrics need from the loop

Status: done (2026-12-23, in v0.8.22).

A proxy that logs each request and serves Prometheus metrics, as Waddle plans, needs five
things of goose-http, none on a request's path:

- **A write a full or closed pipe can't break.** Goose's `write_stdout` is stdio's
  `fwrite`: a lane blocked in it by a full pipe holds stdout's lock, and the runtime's
  flush at exit waits on that lock for good; a closed pipe raises `SIGPIPE`. Added
  `http::write_fd(fd, data)`, `write(2)` until all is written, with `SIGPIPE` blocked in
  the calling thread.
- **The loop's refusal at `CLOSED`.** A body past `max_body`, a bad chunk, or a body that
  stops coming gets 413, 400, or 408 from the loop, and the handler only `CLOSED`, which
  it couldn't tell from a client that left. `ev.status` at `CLOSED` now carries the
  refusal's status, and 0 when the loop wrote none. HTTP/1.x keeps it in the exchange's
  `stream.status`, which a refusal sets with `answered` (`refused`), and `abandon` reads
  it only for an exchange that is answered with its body not skipped: a handler's own
  answer always skips the rest of the body. h2 and HTTP/3 pass it to their abandon from
  the refusal, which calls it first.
- **The worker's open connections.** `http::open_connections()`, the count the loop keeps
  for `max_conns` plus HTTP/3's, set only around the `WORKER` and `STARTED` calls, and -1
  elsewhere.
- **`http::cgroup_limit()` and `http::stops()` as API.** Both existed; `docs/api.md` now
  documents them, and `test/http/cgroup_and_stops` tests them.
- **A fuzz target for `forwarded.goose`.** `fuzz_forwarded`: `forwarded_client` against
  a plain walk from the nearest hop, with `in_network` against a bit-by-bit check, and
  `node`, `network`, and `ipv6_into` round-tripped through `format_address`.

The fuzz target's reference walk took `forwarded_client`'s rule for a `Forwarded`
element it can't read: stop reading the line. Review found the rule wrong, since the
hops after the element are nearer the server and a trusted proxy's own: a client could
write `junk,` and pass for its proxy. `forwarded_client` now goes on after the
element's comma outside a quoted string, and stops only at a quoted string that doesn't
end or holds a byte it can't. The reference finds that comma with a scan of its own from
the element's start; `fuzz/seeds/forwarded/skip` and `skip_quoted`, and
`test/api/addresses`, have the cases.

## Acceptance criteria

- [x] `scripts/test-write-fd.py`: a pipe, a file, a closed pipe's `-EPIPE` with the
  process alive, and 1 MiB to a pipe read slowly, whole.
- [x] `test/http/closed_status`: on `serve_epoll`, `serve` (io_uring here), and the
  emulated ring, 413 for a chunk past `max_body`, 400 for a chunk size that isn't hex,
  408 for a body that stops coming, and 0 for a client that leaves, over HTTP/1.1; on
  h2c, 413, 500 for a dropped body left unanswered, and 0.
- [x] `scripts/test-worker-mail.py`: `open_connections()` 0 at `STARTED`, 4 at a
  `WORKER` call with three waiting exchanges and the sender's connection open, -1 at
  `REQUEST`, on io_uring, the emulated ring, and `serve_epoll`.
- [x] `test/http/cgroup_and_stops`.
- [x] `fuzz_forwarded` from `fuzz/seeds/forwarded`: 4.2 M executions in 300 s, then
  2.0 M in 180 s after the trusted networks grew, with no finding (Tiamat, clang 21,
  2026-12-23).
- [x] `scripts/test.sh` on Tiamat: all passed. An earlier run's `http/ring_buffers` at
  -O2 answered 27 of 64 with direct descriptors once, and passed alone three times, as
  v0.8.21's did twice.
- [x] Instructions per request unchanged, below.

## Instructions per request

`bench/count.sh` (perf stat on the server alone, one worker on CPU 0, h2load 256
connections with 16 in flight, N 5,000,000, 3 runs), the benchmark server built by
`bench/build.sh` with `ONLY=goose` at v0.8.21 and with this change, on Tiamat (Ryzen 7
5800X3D, WSL2 kernel 6.18.58.1), 2026-12-23, no box. User instructions per request,
each run:

| Loop | v0.8.21 | This change |
|---|---:|---:|
| epoll | 829.3, 829.3, 829.4 | 829.4, 829.3, 829.4 |
| io_uring | 884.7, 884.7, 884.7 | 884.7, 884.7, 884.7 |

No request runs the new code, so no loop's run was measured beyond these.
