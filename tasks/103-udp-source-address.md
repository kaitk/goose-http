# 103: Answer HTTP/3 from the address the client asked

Status: todo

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

## Acceptance criteria

- [ ] On Linux, on both loops, a listener on every address answers each QUIC client from
      the address its datagram came to, over IPv4 and IPv6, with GSO too
- [ ] The same on macOS, or `docs/known-issues.md` says that it doesn't
- [ ] Retry, a refusal, and a close go from that address as well
- [ ] A test fails without the change
- [ ] The cost of a request over HTTP/3 is measured before and after
