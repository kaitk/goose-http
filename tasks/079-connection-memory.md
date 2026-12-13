# 079: Memory per connection

Status: in-progress (asked for 2026-12-13)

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

### Where the memory goes (2026-12-13)

Tiamat (Ryzen 7 5800X3D, WSL2 kernel 6.18.58.1, Ubuntu 26.04). goose-http's own
`server/server_tls.goose` at `a921f2fc`, built by `scripts/build.sh` (`TLS=1`), on
CPUs 0-3 with `WORKERS=4` and `IDLE_MS=600000`, run with `LOOP=uring` or `LOOP=epoll`.
The number is the process's `Private_Dirty` in `/proc/<pid>/smaps_rollup`. Idle: a
Python client on CPUs 8-15 opened N connections, made one `GET /plaintext` on each
(h2 by prior knowledge on the h2c port, TLS 1.3 with ALPN `http/1.1` or `h2`), read
the answer, and held them. Busy: h2load 1.68 on CPUs 8-15, 8 threads, for 10 s,
sampled 8 s in: `/plaintext` with `--h1 -m 1` for h1, HttpArena's
`/baseline2?a=1&b=1` with `-m 100` for h2c and h2, and its 20 static files
(`static-h2-uris.txt`, its `Accept-Encoding`, `-m 32`) as static-h2. One run each.
A connection's cost is the slope from 1,024 connections to 4,096; every request
answered 2xx.

| Per connection | h1 | h1 over TLS | h2c | h2 | static-h2 |
|---|---|---|---|---|---|
| io_uring, idle | 0.42 KB | 3.50 KB | 31.3 KB | 34.4 KB | |
| epoll, idle | 0.25 KB | 3.25 KB | 31.2 KB | 34.2 KB | |
| io_uring, busy | 0.27 KB | 3.95 KB | 31.1 KB | 34.9 KB | 30.8 KB |
| epoll, busy | | | 31.2 KB | | |

A worker costs 375 KB on io_uring and 363 KB on epoll (1, 2, and 4 workers with no
connections: 2.09, 2.46, and 3.21 MB, and 2.08, 2.44, and 3.16 MB). Busy static-h2's
peak (`VmHWM`) ran 30 to 50 MB above its sample at 1,024 and 4,096 connections, while
the connections were opening.

The parts, by size in the generated C (`goose -o`, then `sizeof`):

| Part | Bytes | Paid by |
|---|---|---|
| `H2Conn` | 31,660 | every h2 connection |
| - its two `HpackTable`s | 2 × 9,033 | each holds 8,192 bytes of entries, twice the 4,096-byte table |
| - kept response heads (`h2_head`) | about 9,400 | 24 heads of 320 bytes and their 64-byte blocks |
| - kept requests (`field_block`) | about 2,700 | 8 requests of 256 bytes and their blocks |
| - open streams' list | 1,024 | 256 `i32`s |
| OpenSSL's state | about 3,100 | every TLS connection (h1 over TLS less h1) |
| `H2Stream` | 369 | each open stream, freed once answered |
| The loop's slot (`RingConn`, `EpollConn`) | 257, 259 | every connection |
| `H3Conn` | 10,087 | every h3 connection, 3,333 of it its three packet spaces |

An h2 connection is the `H2Conn`, and busy costs about what idle does: these handlers
answer within the pass that reads the request, so streams don't pile up. The HPACK
tables are 57% of it and the kept heads 30%. h3 wasn't measured: Docker's
`h2load-h3` image with host networking reached no server in the WSL distribution (no
packets came back), and the distribution has no aioquic; `H3Conn`'s size stands in.

### The replay in a run that grows (2026-12-13)

