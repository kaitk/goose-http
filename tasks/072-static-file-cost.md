# 072: Static files' cost on TLS, h2, and HTTP/3

Status: in-progress

HttpArena's static-tls, static-h2, and static-h3 serve its 20 static files through
`http::serve_cached` (Plod's entry). Plod answers about 920 K requests a second on each,
against 1.2 M to 1.6 M at the top, and static-h2 is its lowest h2 score.

## Profile

Tiamat (Ryzen 7 5800X3D, WSL2 kernel 6.18.58.1, Ubuntu 26.04), 2026-12-11: a server
built from `examples/h3` with `/static/` through `serve_cached` and a 1 MiB budget, 4
workers on io_uring on CPUs 0-3, and h2load on CPUs 4-15 with HttpArena's
`static-h2-uris.txt`, `Accept-Encoding: br;q=1, gzip;q=0.8`, `-c 256 -m 32 -t 8`;
`perf record -g` of the server for 8 s. By shared object: the kernel 45.7%, libcrypto
24.3%, the server 20.7%, libc 9.2%. Inclusive:

| Where | Share of the server's cycles |
|---|---|
| `newfstatat` (`serve_cached`'s stats), of which the path walk 11.2% | 20.7% |
| `sendto` (`tcp_sendmsg`) | 18.0% |
| `h2_head_block` | 5.4% |
| `serve_cached` itself | 2.5% |
| `pread`, `openat`, `close` (`vendor.js.br`, past the cache's 64 KB) | 2.7% |

### HTTP/1.1 over TLS, and sealing from the response's parts (2026-12-12)

Plod's HttpArena entry at Plod `v0.5.19` (this package at `v0.6.4`) on static-tls: wrk
`-t4 -c1024` with HttpArena's `static-rotate.lua` on CPUs 4-15, the server on CPUs 0-3 as
in task 067's round 6, with the same symbol build and `perf record -a -C 0-3 -g`. About
155 K requests a second: per request 36-37 K user cycles and 50-51 K kernel cycles, so the
kernel is 57% of the server's cycles. Of the user cycles: AES-GCM 47.7%, memmove 12.9%
(the file into the reply in `serve_cached`, 2.85 K instructions; the sealed records
drained back into the write buffer, `tls.goose:230`, 1.66 K; the plaintext into
goose-tls's queue, 1.6 K; the queue's growth), EVP's per-call glue 4.8%, memset 4.4%
(`http_pump`'s and `ring_loop`'s buffer growth), allocation 0.7%.

Sealing records from the response's parts into a buffer the loop keeps, rather than
into goose-tls's queue and back, would remove the drain, the queue's growth and its
allocation per response: about a third of the copies and fills, some 5% of user cycles,
about 2% of the server's, less one more EVP update per part. It needs a second public
sealing call in goose-tls. Not proposed (2026-12-12): 2% doesn't justify the API, and on
Tiamat this server already serves static-tls at less CPU a request than the fastest one
measured beside it. Revisit if a profile on a machine where static-tls is the limit shows
the copies far above this.

On static-h3, building each datagram in the send queue removes one of the body's four
copies, but saves 1.4% of user instructions, with no change in cycles or rate. It's not
kept (2026-12-12, [task 067's round 8](067-http3.md#round-8-datagrams-built-in-the-send-queue-2026-12-12)).
Sealing a flush's packets in one call, with goose-tls `v0.0.9`, cuts static-h3's user
cycles a request by 8.2% and adds 6.2% requests a second; sealing the body from where
it lies, rather than copying it into the datagram, cost more instructions than the copy
(2026-12-12, [task 067's round 11](067-http3.md#round-11-one-sealing-call-a-flush-kept-2026-12-12)).

### h2's heads and its scaling, 2026-12-13

Plod's entry at `v0.5.20` on Tiamat: the TLS server on CPUs 0-3, then 0-7, and h2load
1.69 on CPUs 8-15 with 8 threads, 256 connections of 32 streams, HttpArena's encodings
and URI list, two 10 s runs each. All responses were 2xx:

| Server CPUs | Requests a second |
|---|---|
| 0-3 | 347 K, 347 K |
| 0-7 | 481 K, 479 K |

Twice the CPUs gave 38% more, but h2load's eight threads may have been the limit.
After warm-up the server read no files: `rchar` in `/proc/<pid>/io` stayed the same
across 4 s windows. The 20 representations total 325,405 bytes, the largest 67,294
(`vendor.js.br`), so the cache's capacity isn't the limit either.

By share of user samples, 4 and 8 workers: `h2_head_block` 7.05% and 7.19%,
`each_field` 3.08% and 3.03%, `hpack_decode` 2.25% and 2.96%, `field_block` 1.54% and
1.60%, `file_head` 1.50% and 1.52%. `h2_head` reaches `h2_head_block` only when no
kept head matches, so many of static-h2's heads miss; how many isn't measured.

## Acceptance criteria

- [x] Cache files of up to 128 KB where the loop copies a response's bytes, so
  `vendor.js.br` (67 KB) comes from memory: h2 answers 15% more requests a second, and
  HTTP/1.1 over TLS 6% more
  ([decision](../docs/decisions.md#a-program-can-keep-small-files-in-a-workers-cache-that-follows-the-disk)).
- [x] Don't look again for a copy found missing until its original changes: 2.25 stats
  a request become 2, and h2 answers 2% more requests a second, HTTP/1.1 over TLS 1.6%
  more (the decision has the runs).
- [ ] HttpArena's static-tls, static-h2, and static-h3 with Plod's entry on a
  goose-http release that has both, against its runs on v0.5.23.
- [ ] How often static-h2's responses take a kept head's block on the current release,
  with the board's 20 files and encodings (see "h2's heads and its scaling,
  2026-12-13"). `h2_head` keeps eight heads a connection, each only if its text fits
  in 256 bytes, its block in 64, and its encoding left the dynamic table as it was; a
  change to the table ends every kept block. Find which of these file heads miss on. If
  they mostly miss, make them hit, for instance by keeping their fields out of the
  dynamic table so a kept block survives, and measure the change.
- [ ] The server's CPU per request on static-h2 at 4 and 8 workers, with a load
  generator that isn't the limit. If it stays flat, the server scales; if it rises,
  find the cost per worker with `perf c2c`.
- [x] The stats: 23% of the server's cycles on static-h2 after the 128 KB limit.
  Freshness rules out stating less often than once per request (per-pass or
  per-millisecond memos), so what stayed open was how to make each stat cheaper.
  A worker's inotify watch stands in for the stats on Linux (2026-12-11), with one
  `read` a request that finds nothing: static-h2 answers
  15% more requests a second on Enkidu (196.3 K to 202.9 K against 167.6 K to 178.1 K,
  58.1 K cycles a request against 69.7 K), and static-h3 5% more (88.2 K to 91.8 K
  against 83.5 K to 88.7 K). With the review's fixes, static-h2 209.3 K to 213.4 K against
  `v0.6.2`'s 175.4 K to 182.1 K, 3 rounds
  ([decision](../docs/decisions.md#a-program-can-keep-small-files-in-a-workers-cache-that-follows-the-disk)).
  `test/http/file_watch` checks an edit in place, a replacement by rename, a delete, a
  copy's edit and delete, and a directory renamed away, and on Linux that the watch
  stayed on.
- [x] The watch read once a loop pass, not each request (2026-12-12). Plod's
  HttpArena entry at Plod `main` of 2026-12-12 (on goose-http `v0.6.3`) against the
  same entry with goose-http at this change, through Plod's `bench/httparena.sh` on
  HttpArena `98399a03`. Tiamat (Ryzen 7 5800X3D, WSL2 kernel 6.18.58.1): server on CPUs
  0-3 (4 workers, io_uring; two physical cores), load on 4-15 with 4 threads; one 5 s
  harness run a measurement, cooldowns 3 s, 5 rounds alternated, no other load. On
  static-h3, `perf stat -a -C 0-3` for 2 s from 2 s into the load, divided by twice the
  run's rate. Requests a second, `v0.6.3` against the change, by round:

  | Profile | `v0.6.3` | Change | Paired difference, mean (95%) |
  |---|---|---|---|
  | static-h3, 64 | 137.9, 139.9, 131.2, 141.7, 139.0 K | 146.2, 145.7, 135.1, 144.7, 144.0 K | +5.2 K (+2.7 to +7.7 K), +3.8% |
  | static-h2, 256 | 317.0, 323.6, 279.0, 319.4, 323.1 K | 340.0, 343.6, 271.5, 321.1, 333.5 K | +9.5 K (−6.2 to +25.3 K) |
  | static-h2, 1,024 | 303.1, 301.7, 273.4, 296.7, 296.9 K | 313.2, 313.0, 296.6, 297.4, 318.0 K | +13.3 K (+2.0 to +24.6 K), +4.5% |
  | static-tls, 1,024 | 153.4, 144.3, 141.2, 122.2, 156.1 K | 154.9, 159.1, 156.4, 151.2, 156.1 K | +12.1 K (−2.6 to +26.8 K) |
  | baseline, 4,096 | 560.2, 539.9, 560.0, 544.6, 571.2 K | 561.8, 543.2, 553.0, 529.2, 569.2 K | −3.9 K (−13.3 to +5.5 K); none expected |

  static-h3's syscalls fell from 1.07 a request to 0.07, and its kernel cycles from
  27.3-28.6 K a request to 22.9-24.5 K (kernel instructions 9.8 K to 8.2-8.5 K); user
  cycles and instructions didn't move. The change wins every round on static-h3,
  static-h2 at 1,024, and static-tls (one tie), and loses one of five on static-h2 at
  256. Logs: WSL `~/work/inotify-per-pass/c3/`.
