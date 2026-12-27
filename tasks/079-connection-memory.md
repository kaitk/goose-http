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
held before ([decision](../docs/decision-history.md#h2s-older-heads-and-requests-take-a-run-that-grows)).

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

### HPACK tables in runs that grow (2026-12-13)

The two `HpackTable`s were 2 × 9,033 bytes of `H2Conn`'s 20,620: each held 8,192
bytes for names and values and a ring of 128 entries, whatever it held. Each table's
contents were printed as its connection closed, in Plod's entry with h2load at 64
connections for 3 s. The decoder, which h2load's encoder fills, held 2 entries and 55
bytes of names and values on baseline-h2c and json-h2c (`user-agent`, `:authority`),
and 3 entries and 88 bytes on static-h2 (`accept-encoding` too). The encoder held 6
entries and 180 bytes on baseline-h2c, 7 and 190 on json-h2c, and 15 and 408 on
static-h2 (`content-type`s, `server`, `vary`, and a `date` for each second the
connection lived).

A table now keeps its entries in a run of its thread's `hpack_runs` slice pool: a ring
of 6-byte entries, then the names and values. The first run holds 8 entries and 256
bytes, which all of the above but static-h2's encoder fit, and a run doubles as its
entries or bytes need, up to 128 entries and 8,192 bytes. The live bytes move to the
front only while they then fill half the run or less, so each byte added still moves
at most once on average. `hpack_free` gives the run back as the connection closes
(`h2_release`). `HpackTable` falls to 105 bytes and `H2Conn` from 20,620 to 2,764
([decision](../docs/decision-history.md#hpack-tables-take-a-run-that-grows)).

goose-http's own server, as in "Where the memory goes" (`server/server_tls.goose`,
`TLS=1 LOOP=epoll` build, run with `LOOP=uring`, 4 workers on CPUs 0-3, h2load 1.68 on
CPUs 8-15), its parent `1094bf6b` against the change, one run each,
`Private_Dirty` in MB:

| | `1094bf6b` | Runs that grow |
|---|---|---|
| No connections | 3.2 | 3.3 |
| Idle h2c, 1,024 / 4,096 | 25.9 / 89.0 | 8.4 / 19.8 |
| Idle h2, 1,024 / 4,096 | 29.5 / 102.2 | 12.3 / 33.2 |
| Busy h2c, 1,024 / 4,096 | 27.6 / 90.3 | 10.9 / 23.8 |
| Busy static-h2, 1,024 / 4,096 | 66.8 / 134.6 | 51.1 / 71.3 |
| Per idle h2c connection | 20.5 KB | 3.7 KB |
| Per idle h2 connection | 23.7 KB | 6.8 KB |

Plod's entry, as in "The run restarts as the table changes", its goose-http package at
`1094bf6b` (base) or the change, built with `-O3 -march=native`; 5 rounds alternated,
base first in odd rounds; 4,096 connections for baseline-h2c and json-h2c, and 256
for static-h2 (`-i static-h2-uris.txt`, its `Accept-Encoding`, `-m 32`). Every
request answered 2xx. Requests a second in K:

| Round | baseline-h2c base | change | json-h2c base | change | static-h2 base | change |
|---|---|---|---|---|---|---|
| 1 | 5,497.7 | 5,292.2 | 926.0 | 956.1 | 385.7 | 388.7 |
| 2 | 5,379.4 | 5,512.8 | 1,061.0 | 996.9 | 395.7 | 387.6 |
| 3 | 5,487.3 | 5,439.4 | 1,058.0 | 954.4 | 388.6 | 387.6 |
| 4 | 5,440.3 | 5,461.0 | 1,048.1 | 994.2 | 390.2 | 381.9 |
| 5 | 5,453.9 | 5,461.2 | 1,039.8 | 1,007.3 | 386.0 | 387.5 |
| Memory, MB | 98.7-99.9 | 31.6-31.8 | 119.3-121.1 | 52.7-54.0 | 29.7-30.5 | 25.9-26.3 |

baseline-h2c's paired mean is -18 K (-0.3%; pairs -206, +133, -48, +21, +7 K) and
static-h2's -2.6 K (-0.7%; +3.0, -8.1, -1.0, -8.3, +1.5 K), within the runs' spread.
For the HPACK step alone, against `1094bf6b` with 4 workers, memory falls 68% on
baseline-h2c and 56% on json-h2c at 4,096 connections, and 13% on static-h2 at 256.
Against `a921f2fc`, before both runs, the midpoints of separate experiments ("The run
restarts as the table changes") give about 78% and 63%, an unpaired estimate.

json-h2c's rate fell. 6 more rounds, the change first in odd rounds, gave base 1,069.0,
1,058.3, 1,064.4, 1,055.7, 1,047.1, 1,066.9 K against 1,005.5, 999.3, 991.3, 995.8,
1,017.6, 1,014.7 K. Over all 11 rounds the paired mean is -51 K (-4.9%), with the
change lower in 10. HPACK's work isn't the cost. `perf record` (cycles, 5 s at 4,096
connections) shows no HPACK function above 0.7%; the time grows in the handler's own
`gs_fmt_u64` and `plod_field_json`. `perf stat` over 3 s, two runs a side, gives the
same user instructions a request on both sides (29.7 K) and fewer L1 and dTLB misses on
the change, but 60% more iTLB misses and 7% more cycles a request (13.0 K against
12.1 K). An empty `hpack_runs` pool added to base alone cost nothing (4 rounds: base
1,043.8, 1,023.5, 1,059.9, 1,068.5 K; with the pool 1,069.2, 1,069.4, 1,042.4,
1,061.1 K). Both sides built with `-falign-functions=64` as well left no gap (4
rounds: base 1,077.0, 1,051.8, 1,087.2, 1,027.8 K; the change 1,029.5, 1,077.3,
1,057.2, 1,063.8 K; paired mean -4.0 K, -0.4%). The change went to `main` with this
loss on record (2026-12-13), put down then to where the compiler placed the handler's
code. A balanced 2×2 later the same day found no loss with or without the flag, from
builds that place code as these did, so placement doesn't explain it ("Function
alignment in Plod's build", below).

Logs: WSL `~/work/hpack-mem/logs`.

### Left, from the 2026-12-13 review

- Runs keep their capacity after their contents go, until close: a replay run up to
  11,072 bytes once its heads and requests are dropped, and the two HPACK tables' runs
  up to 17,920 bytes once evicted or emptied. Before deciding whether to shrink them,
  measure a diverse phase and then a quiet one on the same connections; don't shrink
  on every `Date` change, which would allocate once a second.
- A gathered h2 request (`rq`, `h2.goose:283-296`) and its trailers live until the
  stream ends, though a stream that waits for an async answer or flow credit has
  read them for the last time. Free them after their last use, checking the stream
  ID first, since the call that uses them can close the stream.
- `H2Conn`'s largest fixed fields left are its 256-index stream list (1,024 bytes,
  whatever the configured limit) and the older replay's metadata (352 bytes).
- The loop slots (`RingConn`, `EpollConn`) embed an HTTP/1 exchange beside the h2
  index. Measure them with the real handler state type before splitting them.
- Memory figures so far are one `Private_Dirty` sample 8 s in. Trace it each second
  through warm-up and close instead, which catches the opening peak and later growth.

### Function alignment in Plod's build (2026-12-13)

Plod's entry as its Dockerfile builds it (Plod `v0.5.20`, `server_tls.goose`, gcc
through a wrapper adding `-O3 -march=native`), its goose-http package at `08fd186d`,
built as is or with `-falign-functions=64` added. The flag aligns 909 of the
binary's 919 functions to 64 bytes, against 399 without it, and adds 12 KB. Tiamat
(Ryzen 7 5800X3D, WSL2 kernel 6.18.58.1); 4 workers on CPUs 0-3, load on CPUs 8-15
with 8 threads, 3 s warm-up then 10 s, alternated, base first in odd rounds.
HttpArena's load shapes: baseline (h1, `get.raw`, `post_cl.raw`, `post_chunked.raw`)
and json (h1, its 4,096-request corpus, seed 2026, `-r 25`) with gcannon 0.16.1 at
4,096 connections; json-tls (`json-tls-rotate.lua` on 8081) with wrk at 4,096;
baseline-h2c and json-h2c with h2load 1.68 at 4,096, as above; static-h2 at 256.
json-h2c had 5 rounds and the rest 3. Every response was 2xx. h3 wasn't measured:
no h3 client reaches the server in this WSL distribution, as in "Where the memory
goes". Requests a second in K:

| Profile | Base | `-falign-functions=64` | Paired mean | 95% | Pairs |
|---|---|---|---|---|---|
| baseline | 433.4 | 437.6 | +4.2 (+1.0%) | -17.9 to +26.3 | +10.2, -6.0, +8.4 |
| json | 45.7 | 47.9 | +2.2 (+4.9%) | -2.3 to +6.8 | +4.3, +1.5, +0.9 |
| json-tls | 227.3 | 228.4 | +1.1 (+0.5%) | -8.1 to +10.3 | +5.0, +0.5, -2.3 |
| baseline-h2c | 5,416 | 5,281 | -135 (-2.5%) | -769 to +499 | -427, +45, -23 |
| json-h2c | 1,017.7 | 1,030.1 | +12.4 (+1.2%) | -46.6 to +71.5 | +65.4, -61.7, +20.9, +36.1, +1.4 |
| static-h2 | 351.6 | 382.4 | +30.8 (+8.8%) | -61.1 to +122.7 | +73.2, +14.3, +5.0 |

All are within the runs' spread. baseline-h2c's mean comes from a single flagged run
(4,964 K), and static-h2's from a single base run (297 K). Their median pairs are
-0.4% and +3.8%. `perf stat` of the server over 5 s from 3 s into each json-h2c run
(requests in the window taken at the run's rate) gives 0.32 iTLB misses a request
for the base and 0.27 for the flagged build, 29.7 K and 30.0 K user instructions,
and 12.6 K and 12.3 K cycles.

The HPACK change's own effect, json-h2c as above, as a 2×2: goose-http `1094bf6b`
(before) and `08fd186d` (after), each built with and without the flag; 5 blocks of
the 4 builds, the order rotated a step each block; `perf stat` as above:

| Build | Requests a second, K | Mean | Instructions a request | Cycles | iTLB misses |
|---|---|---|---|---|---|
| Before | 1,041.4, 1,033.3, 1,036.7, 1,027.0, 1,042.2 | 1,036.1 | 29.70 K | 12.40 K | 0.289 |
| After | 998.7, 1,050.7, 1,039.8, 1,033.9, 1,034.8 | 1,031.6 | 29.75 K | 12.38 K | 0.345 |
| Before, aligned | 1,068.8, 1,059.0, 1,022.1, 1,047.6, 1,054.1 | 1,050.3 | 29.52 K | 12.13 K | 0.292 |
| After, aligned | 1,059.5, 1,044.7, 1,055.8, 1,066.3, 1,051.0 | 1,055.4 | 29.71 K | 12.04 K | 0.273 |

The change's effect is -4.6 K (-0.4%, 95% -33.3 to +24.1; pairs -42.8, +17.4, +3.1,
+6.9, -7.4) without the flag and +5.1 K (+0.5%, 95% -20.2 to +30.3) with it. The
difference between the two is -9.7 K (95% -42.2 to +22.9). The flag adds +14.2 K
before the change (95% -7.1 to +35.5) and +23.9 K after it (95% -6.9 to +54.6).

The 4.9% loss didn't recur, and these builds place code as the earlier ones did.
Each has the same function addresses as its counterpart in `~/work/hpack-mem`, and
their disassemblies differ in one line once constants are stripped: only the
package's path differs. `plod_field_json` moves 3.3 KB with the change (`0x361e0` to
`0x36ee0`, 624 bytes, across a 4 KB page boundary after the change), and
`gs_fmt_u64` stays at `0x8850`. Aligned, they sit at `0x371c0` and `0x37f80`, and at
`0x8880`. The `http_hpack_*` functions move by up to 66 KB, as the change rewrote
them. So the earlier loss came from that session's runs of those binaries, not from
where the compiler placed the code, which corrects "HPACK tables in runs that grow".
Running the earlier session's binary files again would tell whether something tied
to the files, such as their physical pages, carried it.

Plod's build keeps its flags. The flag cost nothing on any profile, but gained
nothing beyond the runs' spread either, and the loss it was to guard against isn't
there without it. `-falign-functions=32` wasn't tried, since 64 didn't mix.
Logs: WSL `~/work/align/logs`.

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
  in RSS at 1,024 and 4,096 connections and in requests a second: the HPACK tables
  done ("HPACK tables in runs that grow", 2026-12-13); `H3Conn`'s three 512-entry
  stream lists (about 6.1 KB) and OpenSSL's 3.1 KB a TLS connection (goose-tls) left
- [x] json-h2c's 4.9% after the HPACK change explained or recovered: Plod's entry
  built with a function-alignment flag, measured across its h1, h2, and h3 profiles
  against the build without it: the loss didn't recur with the same code placement
  (the change -0.4%, 95% -3.2% to +2.3%, over 5 blocks), and `-falign-functions=64`
  stayed within the spread on six h1 and h2 profiles, so Plod keeps its flags; h3
  had no client ("Function alignment in Plod's build", 2026-12-13)
- [ ] Each item "Left, from the 2026-12-13 review" measured, with a per-second memory
  trace through close, and then done or recorded as not worth its cost