The older heads and requests moved from `H2Conn`'s fixed arrays to a run of the
worker's spill pool each, which grows by doubling, up to 23 heads or 7 requests, as
the connection keeps them, and goes back as it closes. The last head and the last
request stay inline, as do the slots' lengths. `H2Conn` falls to 20,620 bytes: a
connection whose heads don't vary, as on baseline-h2c, keeps no older heads, and an
idle one none at all. A connection that keeps 20 files' heads holds about what it
held before ([decision](../docs/decisions.md#h2s-older-heads-and-requests-take-a-run-that-grows)).

goose-http's server, as above, `a921f2fc` against the change, `Private_Dirty` in MB:

| | `a921f2fc` | Run that grows |
|---|---|---|
| Idle h2c, 1,024 / 4,096 | 37.1 / 133.3 | 25.9 / 89.0 |
| Idle h2, 1,024 / 4,096 | 40.7 / 146.5 | 29.6 / 102.2 |
| Busy h2c, 1,024 / 4,096 | 38.8 / 134.6 | 27.5 / 90.4 |
| Busy static-h2, 1,024 / 4,096 | 76.2 / 170.5 | 66.0 / 135.6 |
| Per idle h2c connection | 31.3 KB | 20.6 KB |

Plod's entry, as task 072's "Kept heads for files" built it (Plod `v0.5.20`,
`-O3 -march=native`), its goose-http `v0.6.5` package replaced by `a921f2fc` or by
the change, 4 workers on CPUs 0-3, h2load 1.68 on CPUs 8-15 with 8 threads:

- static-h2, 256 connections, 3 s warm-up then 10 s, 6 rounds alternated
  (`a921f2fc` first in odd rounds): `a921f2fc` 390.8, 393.1, 393.0, 392.1, 391.6,
  389.6 K requests a second; the change 394.6, 394.7, 389.9, 391.4, 375.5, 384.5 K.
  Paired mean -3.3 K (-0.8%), 95% -10.7 to +4.1 K: within the runs' spread, the
  median pair -1.9 K, and -0.7 K without round 5. All 2xx.
- static-h2, one run each, `Private_Dirty` 8 s in: 56.7 against 55.9 MB at 1,024
  connections (367.0 and 377.9 K requests a second), 167.5 against 165.8 MB at 4,096
  (330.6 and 339.8 K). Every connection keeps most of the 20 heads, so little goes.
- baseline-h2c (`/baseline2?a=1&b=1`, `-p h2c -m 100`), 4,096 connections, two runs
  each: 141.9 and 142.1 MB against 97.5 and 97.6 MB, 31% less; 5.50 and 5.48 M
  requests a second against 5.43 and 5.23 M.

Logs: WSL `~/work/memory/logs`.

### The run restarts as the table changes (2026-12-13)

As `3487ad3b` left it, a change in the HPACK encoder's table dropped the kept heads
(`h2_head` set `older_count` to 0) but not the slot the next one goes to
(`older_next`), and a change in the decoder's table did the same to the kept requests
(`before_count`, `before_next`). Every response carries `Date`, which changes the
encoder's table once a second, so the next slot walked on and the run grew to its cap
of 23 heads, though a connection kept about 6. Both now restart at slot 0 too.
`test/h2/head_replay.goose` and `test/h2/driver.goose` keep heads and requests across
six table changes: the runs hold 2 slots, against 16 and 7 before.

Plod's entry, as above, its goose-http package at `842cf996` (base, the parent) or at
the change, 4 workers on CPUs 0-3 of Tiamat (Ryzen 7 5800X3D, WSL2 kernel
6.18.58.1); h2load 1.68 on CPUs 8-15, 8 threads, 4,096 connections, 3 s warm-up then
10 s, `Private_Dirty` 8 s in; baseline-h2c (`/baseline2?a=1&b=1`, `-p h2c -m 100`)
and json-h2c (`-i json-h2c-uris.txt -p h2c -m 32`); 5 rounds alternated, base first
in odd rounds. Every request answered 2xx. Requests a second in K, memory in MB:

| Round | baseline-h2c base | change | json-h2c base | change |
|---|---|---|---|---|
| 1 | 5,219 | 5,456 | 1,053.8 | 1,046.7 |
| 2 | 5,396 | 5,388 | 1,060.8 | 1,021.0 |
| 3 | 5,467 | 5,449 | 1,065.5 | 1,060.3 |
| 4 | 5,450 | 5,442 | 1,008.0 | 1,051.8 |
| 5 | 5,448 | 5,375 | 1,046.7 | 1,062.4 |
| Memory | 98.5-99.6 | 98.5-99.8 | 158.2-160.3 | 119.7-121.4 |

baseline-h2c's paired mean is +26 K (+0.5%; pairs +237, -8, -18, -8, -73 K), and
json-h2c's +1.5 K (+0.1%; -7.1, -39.7, -5.2, +43.8, +15.7 K): both within the runs'
spread. json-h2c's memory falls 38 MB, 24%; baseline-h2c's, whose heads don't vary,
holds.

For context, the same A/B of `3487ad3b` against its parent `a921f2fc` showed no cost
in requests a second either: baseline-h2c's paired mean +82 K (+1.6%; pairs +235,
+255, -68, -16, +3 K), json-h2c's +13 K (+1.3%; +16, +17, +7, +39, -12 K), all 2xx.
baseline-h2c's memory fell from 143.5-145.4 MB to 99.0-100.4 MB, but json-h2c's
rose from 143.2-144.8 MB to 158.7-162.3 MB, for the walk this fixes.

Logs: WSL `~/work/replay-reset/logs`.

## Acceptance criteria

- [x] Memory per idle and per busy connection, by loop and protocol (h1, h1 over TLS,
  h2c, h2, h3), and per worker, measured, with the largest parts named: an h2
  connection is 31 KB, 57% of it the two HPACK tables and 30% the kept heads; TLS adds
  3.1 KB, an h1 connection 0.25 to 0.42 KB, a worker 375 KB; h3 by `H3Conn`'s size
  only ("Where the memory goes, 2026-12-13")
- [x] `H2Conn`'s replay kept at the size it uses, with static-h2's requests a second
  held: 31.3 KB to 20.6 KB an idle h2c connection, 31% less on baseline-h2c at 4,096
  connections, static-h2 within its spread ("The replay in a run that grows,
  2026-12-13")
- [ ] The next largest parts packed with Goose's variable-class layouts, each measured
  in RSS at 1,024 and 4,096 connections and in requests a second
