# 073: io_uring send records by connection slot

Status: in-progress

`shim/uring.c` kept each connection's queued sends in a table indexed by fd number,
one table per worker. fd numbers are the process's, so every connection cost 24 bytes
in every worker's table: 1.5 KB a connection at 64 workers, 1.5 GiB at a million
connections. HttpArena's connections-1m profile scores memory per connection. The
records are now indexed by the connection's slot in the loop, the low 32 bits of its
tag ([decision](../docs/decision-history.md#io_uring-keeps-a-connections-sends-by-its-slot)).

## Acceptance criteria

- [x] Sends kept by slot; `ring_close` takes the tag and whether the receive is
  queued; a direct fd's shutdown count moves to its peer record. A fixture
  (`scripts/fixtures/uring_slots.c`, in `scripts/test-drain.sh`) checks that fd
  60000 leaves the table at 1,024 records, that a stale send's completion leaves the
  slot's next connection's sends whole and in order, and that a direct close waits
  for its shutdown.
- [x] `scripts/test.sh` (PORT=47080) and `scripts/test-examples.sh` pass on Tiamat,
  WSL2 kernel 6.18.58.1, 2026-12-11.
- [x] Memory per idle connection before and after, at 16 workers, plain and TLS: the
  decision has the table and how it was measured. Plain fell from 988 B to 517 B a
  connection at 100,000 connections, TLS from 4,092 B to 3,695 B at 60,000.
- [x] `bench/gate.sh` at `a558e9e4` against this change (`d672fe6f`), N 1000, RUNS 3,
  on Tiamat, 2026-12-11: instructions per request moved by -0.20% (pipelined),
  +0.23% (keepalive), -0.01% (json), -0.00% (gzip), and +0.01% (h2c). The gate
  builds the epoll loop, which doesn't use the ring, so it checks only that nothing
  else moved.
- [ ] HttpArena's connections-1m with Plod's entry on a goose-http release that has
  this, against its runs on the release before.
