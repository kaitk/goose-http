# 079: Memory per connection

Status: todo (asked for 2026-12-13)

The board's memory column puts several of goose-http's lighter competitors well below
Plod's entry. Plod's rows on HttpArena's run of 2026-12-13 (64 workers):
`baseline-h2c` 240 MiB at 256 connections and 354 MiB at 4,096, `json-h2c` 314 and
462 MiB at 1,024 and 4,096, `static-h2` 467 and 625 MiB at 256 and 1,024, and
`gateway-64` 1.4-1.6 GiB. Find where the memory goes and pack it, using what Goose
offers for it: packed layouts without padding, variable-class arrays whose length is
stored inline (`T[varint]`), and values held as one inline block, so that a connection
pays for what it holds rather than for its largest case (spec §3.3).

The first candidate is `H2Conn`'s head and request replay, whose arrays are inline and
fixed. Since `33e81815`, which keeps 24 response heads of up to 320 bytes for static
files (task 072), the response side takes about 9.4 KB of each h2 connection, 6.6 KB more than
before, whether the connection's heads repeat or not. On the board's largest h2 runs
that adds about 6.6 MiB at 1,024 connections and 26.5 MiB at 4,096 (`baseline-h2c` and
`json-h2c`, +7.5% and +5.7% of their rows), heads that fit in the earlier eight slots.
A file's head encoded against the static table only is the same on every connection,
so a worker could keep those once instead.

## Acceptance criteria

- [ ] Memory per idle and per busy connection, by loop and protocol (h1, h1 over TLS,
  h2c, h2, h3), and per worker, measured, with the largest parts named
- [ ] `H2Conn`'s replay kept at the size it uses, or shared by a worker, with
  static-h2's requests a second held
- [ ] The next largest parts packed with Goose's variable-class layouts, each measured
  in RSS at 1,024 and 4,096 connections and in requests a second
