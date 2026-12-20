# 093: Armed sockets found by their key's slot

Status: done (2026-12-20, in v0.8.12, with `http::hangup` stopping a wait on io_uring).

`wait_socket` on `serve`'s ring keeps a record per armed socket. Finding a key's records
scanned every record ever made: `ur_disarm` on io_uring, after every `WAKE` or `TIMEOUT`,
and on the emulated ring `rp_arm`, its disarm, and each readiness event too. The table
only grew, so after a spike of waits every later wait paid for it. A proxy with SSE,
long polls, or slow upstreams reaches thousands of waits a worker.

The records now sit on chains by their key's slot (`later_slot`), in a table of chain
heads that doubles with the records, and the emulation finds the record polling for an
fd by the fd. A program that never arms runs none of it: the disarms still return at
once while nothing is armed. HTTP/3's keys sit in the top slot and hash like any other.
`serve_epoll` and kqueue keep no records: the key is the event's tag.

## Acceptance criteria

- [x] `test/outbound/ring_arms` on io_uring and its emulation: the table grown while
  records are reported, unread, and stale; 300 at once; a wait after the spike; two
  sockets for one key; a disarm by slot beside other slots on the same chain and an h3
  key; an fd armed again under another slot; a socket readable after its disarm; a
  reused fd; completions read after a disarm and after a re-arm; a ring destroyed with
  records outstanding.
- [x] `test/outbound/waits_closed`: clients that close or shut their side while their
  exchanges wait get no wake once the upstreams turn readable, and the next exchanges
  in their slots time out.
- [x] `scripts/test.sh` (PORT=47380) on Tiamat, WSL2 kernel 6.18.58.1, at `33011461`:
  every step passed but `test-examples.sh`, whose h3 example wasn't listening after
  10 s while other agents' builds ran; it passed alone, on the same build.
- [x] Many waits, below.
- [x] Instructions per request, below.
- [x] HttpArena, below.

## Many waits

Tiamat (Ryzen 7 5800X3D, WSL2 kernel 6.18.58.1), 2026-12-20. A server with one worker on
CPU 0: `/park` waits 10 minutes on an upstream socket that stays quiet, `/fast` on one
that's writable at once, each slot with its own socket to a backend thread. A client on
CPUs 2-3 parks N exchanges, then wrk 4.1.0 with `wrk-monotonic.so` (CPUs 4-15, 4
threads, 64 connections) asks `/fast` for 10 s after 3 s of warm-up; N goes 64, 1,000,
10,000, then 64 again. v0.8.11 (`7276e207`) against this change (`33011461`), two rounds,
requests per second:

| Ring | Parked | v0.8.11 | This change |
|---|---:|---:|---:|
| io_uring | 64 | 144,480 / 143,219 | 145,115 / 146,898 |
| io_uring | 1,000 | 130,234 / 132,104 | 144,969 / 146,197 |
| io_uring | 10,000 | 71,173 / 71,227 | 145,191 / 146,481 |
| io_uring | 64 after | 71,865 / 71,196 | 145,654 / 147,269 |
| emulated | 64 | 104,462 / 110,748 | 114,458 / 114,300 |
| emulated | 1,000 | 93,713 / 95,485 | 113,496 / 113,755 |
| emulated | 10,000 | 42,014 / 42,283 | 111,669 / 113,915 |
| emulated | 64 after | 55,468 / 55,998 | 113,172 / 113,728 |

The server's RSS at 10,000 parked: 6,444 KB before and 6,476 KB after on io_uring,
7,092 KB and 7,240 KB on the emulation, whose fd index takes 4 bytes per fd up to the
highest armed.

## Instructions per request

`bench/count.sh` (perf stat, one worker on CPU 0, h2load 256 connections with 16 in
flight, N 5,000,000, 3 runs), the benchmark server built by `scripts/build.sh` at v0.8.11
and at `33011461`, on Tiamat, 2026-12-20. User instructions per request, the same in
each run:

| Loop | Box | v0.8.11 | This change |
|---|---|---:|---:|
| epoll | none | 837.9 | 837.9 |
| io_uring | none | 881.3 | 881.4 |
| epoll | `MAIL_SLOTS=256 MAX_WAITING=16384`, as the HttpArena entry | 837.9 | 837.9 |
| io_uring | the same | 881.3 | 881.4 |

## HttpArena

`bench/httparena.sh run`, `FRAMEWORKS=goose`, `PROFILES="baseline pipelined
limited-conn async"`, `SKIP_TUNE=1`, the script's defaults otherwise (server on CPUs 0-3,
best of 3 runs of 5 s), v0.8.11 and this change in turn, twice. Best requests per second,
and memory:

| Profile | v0.8.11 | This change |
|---|---:|---:|
| baseline | 596,373 / 590,015 (39 MiB) | 589,068 / 583,916 (39 MiB) |
| pipelined | 6,948,896 / 6,988,672 (39-40 MiB) | 6,901,984 / 7,082,828 (39 MiB) |
| limited-conn | 310,105 / 314,327 (44-45 MiB) | 319,180 / 313,752 (43-45 MiB) |
| async | 348,523 / 318,183 (150-156 MiB) | 343,956 / 353,738 (151-164 MiB) |

The entry arms nothing, so none of the changed code runs; the differences are the runs'
spread.
