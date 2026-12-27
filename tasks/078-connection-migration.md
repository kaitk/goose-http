# 078: Moving connections between workers when load is uneven

Status: todo (asked for 2026-12-12). A design study, not an implementation.

Each worker runs one loop and owns its connections for their lifetime
([decision](../docs/decision-history.md#workers-own-their-connections)), so a connection stays
on the worker that accepted it. When load is skewed, only those workers do the work: a
reverse proxy that holds a few long-lived keep-alive connections, or HttpArena's
reference-only `uneven-con` profile, which opens 64,000 keep-alive connections and then
keeps only 1,024 of them busy, on 2 server CPUs. Thread-per-core servers score about
0.05-0.1 of their even rate there; servers that move work score above 1. Plod's entry
doesn't subscribe to `uneven-con` (2026-12-12), so this task isn't about the benchmark:
the question is whether real deployments need connections to move.

The study ends in a recorded decision: keep thread-per-core as it is, and say why, or
migrate connections, with a design. Building it is a separate task.

## Questions

- **First, survey other servers' approaches** to uneven load, before any design: those
  that move connections or work between threads, and thread-per-core ones that don't.
  The survey's findings stay outside the repository; the repo records only
  goose-http's own design and decision, and their reasons.

- **Is the skew real for goose-http's users?** Proxies and load balancers in front of
  the server, HTTP/1.1 keep-alive pools, and h2 and h3 connections that carry many
  streams each. `SO_REUSEPORT` spreads connections, not requests; macOS and Windows
  workers share a listener (`docs/architecture.md`, "Workers and connections").
- **Detection.** What load signal, for example per-thread CPU time read without a
  syscall per request; how often it's read; and the thresholds and hysteresis that keep
  ordinary bursts from moving connections. The request path's cost must be about zero
  (AGENTS.md, "Keep changes small").
- **Which connections can move, and when.** Plain HTTP/1.1 between requests, with
  nothing read and nothing queued, is the easy case. TLS, h2 (stream state outside
  the slot), WebSocket, and h3/QUIC, where each worker has its
  own UDP socket and the connection IDs route datagrams.
- **The mechanics, per loop.**
  - io_uring: cancel the multishot receive kept in flight and wait for its completion,
    or move only connections with none in flight; what becomes of a provided buffer
    the receive holds.
  - epoll: `EPOLL_CTL_DEL`, then add on the target.
  - `Config.ring_direct`: a direct descriptor can't leave its ring without
    `IORING_OP_FIXED_FD_INSTALL`, which an earlier decision rejected
    ([decision](../docs/decision-history.md#direct-descriptors-and-rings-past-the-first-behind-configring_direct)).
    Do such connections stay put, or does the setting rule migration out?
  - IOCP and kqueue: what a move needs on each, or whether they stay out of scope.
  - The handoff: the fd and peer address through the existing mailboxes
    (`mail.goose`), and the target adopting the connection as it would a fresh accept.
- **Who sheds what to whom.** Target selection, and a limit on moves per interval.
- **Interactions.** `Config.max_conns` on the target, `Config.idle_ms` and the timers a
  connection carries, graceful shutdown with a move in flight, the per-worker memos
  (HTTP/1.1's `FieldsMemo`, h3's `H3FieldsMemo`), and io_uring's per-slot send records
  (task 073).
- **Cost.** A size estimate (a first guess: 400-700 lines with tests); the risks: moves
  that don't help on scored workloads, fairness, and latency spikes during a handoff;
  and how to measure it: a local harness with uneven load, and checks that even-load
  profiles don't regress.
- **What it reverses.** Migration would replace "Workers own their connections" and
  revisit the `SO_INCOMING_CPU` result of
  [placement stays off main](../docs/decision-history.md#placement-stays-off-main-after-bare-metal-linux).
  Say what `docs/decisions.md` and `docs/architecture.md` ("Workers and connections")
  must then say.

## Acceptance criteria

- [ ] A survey of other servers' approaches to uneven load, done before the design and
  kept outside the repository
- [ ] An answer to each question above, with the evidence for it: deployments,
  measurements, or the code that settles it
- [ ] If connections should move: a design covering detection, eligibility, each loop's
  mechanics, the handoff, and the interactions, with its size and its measurement plan
- [ ] The decision recorded in `docs/decisions.md`, dated, with what was rejected; and
  `docs/architecture.md` updated if the design goes ahead
