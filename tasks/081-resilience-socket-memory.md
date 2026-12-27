# 081: Socket memory under HttpArena's resilience attacks

Status: in-progress (asked for 2026-12-17)

HttpArena's resilience suite scored Plod's entry 29 of 43 on its bench host
([#2044](https://github.com/http-arena/HttpArena/pull/2044); Threadripper PRO 3995WX,
251 GiB, Ubuntu 24.04, kernel 6.17; Plod `v0.5.25`, goose-http `v0.8.1`). All 14
failures were OOM kills of the 4 GiB box within seconds, at 32,768 connections:
slow-read, large-upload, header-bomb, header-count-flood, duplicate-header-merge,
pipelining-flood, decompression-bomb, decomp-codec-bypass, hashdos, json-nesting-bomb,
multipart-flood, ws-fragment-bomb, ws-deflate-bomb, and ws-pong-flood. The same attacks
passed 43 of 43 in WSL2 at 16,000 connections (Plod task 047). Find where the memory
goes and bound it in goose-http, on both loops.

## Acceptance criteria

- [x] Reproduce the kills on a local machine, and settle what the memory is.
- [x] Bound the memory of refused connections that keep sending, with a decision.
- [x] All 43 attacks at 32,768 connections in a 4 GiB box with `tcp_mem` raised, and
  the control at the VM's default `tcp_mem`: 42 of 43 and 43 of 43.
- [x] `scripts/test.sh` on Linux (WSL2, 2026-12-17).
- [ ] Windows: `scripts/test-http.sh` passed every step through `hostile`, on
  Tiamat on 2026-12-17. `many` then failed with `WinError 121`, as unchanged `main` did
  in the same replay with 129 connections in `TIME_WAIT` (known issues, "Git Bash"),
  and passed alone after `hostile`, 2 of 2. `test/run_tests.py`: 73 of 93 passed, and
  the 20 that build goose-tls found no OpenSSL there. A clean run remains.
- [ ] macOS: `scripts/test.sh`.
- [x] No loss of rate on the REST tiers and Plod's entry: the change adds a compare per
  receive. In WSL2 on Tiamat, Plod `v0.5.27`'s entry on CPUs 0-1, wrk on CPUs 2-15 with
  512 connections, 8 alternating rounds of 10 s, medians: `/baseline11` 91,500 req/s
  on `v0.8.3`, 89,700 with the change; `/echo` with 20 KB bodies 46,600 and 46,000.
  Rounds spread ±10% (one at 50,400), so this shows no loss larger than the noise.
  On a quiet machine, `v0.8.6` against `v0.8.5`, within the spread (2026-12-18, below).
- [x] slow-read and pipelining-flood: bound what a client that doesn't read holds,
  without capping send buffers (below), with decisions. The receive buffer is capped
  under a budget since 2026-12-18.
- [x] All 43 attacks at 32,768 connections in a 4 GiB box with `tcp_mem` raised, no
  attack above about 3 GiB. At the harness's defaults on goose-http `12782241`: 43 of
  43, the highest rapid-reset at 2,181 MiB, and 43 of 43 at the VM's default `tcp_mem`
  ([below](#the-whole-suite-at-the-harnesss-defaults-2026-12-19)). With the budget, all 43 survive, and six peak at 3.0 to
  3.9 GiB (2026-12-18, below). With the WebSocket low-water mark and a 32 KiB listener
  `SO_RCVBUF` under the budget, one run on Enkidu (Ryzen 7 PRO 6850U, WSL2) with
  `RES_DURATION=20`: 43 of 43, the highest slow-read at 2,005 MiB and pipelining-flood
  at 1,988 (2026-12-18). A run at the harness's default 45 s remains.
- [x] No OOM kill in the whole suite at 32,768 connections in a 4 GiB box (2026-12-18,
  below).
- [x] `scripts/test.sh` on Linux (an arm64 container on macOS, io_uring) and macOS
  with the second change (2026-12-17).
- [ ] Windows: `scripts/test-http.sh` and `test/run_tests.py` with the second change,
  which brings the reset rule to IOCP's loop and `net_file_lowat`'s no-op to its shim.
- [x] No loss of rate from the second change on `/baseline11`, `/echo`, and a 300 KiB
  static file (below).

## What the memory is (2026-12-17)

Kernel socket buffers, charged to the box's memory cgroup. 4 GiB over 32,768
connections is 128 KiB each, the default `tcp_rmem[1]`, so a box where every socket
holds its default receive buffer is full. `net.ipv4.tcp_mem` caps all TCP memory of
the machine, and the kernel sizes it from RAM: 1.4 GiB in a 15 GiB WSL2 VM, about
23 GiB on the bench host. In the VM the kernel throttles the sockets first; on the
host only the cgroup's limit stops them, by killing the box. Plod's
`docs/known-issues.md` has the setup that reproduces the host.

Measured on Tiamat (Ryzen 7 5800X3D) in WSL2 Ubuntu 26.04 (kernel 6.18.58.1), with
`tcp_mem` at 2.5 M pages and `tcp_rmem` at Ubuntu's `4096 131072 6291456`, HttpArena at
`aa20525` with its Go attack client built from the whole package. The server was Plod's
entry, on CPUs 0-1 in the box, the client on CPUs 2-15. Every half second a sampler
read the box's `memory.stat`, and `ss -tmna` summed each TCP state's `skmem`.

- `sock` was the peak in every attack, `anon` 0 to 190 MiB, except pipelining-flood's
  1.1 GiB of queued responses.
- Refused connections were the largest share. After a 431, 413, or 503, goose-http
  shut down its side and dropped what arrived for up to `linger_ms`. The attack client
  writes its request, reads the refusal, writes again, and closes only when a read sees
  the end, so it sent about 2 MiB a connection into lingering sockets. At the peak, up
  to 16,185 sockets sat in FIN-WAIT-2 with 1.4 to 1.5 GiB queued, their buffers grown
  past 128 KiB by receive autotuning while the server read.
- The rest was connections the two workers hadn't read yet, in ESTABLISHED, about
  64 KiB each: 0.9 to 1.5 GiB.
- decompression-bomb takes the linger path too: Plod's 415 closes the connection.
- slow-read is the send side. Loopback's 64 KiB MTU sizes each socket's send buffer at
  2.5 MiB at the handshake, so all of a 300 KiB file goes to the kernel: 2.1 GiB queued
  while open, 3.9 GiB in FIN-WAIT-1 after `write_ms` closed the sockets.

Plod `v0.5.25` (goose-http `v0.8.1`) at 16,384 connections in a 2 GiB box was killed on
the first run of header-bomb and decompression-bomb (`sock` 1,821 of 2,059 MiB) and
survived the second at 632 and 702 MiB. With a 14-CPU client, the kills there depend on
timing; the bench host's 126-CPU client tips them.

## The change

A refused connection drops at most 64 KiB while it lingers, then is closed, which
resets it and frees its queue
([decision](../docs/decision-history.md#a-refused-connection-drops-at-most-64-kib-before-its-reset)).
`received` in `uring.goose` serves io_uring, the completion port, and the emulated
rings, and `epoll.goose` serves epoll and kqueue, so every platform takes the same
rule.

The 14 attacks, Plod `v0.5.27`'s entry, 32,768 connections, 4 GiB box, one run each,
peak MiB; "reset at once" is the first version, which closed at the first byte:

| Attack | v0.8.3 | Reset at once | 64 KiB, then reset |
|---|---:|---:|---:|
| slow-read | killed | killed | killed |
| large-upload | killed | 2,048 | 2,116 |
| header-bomb | 3,317 | 1,766 | 1,729 |
| header-count-flood | 3,477 | 1,899 | 1,985 |
| duplicate-header-merge | 3,205 | 1,628 | 2,025 |
| pipelining-flood | 3,885 | 4,071 | 4,041 |
| decompression-bomb | 3,383 | 2,048 | 2,092 |
| decomp-codec-bypass | 3,245 | 2,129 | 1,980 |
| hashdos | 3,353 | 2,055 | 2,050 |
| json-nesting-bomb | 3,163 | 2,833 | 2,994 |
| multipart-flood | 2,963 | 1,592 | 1,717 |
| ws-fragment-bomb | killed | 1,059 | 908 |
| ws-deflate-bomb | killed | 1,374 | 1,290 |
| ws-pong-flood | 90 | 93 | 55 |

ws-pong-flood established only 5,000 to 14,000 connections in these runs.

All 43 with the change, the same setup: 42 of 43, slow-read OOM-killed; the next
highest peaks were pipelining-flood 4,041 MiB, rapid-reset 3,160, json-nesting-bomb
2,994, and json-bignum 2,735. With the VM's default `tcp_mem`, 43 of 43, pipelining-flood
the highest at 2,645 MiB.

## Socket buffer caps, not taken (2026-12-17)

A prototype set the options on the listener, from which accepted sockets inherit
them. On top of the change, peak MiB:

| Listener option | slow-read | pipelining-flood | header-bomb | json-nesting-bomb | large-upload |
|---|---|---:|---:|---:|---:|
| none | killed | 4,071 | 1,766 | 2,833 | 2,048 |
| `TCP_NOTSENT_LOWAT` 16 KiB | 2,124, liveness 63% | 3,813 | 1,821 | 2,173 | 2,068 |
| `SO_SNDBUF` 64 KiB | killed | 3,823 | 1,733 | 2,023 | 1,893 |
| `SO_RCVBUF` and `SO_SNDBUF` 32 KiB | 2,701, liveness 11%, degraded | 2,343 | 991 | 1,085 | 986 |

Halving the buffers halves the peaks, but slow-read still fails its liveness, and the
caps fix every connection's buffers and lock out autotuning. Their cost to throughput
isn't measured, nor whether HttpArena would count them as tuning. slow-read OOM-kills 9
of 21 other entries on the bench host.

Released in `v0.8.4` (2026-12-17).

## The second change (2026-12-17)

Measured in Docker Desktop 29.10.2's VM on an M1 Pro (kernel 7.0.14-linuxkit, 10 CPUs,
12.6 GiB), `tcp_mem` raised as above: HttpArena `f0225aa`, Plod `v0.5.28`'s entry,
server on CPUs 0-1 in a 4 GiB box, 32,768 connections, attack client on CPUs 2-8.
`v0.8.4` reproduced both failures there, and pipelining-flood worse than WSL2: slow-read
OOM-killed with 3,837 MiB `sock`, and pipelining-flood OOM-killed with 883 MiB `anon`
and 2,978 MiB `sock`.

- slow-read: the kernel took each 300 KiB file whole, as loopback grows the send buffer
  to about 2.5 MiB. `send_file` now sets `TCP_NOTSENT_LOWAT` to 16 KiB before the loop
  sends a file, so the rest waits in the file and `write_ms` applies. On io_uring,
  accepted sockets don't block and a splice into a full socket waits on a poll, or each
  slow reader holds an io-wq thread (32,771 of them, 640 MiB of kernel memory).
- pipelining-flood: a stalled connection's multishot receive went on filling buffers
  until its cancel landed. An HTTP/1.1 connection that stalled between request bodies
  and holds more than 64 KiB of requests is reset. `serve_epoll` needs no such rule: it
  survived at 1,123 MiB (a result whose loop is unverified: see "The close goes"). A
  first version applied it to bodies too, and reset the test suite's `/echo` client,
  which streams 10 MB while it reads more slowly.
- The mark on the listener, for every connection, moved queued h2 frames from the
  kernel into the loop: rapid-reset was OOM-killed with 1.2 GiB `anon`, as h2 connections
  held 64 KiB queued and up to 256 KiB of input each. With the mark on files only it
  survived at 2,711 MiB.

The decisions have the tables. With the mark on files only and the reset on bodies
too, 16 attacks each alone survived, rapid-reset degraded; peak MiB:

| Attack | `v0.8.4` | Second change |
|---|---:|---:|
| slow-read | killed | 1,988 |
| large-upload | 2,265 | 269 |
| header-bomb | 2,021 | 846 |
| header-count-flood | 2,316 | 1,901 |
| duplicate-header-merge | 2,467 | 2,538 |
| pipelining-flood | killed | 2,712 |
| decompression-bomb | 1,467 | 1,646 |
| decomp-codec-bypass | 2,432 | 2,478 |
| hashdos | 2,626 | 2,567 |
| json-nesting-bomb | 3,584 | 3,313 |
| multipart-flood | 2,151 | 790 |
| ws-fragment-bomb | 2,093 | 2,839 |
| ws-deflate-bomb | 3,119 | 2,928 |
| ws-pong-flood | 151 | 152 |
| rapid-reset | 3,007 | 3,092, degraded |
| json-bignum | 3,466 | 3,473 |

rapid-reset's liveness failures range from 36% to 59% on both builds in alternating
runs here, about HttpArena's 50% line, against 27.6% in WSL2. json-nesting-bomb,
json-bignum, and rapid-reset stay above 3 GiB, nearly all of it receive queues the
kernel fills before the workers read them (`sock`, up to 2.9 GiB): only a cap on the
receive window would bound them, which "Socket buffer caps, not taken" above leaves
out.

Rate, wrk `-t8 -c512` for 10 s on CPUs 2-9, 6 alternating rounds, medians in req/s,
the mark on files only, against `v0.8.4`: `/baseline11` 346,850 and 346,740, `/echo` with
20 KB bodies 56,644 and 57,579 (-1.6%), and a 300 KiB static file 5,106 and 5,132
(-0.5%). `/echo`'s rounds spread from 55,200 to 60,800, and its paired rounds differ by
-0.1% on average, so this shows no loss larger than the noise.

The test suite then reset its `/echo` client, which streams 10 MB while it reads more
slowly, so the reset now spares bodies and upgraded connections. pipelining-flood sends
no bodies, and large-upload may give up some of its gain. That version's attacks, and
the whole suite once, are still to run.

## The close goes; pipelining-flood loses its headroom (2026-12-17)

The close past 64 KiB reset clients that read: `max_queued` counts a file's whole
remaining length, or a dynamic response's bytes, as soon as they're queued. A client that
reads throughout and pipelines an upload behind a 300 KB or 4 MB response
(`scripts/http_client.py`'s pipeline and files checks now), eight at once against one
worker, 48 tries each:

| Loop | With the close (`a03a7bd6`) | Without it |
|---|---:|---:|
| io_uring, Linux arm64 container | 40 failed | 0 failed |
| the emulated ring on macOS | 28 failed | 0 failed |

On Linux, a single such client failed 9 of 10 tries with the close.

The setup of "The second change", tcp_mem raised, one run each; A is `a03a7bd6`, B the same
without the close, dA and dB those with counters in the box's log. Receive queues are the
ESTAB sockets' `skmem` r, from the same sample as `sock` and `anon`, at the peak:

| Attack | Build | Verdict | Peak | `anon` | `sock` | Receive queues |
|---|---|---|---:|---:|---:|---:|
| pipelining-flood | A | survived | 1,002 | 14 | 839 | 820 |
| | dA | survived | 1,933 | 19 | 1,795 | 1,812 |
| | B | survived, liveness 11.8% | 3,804 | 822 | 3,046 | 2,366 |
| | dB | survived, liveness 6.2% | 3,216 | 727 | 2,431 | 2,251 |
| | B again (first reported as `serve_epoll`: see below) | OOM-killed, liveness 37.5% | 4,096 | 866 | 2,855 | 2,271 |
| large-upload | A | survived | 305 | 14 | 257 | |
| | dA | survived | 1,790 | 18 | 1,287 | |
| | B | survived | 250 | 15 | 207 | |
| | dB | survived | 275 | 19 | 231 | |

- dB's input after a stall, before the receive's last completion: 62 KB on average over
  32,300 stalls, 253 KB at most; 18,300 times a connection's held input passed 64 KiB.
  The receive queues, 70 to 110 KiB a connection, are three times that.
- Closes in dB: 21,000 by a failed send, 7,300 by the sweep, and 4,500 by the client's
  close or reset; in dA, all 32,768 by the close past 64 KiB.
- large-upload never reaches the file path or the close: none of its uploads completes.
  Each 2 GiB body is refused, and the connection dropped what came next and was reset:
  32,768 such resets in dA and in dB, 134 MB taken while open, and 5.7 and 6.2 GB
  dropped. Its peak moves from 250 to 1,790 MiB between runs of builds that differ in
  nothing it reaches, so the drop from v0.8.4's 2,265 MiB isn't this change's.
- The row reported as `serve_epoll` was the ring (found 2026-12-17). The entry built on
  `serve_epoll` changed only `server.goose`. HttpArena mounts certificates, so the image
  runs `/server-tls`, which calls `plod::serve`: the same binary, by hash, as B's. The
  earlier `serve_epoll` result of 1,123 MiB came from the same kind of entry, so its
  loop is unverified too. No measurement of `serve_epoll` under these attacks stands.

Changing the ring's next receive can't reach the receive queues, so nothing was built
on top. Open for the owner: whether pipelining-flood's headroom is worth a close at all,
given that no rule seen yet tells a client that doesn't read from one that reads but
pipelined a large response, or a cap on the receive window (`TCP_WINDOW_CLAMP`), which
would serve the json attacks too.

Out of scope here, recorded for later: the sweep skips an h2 connection while any of its
streams waits, and h2 keeps `idle_ms` where HTTP/1.1 moves to `write_ms`. Since
2026-12-19 a stream counts as waiting only while its window holds none of its DATA; task
085 has the rest.

## Small boxes, and the receive window (2026-12-17)

Goals: survive HttpArena's attacks at 32,768 connections in 256 and 512 MiB boxes while
healthy clients keep service, and keep headroom at 4 GiB. Nothing here changes
goose-http: B is the build above without the close (`noclose`), and the caps reach it
through Plod's entry patched for the lab only, to read `max_conns` and `backlog` from
the environment.

**Static caps don't meet the goal.** They make slow-read, json-nesting-bomb,
json-bignum, and large-upload survive both boxes, at a cost to new clients. No useful
cap survives pipelining-flood or rapid-reset. Each admitted connection of those fills
its kernel send and receive buffers, so a cap makes every slot dearer. No listener
window clamp is usable either: each size that saves memory negotiates window scale 0.

### Method

- The setup of "The second change", but with the box at 256 or 512 MiB, swap off, and
  no restart policy. The server has CPUs 0-1 (two workers, four listeners), the attack
  client 2-7, the samplers 8, and the healthy clients 9. `tcp_mem` and `tcp_rmem` were
  raised for the runs, and restored.
- HttpArena's Go attack client with `resilience.sh`'s flags, for the full 45 s, with
  healthy traffic 30 s before, throughout, and 30 s after. One healthy cohort keeps 8
  connections open, with one attempt per connection a second. The other opens 4 fresh
  connections a second. Each cohort cycles through four classes:
  - `/baseline11`;
  - a 300 KB static file;
  - the file read 3 s late;
  - the file with a 200 KB `/echo` upload pipelined behind it.

  Bodies and order are checked. Every scheduled attempt has a 10 s deadline counted
  from its schedule, connect included, and counts.
- Samplers outside the box: `memory.stat`, `memory.events`, and `memory.peak` every
  0.5 s, beside `ss`'s `skmem` for sockets accepted and sockets still in a listener's
  queue (inode 0); a second sampler reads `memory.stat` alone every 50 ms.
- The gates, agreed 2026-12-17:
  - no OOM event;
  - no healthy response interrupted once started;
  - each cohort and class completes at least 90% as often during the attack as before
    it;
  - at least 95% as often from one `write_ms` after the attack as before it.

  Without an attack the clients complete 100% in a 256 MiB box, at a 14 MiB peak.

### Results

All on the ring, one run each. The rows marked "repeat" were meant for `serve_epoll`,
but ran `/server-tls`, the ring, for the reason in "The close goes". Caps are `max_conns` per
worker. Healthy is the lowest class's completion during the attack against before it.
Peak, `anon`, and `sock` in MiB; the queues are the accepted sockets' at the
highest sample.

| Box | Cap / backlog | Attack | Verdict | Peak | `anon` | `sock` | Receive / send queues | Accepted | Attack established | Liveness fail | Healthy kept / fresh | Fresh p99 |
|---|---|---|---|---:|---:|---:|---|---:|---:|---:|---|---:|
| 256 | 65,536 / 4,096 | pipelining-flood | killed | 271 | 25 | 224 | 103 / - | 3,989 | 4,995 | 100% | 0 / 0% | |
| | | slow-read | killed | 256 | 36 | 8 | 2 / - | 32,781 | 32,768 | 93% | 0 / 0% | |
| | | json-nesting-bomb | killed | 266 | 78 | 152 | 12 / 0 | 6,555 | 8,273 | 100% | 0 / 0% | |
| | | json-bignum | killed | 235 | 40 | 79 | 101 / 0 | 28,381 | 31,712 | 50% | 33 / 0% | |
| | | large-upload | killed | 258 | 21 | 200 | 200 / 0 | 6,616 | 32,768 | 25% | 75 / 25% | |
| | | rapid-reset | killed | 200 | 40 | 141 | 90 / 48 | 3,992 | 4,364 | 50% | 20 / 0% | |
| 512 | 65,536 / 4,096 | pipelining-flood | killed | 522 | 0 | 451 | 169 / - | 6,024 | 11,847 | 100% | 0 / 0% | |
| | | slow-read | killed | 512 | 37 | 258 | 1 / - | 27,794 | 32,768 | 93% | 0 / 0% | |
| 256 | 171 / 4,096 | pipelining-flood | killed | 256 | 15 | 103 | 42 / 74 | 342 | 4,195 | 100% | 0 / 0% | |
| | | slow-read | survived | 80 | 9 | 57 | 0 / 23 | 318 | 14,438 | 33% | 100 / 51% | 9.3 s |
| 256 | 342 / 4,096 | pipelining-flood | killed | 256 | 24 | 226 | 29 / 102 | 228 | 3,041 | 100% | 0 / 0% | |
| | | slow-read | survived | 152 | 8 | 105 | 0 / 34 | 655 | 16,964 | 28% | 100 / 60% | 9.2 s |
| 256 | 684 / 4,096 | pipelining-flood | killed | 237 | 22 | 202 | 104 / 116 | 1,368 | 4,264 | 100% | 0 / 0% | |
| | | slow-read | survived, at the limit | 256 | 9 | 221 | 0 / 3 | 92 | 18,038 | 44% | 100 / 56% | 7.3 s |
| 256 | 342 / 32 | pipelining-flood | killed | 251 | 23 | 219 | 90 / 137 | 684 | 788 | 100% | 0 / 0% | |
| | | slow-read | survived | 82 | 9 | 46 | 0 / 4 | 270 | 2,834 | 11% | 100 / 87% | 7.2 s |
| | | json-nesting-bomb | survived | 214 | 109 | 96 | 95 / 0 | 684 | 2,096 | 88% | 100 / 17% | 7.2 s |
| | | json-bignum | survived | 99 | 29 | 62 | 62 / 0 | 684 | 4,417 | 88% | 100 / 17% | 7.2 s |
| | | large-upload | survived | 85 | 7 | 66 | 45 / 0 | 513 | 32,768 | 67% | 100 / 50% | 4.1 s |
| | | rapid-reset | killed | 255 | 31 | 217 | 113 / 104 | 682 | 774 | 83% | 6 / 0% | |
| | | repeat: pipelining-flood | killed | 256 | 25 | 226 | 88 / 138 | 684 | 822 | 100% | 0 / 0% | |
| | | repeat: slow-read | survived | 94 | 7 | 48 | 0 / 4 | 271 | 2,263 | 15% | 100 / 87% | 7.1 s |
| 512 | 363 / 4,096 | pipelining-flood | killed | 512 | 29 | 327 | 98 / 258 | 726 | 3,981 | 100% | 0 / 0% | |
| | | slow-read | survived | 160 | 8 | 111 | 0 / 35 | 698 | 17,385 | 35% | 100 / 56% | 8.3 s |
| 512 | 726 / 4,096 | pipelining-flood | killed | 506 | 32 | 445 | 189 / 280 | 1,452 | 5,594 | 100% | 0 / 0% | |
| | | slow-read | survived, one response cut | 279 | 8 | 203 | 0 / 49 | 997 | 23,710 | 27% | 100 / 60% | 7.5 s |
| 512 | 1,452 / 4,096 | pipelining-flood | killed | 524 | 21 | 207 | 135 / 106 | 2,903 | 6,519 | 100% | 0 / 0% | |
| | | slow-read | killed | 512 | 15 | 414 | 0 / 131 | 2,891 | 19,462 | 100% | 47 / 4% | |
| 512 | 726 / 32 | pipelining-flood | killed | 512 | 36 | 468 | 188 / 279 | 1,451 | 1,544 | 100% | 0 / 0% | |
| | | slow-read | survived | 189 | 8 | 106 | 0 / 17 | 1,363 | 5,469 | 8% | 100 / 85% | 7.2 s |
| | | json-nesting-bomb | survived | 396 | 149 | 193 | 182 / 0 | 1,421 | 32,643 | 2% | 99 / 96% | 3.0 s |
| | | json-bignum | survived | 189 | 46 | 132 | 131 / 0 | 1,452 | 5,755 | 83% | 100 / 20% | 7.2 s |
| | | large-upload | survived, every gate passed | 124 | 8 | 102 | 101 / 0 | 1,382 | 32,768 | 33% | 100 / 100% | 4.0 s |
| | | rapid-reset | killed | 512 | 40 | 442 | 204 / 237 | 1,450 | 1,861 | 88% | 4 / 0% | |
| | | repeat: pipelining-flood | killed | 442 | 27 | 393 | 187 / 222 | 1,452 | 1,561 | 100% | 0 / 0% | |
| | | repeat: slow-read | survived | 136 | 10 | 90 | 0 / 6 | 452 | 5,299 | 11% | 100 / 85% | 7.1 s |

slow-read at the backlog-32 caps, three more runs each, with a second attack of 32,768
connections 15 s in:

| Box | Cap / backlog | Peaks | Liveness fail | Healthy kept / fresh | Fresh p99 | Longest without a fresh success |
|---|---|---|---|---|---|---|
| 256 | 342 / 32 | 106, 113, 121 | 32, 23, 28% | 100 / 80, 83, 74% | 7.2 to 8.1 s | 7 to 9 s |
| 512 | 726 / 32 | 222, 211, 243 | 23, 19, 27% | 100 / 79, 87, 83% | 7.2 to 8.1 s | 7 to 9 s |

Every survivor recovered to 100% within one `write_ms`. The one response cut short was
a fresh client's 300 KB file, stalled partway for 10 s during slow-read; the gates count
it. Twice under json-nesting-bomb, an `/echo` upload got a 503 from `gather_grow`.

### What kills a box

- **slow-read: the number admitted.** B accepts all 32,768. At 256 MiB, `kernel`
  reaches 201 MiB, about 6.3 KiB a connection, with 8 MiB of `sock`. Any cap up to 684
  a worker survives at 256 MiB, and 1,452 is killed at 512 MiB.
- **pipelining-flood and rapid-reset: what each admitted connection grows.** In a
  4 GiB box at 171 a worker (342 slots), the accepted sockets held these, median per
  socket after 2 s:
  - 2,530 KiB in the send queue, nearly all of it unsent (`notsent` 2,490 KiB), with
    `tb` autotuned to 2,565 KiB;
  - 267 KiB in the receive queue;
  - about 230 KiB of `anon` a connection.

  That is about 3 MiB a slot, 940 MiB of `sock` for 342 slots. Among 32,768
  connections, each gets little CPU and stays near 100 KiB. A cap gives the few it
  admits the CPU to fill their buffers. A 256 MiB box holds about 60 such slots.
  - pipelining-flood grows about 650 MiB/s, filling 512 MiB in 0.75 s.
  - rapid-reset grows about 90 MiB/s over 5 s, at about 140 KiB received and 165 KiB
    queued to send per connection.
- **Sockets waiting to be accepted aren't charged to the box.** At 512 MiB with cap
  363, 8,194 waiting sockets held 129 MiB of receive queues, while `sock` (327 MiB) was
  below the accepted sockets' own 357 MiB. Linux charges a socket's memory to the
  cgroup when it's accepted.
- **The backlog decides who waits.** At 4,096, the ring accepts past the cap and
  closes the excess. New clients are reset or wait behind attack sockets: 51 to 60%
  completed under slow-read. At 32 they retry SYNs instead: 85 to 87%, with p99 near
  7 s.
- **Already-connected clients keep their service.** The connected cohort completed
  100% in every box that survived.
- **The attack client dials each connection once.** Under backlog 32, slow-read
  established 2,263 to 5,469 of its 32,768, and the JSON attacks 2,096 to 5,755,
  except one run that established 32,643. The second-burst repeats are the fairer
  test.

### The receive window, 4 GiB

- **B's handshake on loopback:** window 65,483, MSS 65,495, scale 7.
- **Under pipelining-flood:** the median socket keeps `rcv_space` at 65,483 and `rb`
  at 128 KiB, with 127 KiB queued. A tail autotunes to an `rb` of 1.9 MB with 716 KB
  queued.
- **The route's `initrwnd`:** it counts whole segments, and one loopback segment is
  64 KB, the window it already has. So it offers no contrast, and the route was left
  as it was.

Listener `TCP_WINDOW_CLAMP`, a diagnostic build only:

| Clamp | SYN-ACK window | Scale | During the flood | Upload, 1 ms | Upload, 80 ms |
|---|---:|---:|---|---:|---:|
| none (B) | 65,483 | 7 | | 702 MB/s | 46.8 MB/s (20 ms: 162 MB/s) |
| 16 KiB | 16,384 | 0 | tail `rb` to 3.5 MB, 1.3 MB queued | | |
| 32 KiB | 32,768 | 0 | tail `rb` to 3.2 MB, 1.3 MB queued | 46 MB/s | 0.77 MB/s (6.1 Mbit/s) |
| 48 KiB | 49,152 | 0 | tail `rb` to 0.9 MB | | |

Linux derives the scale from the smaller of the clamp and the largest receive buffer,
so any clamp below 64 KiB negotiates scale 0. All three sizes were dropped on that rule,
and the 32 KiB upload confirms the cost. Autotuning still raised the effective window
to 65,535, and the tail's buffers to megabytes. A clamp of 64 KiB or more gets scale 1
but sits at or above B's median window, so it saves nothing.

### B at 4 GiB, repeated (2026-12-17)

**B fails the 4 GiB goal.** Three runs of pipelining-flood with the healthy clients, as
HttpArena runs the entry: `/server-tls`, which holds io_uring instances and no epoll
instance. Peaks in MiB:

| Run | Verdict | Peak | `anon` | `sock` | Receive / send queues | Accepted | Liveness fail | Healthy kept / fresh |
|---|---|---:|---:|---:|---|---:|---:|---|
| 1 | OOM-killed | 4,124 | 754 | 2,900 | 2,087 / 683 | 31,767 | 43% | 25% overall |
| 2 | survived, at the limit | 4,095 | 678 | 3,241 | 2,056 / 829 | 12,929 | 15% | 79% overall |
| 3 | OOM-killed | 4,120 | 877 | 2,828 | 2,133 / 637 | 31,489 | 40% | 19% overall |

With the two runs in "The close goes", B has survived 2 of 5 runs, and been OOM-killed
in 3.

### Next (decided 2026-12-17)

- **Budget blocked writers, per worker.** A connection is charged a fixed reservation
  when it enters write backpressure, and the charge is released when it drains or
  closes. When a worker's share of the budget can't take a charge, a connection is
  shed.
  - **The budget** is `Config.memory_budget`, divided among the workers at startup.
  - **Kept:** the receive path, and TCP receive autotuning.
  - **No cost to ordinary requests:** no added system calls or shared atomic
    operations.
  - **Open:** the reservation's size, and which connection is shed.
- **Its targets:**
  - no measurable loss of rate on ordinary traffic;
  - next to no added memory for an idle connection;
  - comfortable survival at 4 GiB;
  - then the small boxes, giving up concurrency only under memory pressure.
- **Unmeasured:**
  - `serve_epoll` under any attack;
  - the other attacks at small sizes;
  - the full suite.

## The budget, the whole suite (2026-12-18)

goose-http `v0.8.6`, `v0.8.5` with the budget for blocked writers at 3 MiB a charge,
oldest shed first, file waits uncharged: **all 43 attacks survived, none OOM-killed**,
where the board's last run had 29 of 43. On Tiamat, WSL2 kernel 6.18.58.1, Docker
Desktop 29.8.2: HttpArena `f0225aa`'s `scripts/resilience.sh plod`, the 4 GiB box on 2
CPUs, the attack client on CPUs 2-15, `tcp_mem` at 1.5, 2.0, and 2.5 M pages, and
`tcp_rmem`'s maximum at 6 MiB. Peak MiB, one run each:

| Attack | Peak | Attack | Peak | Attack | Peak |
|---|---:|---|---:|---|---:|
| abort-storm | 48 | header-count-flood | 2,906 | redos-headers | 450 |
| chunk-extension-flood | 727 | hpack-bomb | 2,689 | settings-flood | 109 |
| chunk-size-overflow | 205 | huge-chunk | 226 | slow-body | 219 |
| content-length-prealloc | 212 | json-bignum | 3,479 | slow-headers | 235 |
| continuation-flood | 2,665 | json-nesting-bomb | 3,790 | slow-read | 2,018 |
| cookie-flood | 400 | keepalive-hoard | 174 | tiny-chunk-flood | 1,772 |
| decomp-codec-bypass | 3,004 | large-upload | 2,853 | tls-handshake-flood | 250 |
| decompression-bomb | 2,830 | madeyoureset | 52 | trailer-flood | 223 |
| dheat | 8 | multipart-flood | 2,362 | window-stall | 1,306 |
| duplicate-header-merge | 3,494 | percent-decode-quadratic | 400 | ws-deflate-bomb | 2,335 |
| empty-frame-flood | 117 | ping-flood | 110 | ws-fragment-bomb | 2,934 |
| expect-100-continue | 190 | pipelining-flood | 2,881 | ws-giant-frame | 231 |
| fd-exhaustion | 32 | qvalue-cpu-bomb | 528 | ws-pong-flood | 145 |
| hashdos | 3,014 | range-bomb | 421 | | |
| header-bomb | 2,328 | rapid-reset | 3,910 | | |

Six attacks peak above 3 GiB. rapid-reset at 3,910 MiB and json-nesting-bomb at 3,790
are close to the limit.

Rate, wrk `-t8 -c256`, 6 alternating rounds, medians in req/s, `v0.8.5` against
`v0.8.6`: `/baseline11` 211,976 and 211,533, `/echo` with 20 KB bodies 92,040 and
91,759, and a 300 KiB static file 17,368 and 17,293, each within its rounds' spread.

Released in `v0.8.6` (2026-12-18).

## The whole suite at the harness's defaults (2026-12-19)

Tiamat (Ryzen 7 5800X3D, WSL2 kernel 6.18.58.1, Ubuntu 26.04). Plod's entry at Plod
`b8f84f36` with goose-http `12782241` in place of its pinned package (the image records
the one commit of each its package cache resolved), Goose `v2026.6`. HttpArena at
`f0225aa`, its resilience script with its defaults: 4 GiB box on CPUs 0-1 (2 workers),
attack client on CPUs 2-15, 32,768 connections, at most 45 s an attack, an attack ending
early once the server clearly survives (liveness 100% and its peak flat for 6 s, after
at least 8 s). Peaks are the box's cgroup `memory.peak`.

- The VM's default `tcp_mem` (190,437 253,919 380,874 pages): 43 of 43, no OOM kill.
  Highest peaks: slow-read 1,975 MiB, pipelining-flood 1,845, rapid-reset 1,343,
  window-stall 1,307.
- `tcp_mem` raised to 1,500,000 2,000,000 2,500,000 pages: 43 of 43, no OOM kill, none
  above 3 GiB. Highest peaks: rapid-reset 2,181 MiB, pipelining-flood 2,090, slow-read
  2,019, json-bignum 1,919, json-nesting-bomb 1,738.

Before each suite, TIME_WAIT and the TCP memory count were back at idle and `tcp_mem`
matched what was recorded beforehand; afterwards the old values were restored and
checked, and no container, listener or socket in TIME_WAIT was left. Against
2026-12-18's run on `v0.8.6`, where six attacks peaked above 3 GiB, the highest peak is
down from 3,910 MiB to 2,181; the WebSocket low-water mark and the listener's
`SO_RCVBUF` cap are among the changes since.

## Admission at 256 MiB, with the budget (2026-12-19)

**No admission setting meets the gates at 256 MiB, so none changes.** A cap of 342 a
worker with backlog 32 ends the OOM kills on five of the six attacks, and the clients
already connected keep 100% service. New connections fail on every attack, though, and
rapid-reset still kills the box.

Setup: the setup of "Small boxes" above, with goose-http `12782241` and Plod `b8f84f36`,
and Plod's entry patched for the lab only to read `max_conns` and `backlog`.
`memory_budget` stays at its default, three quarters of the box over the workers. The box
is 256 MiB, with `tcp_mem` raised and restored afterwards. Each trial adds a second attack
of 32,768 connections 15 s in. Three repetitions, rotated. The conditions:

- d: the entry's defaults, 65,536 a worker and backlog 4,096;
- b: backlog 32;
- c: a cap of 342 a worker;
- cb: both.

The gates are those of "Small boxes", plus one: new clients' p99 is at most 3 s during
the attack, leaving out the class that reads 3 s late on purpose. A failed attempt
counts as the 10 s deadline. An attack counts as passed when 2 of 3 trials pass and
none is OOM-killed.

OOM kills in 3 trials:

| Attack | d | b | c | cb |
|---|---:|---:|---:|---:|
| slow-read | 3 | 3 | 0 | 0 |
| pipelining-flood | 3 | 2 | 1 | 0 |
| json-nesting-bomb | 2 | 2 | 2 | 0 |
| json-bignum | 3 | 3 | 2 | 0 |
| large-upload | 3 | 2 | 0 | 0 |
| rapid-reset | 2 | 1 | 0 of 2 | 3 |

No condition passes any attack. c's third rapid-reset trial didn't start: the box
killed before it still held the port. cb per attack, over its 3 trials:

| Attack | Peak MiB | Healthy, during | Connected / new | Longest without a new success |
|---|---|---|---|---|
| slow-read | 103 to 110 | 93 to 97% | 100 / 78 to 91% | 8.5 to 8.8 s |
| pipelining-flood | 232 to 238 | 96 to 97% | 100 / 84 to 91% | 1.0 to 1.4 s |
| large-upload | 50 to 53 | 97 to 98% | 100 / 89 to 93% | 1.0 s |
| json-nesting-bomb | 135 | 72 to 74% | 100 / 17 to 21% | 42 to 43 s |
| json-bignum | 60 to 64 | 73% | 100 / 19% | 43 s |
| rapid-reset | 242 to 259, killed | 26 to 73% | | 46 to 70 s |

New clients are those that connect for each request, without the class that reads late.

- **Against 2026-12-17's B, without the budget:** cb now survives pipelining-flood,
  which killed every box then, at 232 to 238 MiB.
- **The cap makes new clients wait.** Under the JSON attacks, attack connections hold
  all 684 slots for about 38 s, and new clients time out connecting.
- **rapid-reset grows the queues of connections that aren't blocked writers**, which the
  budget doesn't charge: 240 MiB and more of `sock` among at most 684 connections.
- **The defaults fail at 256 MiB before any memory of the server's:** under slow-read
  they accept all 32,768 connections, and the kernel's memory for them fills the box.

The burst gate (500 and 2,000 clients, at once and over 1 s) wasn't run: it is for
settings that pass the attacks, and none did. A run with cb's backlog set by mistake to
4,096 was discarded. Open: the same grid at 512 MiB. Why rapid-reset grew the queues is
in the next section.

## rapid-reset: every client reset spends (2026-12-19)

**Fixed in `b4e906dc`: rapid-reset passes at 256 MiB with the defaults, and peaks at
133 MiB at most at 4 GiB, from 2.2 GiB.**

The cause was in the code, with no capture needed. The attack sends each request's
HEADERS with END_STREAM and then its RST_STREAM, and never reads. The handler answers
when the HEADERS arrive, so the reset finds a stream already answered, or already
closed, and spent nothing. The reset budget never ran out, and every answer's HEADERS
frame, which flow control doesn't hold back, queued in a send buffer the client never
read. At the peak, 207 to 217 MiB of the box's 242 to 259 MiB was the accepted sockets'
send queues, about 310 KiB each.

The change: every RST_STREAM the client sends spends the budget (burst 512, 32 a
second). The resets this side makes still spend only for streams not yet answered.

P is `b6618385`, Q is `b4e906dc` on it, both with Plod `0ad7026a`, and the lab build of
the entry. Set up as in "Admission at 256 MiB".

At 256 MiB, rapid-reset, 3 trials each, rotated:

| Build | Setting | OOM kills | Peak MiB | Healthy, during | New clients |
|---|---|---:|---|---|---|
| P | defaults | 3 | 244 to 256 | 21 to 35% | 28 to 39% |
| P | cap 342, backlog 32 | 3 | 251 to 254 | 34 to 83% | 11 to 65% |
| Q | defaults | 0 | 134 to 173 | 100% | 100%, p99 12 to 23 ms |
| Q | cap 342, backlog 32 | 0 | 16 to 18 | 99 to 100% | 96 to 100% |

Q with the defaults passes every gate in all 3 trials. With the cap it passes 1 of 3:
2 and 4 of its 94 new clients were refused at the cap. Under Q the attack established
19,071 to 25,673 connections, and the server ended 11,711 to 12,401 of them while it
ran.

HttpArena's script at its defaults, 4 GiB box, `tcp_mem` raised, 3 rounds alternating
P and Q, peak MiB:

| Attack | P | Q |
|---|---|---|
| rapid-reset | 2,220, 2,160, 2,109 | 133, 42, 92 |
| madeyoureset | 41, 57, 77 | 82, 117, 67 |
| settings-flood | 92, 105, 149 | 128, 120, 147 |

Every run passed. madeyoureset and settings-flood stay near 100 MiB on both. The
small-box harness has no setup for madeyoureset, so it ran only here.

## A publisher whose client shuts its side (2026-12-20)

On `serve_epoll`, an upgraded publisher that sends again at each `DRAINED` kept going
when its client shut its side and kept reading: 1.6 GB in 5 s on macOS, for as long as
the client read. `advance` sent and granted the next credit without a `recv`, so it
never saw the end. The loop now keeps RDHUP's edge on the connection, grants no credit
after it, and the `recv` that finds the end closes the connection with `CLOSED`, as
`serve` does. A plain HTTP/1.x connection still sends its responses before it reads, so
pipelined requests followed by a shutdown still get them all, and a client that
doesn't read is still closed by `write_ms`. `scripts/test-half-close.py` checks
`/stream` on both loops now, beside `/tick`; it fails on epoll without the change.
