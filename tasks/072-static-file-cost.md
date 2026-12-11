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
- [x] The stats: 23% of the server's cycles on static-h2 after the 128 KB limit.
  Freshness rules out stating less often than once per request (per-pass or
  per-millisecond memos), so what stayed open was how to make each stat cheaper.
  A worker's inotify watch stands in for the stats on Linux (2026-12-11), with one
  `read` a request that finds nothing: static-h2 answers
  15% more requests a second on Enkidu (196.3 K to 202.9 K against 167.6 K to 178.1 K,
  58.1 K cycles a request against 69.7 K), ahead of valk's 176.2 K to 191.9 K, and
  static-h3 5% more (88.2 K to 91.8 K against 83.5 K to 88.7 K), where valk answers
  104.4 K to 108.6 K. With the review's fixes, static-h2 209.3 K to 213.4 K against
  `v0.6.2`'s 175.4 K to 182.1 K, 3 rounds
  ([decision](../docs/decisions.md#a-program-can-keep-small-files-in-a-workers-cache-that-follows-the-disk)).
  `test/http/file_watch` checks an edit in place, a replacement by rename, a delete, a
  copy's edit and delete, and a directory renamed away, and on Linux that the watch
  stayed on.
