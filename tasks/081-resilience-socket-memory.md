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
- [ ] slow-read and pipelining-flood: decide whether to cap socket buffers (below).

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

## Draft for the changelog

Changed:

- A refused connection drops at most 64 KiB while it lingers, and is reset past that,
  which frees its socket's queue. HttpArena's resilience attacks kept each lingering
  socket's receive buffer full, and at 32,768 connections in a 4 GiB box the socket
  memory charged to the box OOM-killed it. Plod's entry, the 14 attacks it failed on
  HttpArena's host: 13 pass with peaks of 0.9 to 4.0 GiB
  ([decision](docs/decisions.md#a-refused-connection-drops-at-most-64-kib-before-its-reset)).
