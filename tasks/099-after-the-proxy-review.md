# 099: goose-http after the proxy work, reviewed

Status: todo

Waddle, a reverse proxy on goose-http, asked for many changes between v0.8.8 (its first
pin, 2026-12-18) and v0.8.25 (2026-12-24):
- outbound connections and their pool;
- a connection's peer, kept;
- the cut without `close_notify`;
- `mail_wait` without its spin;
- forwarded headers;
- the STARTED event;
- log and metrics hooks;
- and more: see `CHANGELOG.md`.

Each was reviewed and measured alone. This task looks at them together, once Waddle's
tasks through 013 are done:
- what they cost the server that existed before them;
- whether the code they added, the event loops above all, can be made simpler without
  losing speed;
- whether it is still safe.

Start after Waddle's task 013 is done, so the changes it needs are in.

## Steps

1. **Speed, before and after.**
   - Measure v0.8.8 and the latest release on the same machine with the same harness
     (`agents/benchmarks.md`). Use the same scenarios: small `GET`s, uploads, static files,
     h2 and TLS, on io_uring, the emulated ring, and epoll.
   - Record user and kernel instructions per request, requests a second, latency, and
     memory per connection.
   - Explain each difference over 1% by the change that made it. Where a change cost a
     program that doesn't use it, that is a finding.
2. **The code, read whole.**
   - Read the three event loops (io_uring, the emulated ring, epoll), mail and lanes, and
     the outbound client.
   - List what is duplicated across loops, what a later change made redundant, flags or
     states that could merge, and comments that history has outdated.
   - For each simplification, measure it. Keep only those that cost nothing in step 1's
     scenarios; record the ones dropped and why.
3. **A fresh security review.**
   - Review the whole server, not the diff, by `agents/security.md`:
     - parsing (h1, h2, h3, forwarded headers);
     - buffers and their limits;
     - the outbound client and pool;
     - the peer table;
     - mail;
     - TLS shutdown;
     - every path that takes bytes from a peer.
   - Run the fuzz targets longer than CI does, and HttpArena's resilience suite.
   - Get a Codex review and an adversarial review. Weigh each finding against how nginx,
     HAProxy, and Envoy handle the same case.

## Notes

- **Cold code in the loop (2026-12-25).** Waddle's small `GET` (its `bench/counts.sh`,
  get64) rose about 43 user instructions a request from v0.8.25 to v0.8.29: about 27 in
  v0.8.27, of which 13f1899d about 13 and dbfecedd about 14, and 16 in v0.8.29's
  in-place answering. goose-http's own `count.sh` barely moved, and putting the cap
  checks behind a single flag didn't help: gcc inlines the cold cap and replay code into
  `spin` and `pump`. Revisit it if Goose gains a `noinline` or cold marker, or another way
  to keep cold code out of the loop.

## Acceptance criteria

- [ ] A table of v0.8.8 against the latest release, per scenario and loop, with each
      difference over 1% explained.
- [ ] Simplifications that cost nothing are merged; the rest are recorded with their
      numbers.
- [ ] The security review's findings are each fixed, or recorded with the reason they
      aren't.
- [ ] A release with the results, and its numbers in this file.
