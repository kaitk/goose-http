# Current design decisions

Use the [API](api.md) for caller-visible behavior and the
[architecture](architecture.md) for implementation details. Keep the trade-offs
that still guide changes here. Replace a decision when its assumptions change.
The [historical record](decision-history.md) explains earlier releases.

## Public behavior

Fix incorrect behavior on the default path. A separate mode makes sense when
both behaviors serve callers. A golden file alone gives no reason to keep the
old result. For intentional API changes, document what callers need to change
in the [changelog](../CHANGELOG.md).

Keep convenience functions composable from the same public operations a program
can use itself. That lets handlers customize one step without duplicating the rest.

## Where work runs

Each worker owns its connections so ordinary requests need no coordination across
threads. Keep blocking work off the event loop. Use lanes for blocking jobs and
return results through a wait. A service manager restarts a crashed process because
the other workers may share damaged state.

Bound memory held for slow peers. Charge gathered bodies as their bytes arrive.
Reserve WebSocket message storage while a message is in progress. Charging every
connection its maximum up front would exclude clients that send small messages.

A UDP datagram's source address proves nothing, and a QUIC connection holds tens of
KB from its first one. Let few clients hold one before they answer from their address,
and for less time than a handshake gets. Send a Retry only past that, since it costs
every client a round trip.

Whether a client may keep a connection is the handler's to say, since only it can check a
credential. Its mark is about places alone, and ends with the next request's head, so no
revocation has to find connections. Clients without one share what's left. One that has
shown nothing gives way at once, and one that has begun keeps its place for long enough to
show itself: letting the newest push that one out would let none through a handshake while
strangers reconnect. A memory budget still comes before a mark, or marked clients could
take the process down. HTTP/3 has no marks until a server needs them there. A limit for
each address doesn't bound a flood from many, and counts the clients of one proxy as one,
so it's left to the firewall or proxy.

A stop is final, so one that comes while the workers start ends them too. No loop of the
process serves again, and nothing needs to tell an old stop from a new one.

A program that must have its ports opens them in main, where a failure can still be
handled, and the port must be free then: two copies sharing one through `SO_REUSEPORT`
would each serve some of the clients.

## Package boundaries

HTTP parsing, routing, response building and JSON stay in Goose so benchmarks
measure Goose. Keep system calls and kernel structures behind thin C functions.
If a profile shows a cost Goose cannot avoid, isolate that operation and record
the limitation in [Goose findings](goose-findings.md). Revisit it when Goose
provides a way to express the operation.

Keep optional dependencies with their users. Programs can serve precompressed
files without linking codecs. Dynamic compression uses `http.compression` and
goose-compress. TLS uses goose-tls. See [files and compression](architecture.md#files-and-compression)
and [TLS](architecture.md#tls) for the boundaries.
