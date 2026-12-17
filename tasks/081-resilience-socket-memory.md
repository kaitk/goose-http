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
- [ ] No loss of rate on the REST tiers and Plod's entry: the change adds a compare per
  receive. In WSL2 on Tiamat, Plod `v0.5.27`'s entry on CPUs 0-1, wrk on CPUs 2-15 with
  512 connections, 8 alternating rounds of 10 s, medians: `/baseline11` 91,500 req/s
  on `v0.8.3`, 89,700 with the change; `/echo` with 20 KB bodies 46,600 and 46,000.
  Rounds spread ±10% (one at 50,400), so this shows no loss larger than the noise.
  A run on a quiet machine remains.
- [x] slow-read and pipelining-flood: bound what a client that doesn't read holds,
  without capping socket buffers (below), with decisions.
- [ ] All 43 attacks at 32,768 connections in a 4 GiB box with `tcp_mem` raised, no
  attack above about 3 GiB. The second change's reset as pushed, which spares bodies,
  is still to measure (below).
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
([decision](../docs/decisions.md#a-refused-connection-drops-at-most-64-kib-before-its-reset)).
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
  survived at 1,123 MiB. A first version applied it to bodies too, and reset the test
  suite's `/echo` client, which streams 10 MB while it reads more slowly.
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
| | `serve_epoll`, B's goose-http | OOM-killed, liveness 37.5% | 4,096 | 866 | 2,855 | 2,271 |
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
- `serve_epoll`'s 1,123 MiB from before was one run; it has the same receive queues.

Changing the ring's next receive can't reach the receive queues, so nothing was built
on top. Open for the owner: whether pipelining-flood's headroom is worth a close at all,
given that no rule seen yet tells a client that doesn't read from one that reads but
pipelined a large response, or a cap on the receive window (`TCP_WINDOW_CLAMP`), which
would serve the json attacks too.

Out of scope here, recorded for later: the sweep skips an h2 connection while any of its
streams waits, and h2 keeps `idle_ms` where HTTP/1.1 moves to `write_ms`.
