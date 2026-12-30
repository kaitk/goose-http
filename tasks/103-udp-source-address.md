# 103: Answer HTTP/3 from the address the client asked

Status: done

A UDP listener bound to every address answers from the address the kernel picks for the
route, not the one the client's datagram came to. A QUIC client drops an answer from
another address, so a server with several addresses serves HTTP/3 on one of them only.
Browsers then stay on TCP, and nothing in the server's log says why.

goose-http neither asks for the destination address (`IP_PKTINFO` and `IPV6_RECVPKTINFO`
on Linux, `IP_RECVDSTADDR` or its like on macOS) nor names a source when it sends. TCP
isn't affected, since an accepted socket keeps the address it was reached at. A listener
bound to one address isn't either.

To see it, serve HTTP/3 on every address, on Linux, where 127.0.0.2 is loopback too. With
aioquic, this prints which address answers a client at 127.0.0.1:

```python
"""usage: source.py PORT SNI"""
import socket, sys, time
from aioquic.quic.configuration import QuicConfiguration
from aioquic.quic.connection import QuicConnection
for to in (("127.0.0.1", int(sys.argv[1])), ("127.0.0.2", int(sys.argv[1]))):
    q = QuicConnection(configuration=QuicConfiguration(is_client=True, alpn_protocols=["h3"], server_name=sys.argv[2]))
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.bind(("127.0.0.1", 0)); s.settimeout(2)
    q.connect(to, now=time.time())
    for d, _ in q.datagrams_to_send(now=time.time()): s.sendto(d, to)
    try: print("asked", to[0], "answered from", s.recvfrom(65536)[1])
    except TimeoutError: print("asked", to[0], "no answer")
```

The second line should name 127.0.0.2.

## What changed

`UdpPeer` (`sys.goose`) carries the local address beside the peer's, and the shims fill it
in on a socket bound to every address and send from it. It isn't known on a socket bound
to one address, where nothing changes but the check for it. The interface sent is always
0, so the route stays the kernel's to pick. A run sent with GSO ends where the local
address changes.

A connection answers from the address its first Initial came to. Datagrams of it that come
to another of this machine's addresses, as behind a balancer that changes its translation,
are still taken: QUIC authenticates them, and dropping them would protect nothing.

Checked on 2026-12-30:

- Linux 7.0 on arm64 in Docker, on io_uring, its emulation, and epoll, listening on the
  empty address, `::`, and `0.0.0.0`: the script above names 127.0.0.1 both times before
  the change, and 127.0.0.2 the second time after it. Over IPv6, with `fd00::2` added to
  `lo`, a client at `::1` that asked `fd00::2` was answered from `::1` before and from
  `fd00::2` after.
- macOS 27.3.1 on arm64, on `serve` and `serve_epoll`, both over kqueue: a client at
  127.0.0.1 that asked the machine's address on its network was answered from 127.0.0.1
  before, and from the address it asked after, on `::` and `0.0.0.0`. The machine's
  127.0.0.2 isn't configured, so `test/h3/h3_source.goose` asks 127.0.0.1 there, and
  `fe80::1` on `lo0` from `::1`, which fails without the change.
- Windows has no HTTP/3 yet. Its shim's change, a field in an unused struct, wasn't
  compiled.

`test/h3/h3_source.goose` checks Version Negotiation, a handshake, a long response, a
Retry, a refused ALPN, and a close, on both wildcards and every loop. A second IPv6 address
needs privileges, so over IPv6 the suite checks the shim: that it reads the address, and
that the kernel refuses to send from one that isn't the machine's.

One case still fails on Linux: a client at an address that isn't link-local asks a
link-local one. The kernel sends from that only with an interface named, so the answer is
refused, where before it went from another address. By default clients pick a link-local
address of their own there (RFC 6724, section 5, rule 2), and that is answered.

## Cost

None measured (2026-12-30): the server's CPU time a request, from schedstat, in ns, medians
of 5 alternating rounds of 200,000 requests, against `e31cf746`. Linux arm64 in Docker on a
Mac, both built with `-O2`, one worker on CPU 0, h2load on CPUs 2-9 with 64 connections of
64 streams. The rounds of one build spread by up to 13%, so a difference of a few percent
wouldn't show. The VM has no instruction counter.

| Loop | Listening on | Response | Before | After |
|---|---|---:|---:|---:|
| io_uring | every address | 1 B | 1,117 | 1,088 |
| io_uring | every address | 20,000 B | 30,280 | 30,293 |
| io_uring | 127.0.0.1 | 1 B | 1,097 | 1,061 |
| epoll | every address | 1 B | 1,114 | 1,088 |
| epoll | every address | 20,000 B | 30,253 | 30,244 |

## Acceptance criteria

- [x] On Linux, on both loops, a listener on every address answers each QUIC client from
      the address its datagram came to, over IPv4 and IPv6, with GSO too
- [x] The same on macOS, or `docs/known-issues.md` says that it doesn't
- [x] Retry, a refusal, and a close go from that address as well
- [x] A test fails without the change
- [x] The cost of a request over HTTP/3 is measured before and after
