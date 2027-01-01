# Protections by protocol and loop

A client can hold a worker's memory, its places and its time. This is the list of what
limits each, on every protocol and loop: the function that enforces the limit, and the
test that fails without it. Change it in the same commit as a protection, a buffer, a
protocol or a loop. [API](api.md) describes the options, and
[architecture](architecture.md) how the loops work.

## Reading a cell

| Cell | Meaning |
|---|---|
| `function`: `test` | Covered. The test was seen to fail with the protection removed |
| `function`: **no test** | Covered in the code, but no test fails without it |
| **Missing** | A real client got past the limit that the other protocols have |
| None, or n/a | Not applicable, with the reason |
| **Unverified** | The platform it needs is named under [Not verified](#not-verified) |
| Lead N | Open in [task 102](../tasks/102-protocol-loop-parity.md#leads) |

`a` / `b` is `serve_epoll`'s function and then `serve`'s, where each loop has its own.
"Both" is a function of the same name in each. A test named `test-http.sh slow` is that
mode of `scripts/http_client.py`, as `scripts/test-http.sh` runs it; `test-drain-turns`
is in `scripts/`; the rest are under `test/`. One in a `parts/` folder there, such as
`h3_retry`, runs in the test that imports it, and `test/run_tests.py` takes its name too.

### Which paths behave alike

The tables have a column for each protocol. The other combinations follow from what the
paths share:

| Path | Code | How to read it |
|---|---|---|
| `serve` on io_uring | `uring.goose` over `shim/uring.c` | As the tables say |
| `serve`, emulated over epoll | `uring.goose` over `shim/ring_epoll.c` and `shim/net.c` | As on io_uring. The loop can't tell them apart |
| `serve`, emulated over kqueue | The same over `shim/kqueue.c` | As on io_uring, but for the [macOS differences](#where-a-platform-differs) |
| `serve` with `ring_direct` | `uring.goose` over direct descriptors | As on io_uring, but for the [`ring_direct` differences](#where-a-platform-differs) |
| `serve` on IOCP | `uring.goose` over `shim/iocp.c` | HTTP/1.1 and h2c only: Windows has no TLS or HTTP/3. Every cell is **unverified** |
| `serve_epoll` on Linux | `epoll.goose` over `shim/net.c` | As the tables say |
| `serve_epoll` on macOS | `epoll.goose` over `shim/kqueue.c` | As on Linux, but for the [macOS differences](#where-a-platform-differs) |

- **HTTP/1.1** is `answer` in `http.goose` on both loops, and **h2** is `h2_answer` in
  `h2.goose`. The loops own the sockets, the deadlines and the queues around them.
- **TLS** wraps the same two. It changes the handshake's deadline, how a connection
  closes, and files, which go out as sealed bytes from memory. A cell says so where that
  matters.
- **HTTP/3** is `h3.goose` on both loops, with its own sockets, timers and queues. A loop
  only tells it that a socket is readable and that time has passed, so an HTTP/3 cell
  holds for every loop and platform that serves it.

### Which paths a test runs

A cell's test covers the paths it runs. On the others the function is the same, and the
cell is covered with no test of its own.

| Path | Tests that run it |
|---|---|
| `serve` on io_uring and `serve_epoll`, on Linux | All, but those of one loop, which say so in their name or cell |
| Both loops over kqueue, on macOS | The same, but `write_progress` and `unsent_mark`, which need Linux. `test-http.sh slow` there doesn't notice `serve` reading on past `max_queued`; `h2_blocked_output` does |
| `serve`, emulated over epoll | `contract`, `h2_blocked_output`, `h2_held_budget`, `closed_status`, `head_first`, `pipelined`, `write_progress`, `trusted` and the `trusted_*` tests but `trusted_budget`, `h3_drop`, `h3_pieces`, `h3_stream_stall`, `h3_wait`, and `test-http.sh` with `LOOP=uring-epoll` |
| `serve` with `ring_direct` | `pipelined`, `pipelined_notify`, `direct`, `ring_buffers`, and `test-http.sh` with `LOOP=uring-direct` |
| TLS under HTTP/1.1 and h2 | `contract`, `h2_blocked_output`, `h2_held_budget`, `h2_paused_output`, `h2_stream_stall`, `trusted`, and `test-http.sh`'s `tls`, `tls-slow`, `tls-drop`, `tls-h2`, `max-conns` and `stop` |

`test/server/contract` runs what every protocol must do about a stuck or leaving client
on HTTP/1.1, h2c, both over TLS, and HTTP/3, each on `serve_epoll`, `serve` and the
emulated ring. Its `CASES` lists every combination, with the limit that ends it or why it
doesn't apply. One left out changes its output. Give a new protocol a place in
`PROTOCOLS`, and a new loop one in `LOOPS`: the test can't find them itself.

## Memory

`Config.memory_budget` gives each worker a share, and what's charged to it ends
connections before it's passed. Without a budget only the limits
[for each connection](#buffers) hold.

| Protection | HTTP/1.1 | h2 | HTTP/3 |
|---|---|---|---|
| A blocked socket is charged 3 MiB, and the oldest charge goes | `charge_blocked`, from `watch` / `queue`: `budget_shed` | The same: `h2_held_budget` | n/a: UDP sockets don't hold a client's output |
| Bytes h2's streams hold are charged before they're stored | n/a: no windows | `charge_held`, from `room_for` in both: `h2_held_budget`, `h2_upload_budget` | Counted with the rest, below |
| What a client holds is counted in bytes | n/a | n/a | `h3_fixed`, `h3_holding` and `h3_make_room`: `h3_budget` |
| TCP and HTTP/3 share one amount | `fit_h3`: `budget_both` | The same, and before a response is stored, from `room_for`: `budget_both` | `h3_make_room`: `budget_both` |
| A marked connection goes last | `charge_first`: `trusted_budget` | The same | n/a: HTTP/3 has no marks |
| A share too small for one charge stops the loop | `memory_share`: `memory_budget` | The same | The same |
| The budget is the cgroup's limit by default, on Linux | `budget_limit`: **no test** | The same | The same |
| Under a budget the kernel holds less: 32 KiB `SO_RCVBUF`, 16 KiB `TCP_NOTSENT_LOWAT` | `listen_on`'s `SMALL_BUFFERS`: `unsent_mark` for the shim's low-water mark. **No test** for the receive buffer, or that a loop asks for either | The same | n/a: `net_udp_buffers` sizes the UDP sockets', and `h3_fixed` counts them |
| Under a budget each connection's part shrinks | n/a | n/a | `h3_budget` sets `h3window_max`: `send_caps`; `long_gives`: `h3_budget`; `h3queue` and `h3max_conns`: `worker_limits` |
| Late packets of an ended connection open none | n/a: TCP's handshake | n/a | `h3_was_shed`: `h3_budget` |
| Bodies gathered by handlers share a worker's pool | `gather_promise` and `gather_grow`: `gather_pool` | The same | The same: `gather_budget` |

What the budget doesn't cover:

- One response over 3 MiB on a blocked connection is charged 3 MiB, over HTTP/1.1 and h2.
- The heads and trailers of responses aren't counted. The program sets their size.
- Up to 3 MiB of TCP's charges may stand beside HTTP/3's own buffers past the share.
- What TCP clients send and the loop holds isn't charged, but for h2's request bodies: see
  the next table.

## Buffers

Every buffer that grows with what a client sends, or fails to read.

| Buffer | Bound | Charged to | Fails without it |
|---|---|---|---|
| HTTP/1.1 input not answered yet, `c.held` | The read buffer: 16 KiB, or `max_head` if longer. `advance` stops at a full `rbuf` / `take` and `pump` stop at its length | Nothing: 16 KiB for each of `max_conns` | `outbound_loop` on `serve_epoll`, `contract` |
| HTTP/1.1 and h2 output the socket didn't take, `c.out` / `c.queued` | `advance` stops at `EAGAIN`, and `answer` at `write_buffer` / `blocked` stops reading at `max_queued`. One response may be larger | 3 MiB a connection | `h2_blocked_output`, `test-http.sh slow` on `serve` |
| HTTP/1.1 output at `MORE` | `write_buffer`, then `ROOM` in `answer` | The same | `contract` |
| h2 frames for a blocked socket. What the client sends meanwhile is acted on once the socket takes more, and `serve` reads up to `rbuf` of it. In which order the rest goes: lead 11 | `h2_answer`: `limit` in `schedule`, `store` (`H2_UNSENT`, 1 MiB) in `queue` | 3 MiB a connection, and by the byte past `store` | `h2_blocked_output`, `h2_read_turn` |
| h2 requests answered behind a blocked socket | `h2_answer`'s `hold` | The same | `driver` |
| h2 responses held for a window, `st.out` | The share. With no budget, a response for each of `h2_max_streams`, until `write_ms` | By the byte, `charge_held` | `h2_held_budget` |
| h2 upload held for a waiting handler, `st.held` | `h2_stream_window` for each stream, in `data_head`; the share | By the byte, `charge_held` from `body` | `h2_upload_budget` |
| h2 body gathered before `REQUEST` | The smaller of `max_head` and half the stream's window, in `body`; the share | The same | `driver`, `head_first`; `h2_upload_budget` for the share |
| h2 field block across frames, `h.fb` | 2 × `max_head` and a frame, in `frame`, and 64 `CONTINUATION` frames | Nothing | `driver`, `h2_continuation_cap` |
| h2 frame larger than the read buffer, `h.big` | One frame of 16 KiB: `h2_answer` checks its length first | Nothing | `scripts/test-h2spec.sh` |
| h2 tables and repeated heads, `h.dec`, `h.enc`, `h.older`, `h.before` | `HPACK_TABLE_SIZE`, 4 KiB; `H2_KEPT_OLDER`, 23 heads; `H2_OLDER`, 7 requests | Nothing | `hpack_rules` for a table's size, `driver` for `H2_OLDER`, `head_replay` for `H2_KEPT_OLDER` |
| HTTP/3 upload not read yet | The windows, in `h3_stream_in`: 1 MiB a stream, and 2 to 16 MiB a connection as it reads (`h3_window`) | By the byte, `h3_holding` | `window_growth` |
| HTTP/3 ranges past a gap | `H3_APART`, 512 a stream, in `rx_fits` | By the byte | `h3_gaps`, `spans`, `rx_model` |
| HTTP/3 body gathered before `REQUEST` | The smaller of `max_head` and half the stream's window, `h3_outgrows` | By the byte, `c.kept` | `h3_pieces` |
| HTTP/3 `CRYPTO` data | 16 KiB for each packet space, set in `h3_accept` | By the byte | `receive_runs` |
| HTTP/3 output queued | 128 KiB a stream (`H3_SEND_AHEAD`); 1 MiB a connection (`h3queue`), in `h3_serve_conn`; past `H3_QUEUED`, 64 KiB, no new request is answered. One response may be larger | By the byte | `send_caps` for the connection, `ready_list` for new requests, `contract` for the stream |
| HTTP/3 output not acknowledged | `h3window_max`, 4 MiB, in `on_ack` | By the byte | `send_caps` |
| HTTP/3 datagrams the socket refused | `H3_TX_MAX`, 256 a worker. `h3_send_now` drops one the system refuses | `h3_fixed` | `h3_budget` for the count, `send_stall` for the drop |
| WebSocket messages | `WebSocket.limit`, promised from the gather pool | The pool | `ws_parts`, `ws_promise` |
| Mail for waiting exchanges | `mail_slots` of `mail_size` bytes, allocated at the start | Nothing: a fixed size | `mail_codes` |
| Clients accepted past `max_conns` | `serve_epoll` leaves them in the backlog. `serve` holds a descriptor for each in `held`, and cancels its accepts | Nothing | `test-http.sh max-conns` |

## Time

| Protection | HTTP/1.1 | h2 | HTTP/3 |
|---|---|---|---|
| A request's head | `request_ms` in all from its first byte, then 408: `busy_ms`, `owes_408` and `sweep` in both: `test-http.sh slow` | `idle_ms`: a field block that trickles in moves no stream (`h2_moves`): `h2_stream_idle` | 30 s for the connection: a head that trickles in moves nothing until it's whole, nor do trailers or an unknown frame (`H3Strm.in_body`, `h3_request_in`): `h3_head_idle` |
| The same after a keep-alive pause | `wait` / `touch` shortens `idle_ms` to `request_ms`: `contract` | As above | As above |
| A body that stops | `body_ms` since the last piece: `closed_status`, `test-http.sh slow` | `idle_ms` for the connection, `time_h2` / `touch`: `h2_stream_idle` | 30 s for the connection since any request moved, `moved_at`: `h3_stream_idle`, `h3_head_idle` |
| A connection with nothing to do | `idle_ms`, `wait` / `touch`: `contract` | `idle_ms`, then GOAWAY, `sweep` in both: `test-http.sh tls-h2` | 30 s, or the client's own shorter limit, `h3_expire`: `h3_wait_idle` |
| PINGs don't keep a stalled client | n/a | `h2_moves`: `h2_moves`, `h2_paused_output` | `moved_at`: `h3_stream_idle` |
| A client that takes nothing | `write_ms`, `busy_ms`: `write_progress`, `slow_readers`, `paused_readers` | The socket: `idle_ms` (`h2_moves`): `h2_paused_output`. A stream: `write_ms` (`h2_stalled`, from both sweeps), but not the time its socket is blocked: `h2_stream_stall`, `h2_unread_credit` | `write_ms`, `h3_sweep`: `h3_stream_stall` |
| A handler that pauses doesn't extend that | `resume` in both: `paused_readers`, `write_progress` | `h2_moves`: `h2_paused_output` | `h3_sweep` counts for the stream: `h3_stream_stall` |
| A least rate for a slow reader | 16 KiB each `write_ms` on Linux, `acked_step`: `acked_step`, `write_progress` | None, by decision: a byte keeps the stream, and the budget charges what waits | None, as h2. Under a budget, `h3_paced`: `upload_pace`, `h3_budget` |
| A handshake | `request_ms` from the accept, whatever comes: `wait` / `touch`, by `tls_ready`: `test-http.sh tls-slow` | The same | 10 s until the address is proven, `H3_PROVE_MS`: `h3_retry`. 30 s in all, `h3_packet`: `handshake_idle` |
| A refused or closing connection | `linger_ms`, in both: `contract`, `notify_waiting` on `serve`. 64 KiB more, `LINGER_BYTES`: `contract` | The same | Three timeouts of its own (`h3_close_conn`), then the state goes: `h3_stops`, `h3_wait_idle` |
| A wait for the program's answer | The `later` limit, `timed_out` in both: `later_waits` | The same: `h2_paused_output` | The same, `h3_timed_out`: `h3_wait` |
| Streams reset in one pass | n/a | 8, in `h2_answer`: `driver` | 8 a sweep, `h3_sweep`: `h3_limits` |

HTTP/3's 10 and 30 s are constants, not `Config`'s.

## Sizes

| Limit | HTTP/1.1 | h2 | HTTP/3 |
|---|---|---|---|
| `max_head` | 431, `parse`: `parse`, `refused` | 431, `field_block`: `driver` | 431, `h3_field_section`: `field_sections`. Before decoding, 2 × `max_head` and 1 KiB, `h3_request_in`: `control_errors` |
| `max_line` | 414, `parse`: `parse`, `refused` | 414, `field_block`: `driver` | 414, `h3_field_section`: `field_sections` |
| `max_body`, announced | 413, `parse`: `parse`, `refused` | 413, `field_block`: `trusted_places` | 413, `h3_field_section`: `field_sections` |
| `max_body`, as it comes | 413, `answer`: `closed_status` | 413, `body`: `closed_status` | 413, `h3_body`: `h3_wait` |
| `max_fields`, and a method's length, 16 bytes | 431 and 400, `parse`: `refused` for the method | [Task 084](../tasks/084-parity-audit-leftovers.md) | Task 084 |
| A chunk's size line, 128 bytes | `size_line`: `chunked` | n/a | n/a |
| A frame | n/a | 16 KiB, `h2_answer`: `scripts/test-h2spec.sh` | The control stream's, 64 KiB, `h3_control_in`: `control_errors` |
| A piece given to a handler | The read buffer | The read buffer | `H3_BODY_MAX`, `h3_request_in`: `h3_pieces` |
| A body the handler drops, `max_drain` | `DISCARDED` in `answer`: `drop_input`. What the loop reads for it: `throw_away` / `thrown`: `unread_rest`, `test-http.sh drop` | n/a: what comes is thrown away inside the windows, `x.skip` | n/a: `STOP_SENDING` at once, `h3_drop` |
| A body the handler answered without reading, `max_drain` | `settle` and `answer`: `unread_rest` | As above | As above |

## Counts

| Protection | HTTP/1.1 | h2 | HTTP/3 |
|---|---|---|---|
| Connections of a worker, `max_conns` | `accept_from` / `accepted` and `place`: `test-http.sh max-conns` | The same | `h3_datagram`, before `h3_accept`: `serve_again`, `h3_give_way`. The two caps are apart |
| At the cap, the quietest gives way | `give_way`, from `room` in both: `test-http.sh max-conns` | The same, by `h2_calm`: `test-http.sh max-conns` | `h3_give_way`, from `h3_room`, for a client whose address a Retry proved (`h3_crowded`): `h3_give_way` |
| One in the middle of something keeps its place | `quiet_at` in both, `tls_quiet`: `test-http.sh max-conns` | `h2_calm`: `test-http.sh max-conns` | `h3_quiet_at`: `h3_give_way` |
| Connections the handler marked keep theirs, `max_trusted` | `guest_since`, `trust`: `trusted_marks`, `trusted_places`, `trusted_turns`, `trusted` | The same | n/a: no marks |
| Scans for a place under a flood of clients | One for 64 slots a client pays for, `look_paid`: `worker_limits` | The same | n/a: no marks |
| Listeners take turns at the cap | `accept_all`: `listener_turns` / n/a: `held` is one queue for all | The same | n/a: a socket each |
| Requests of a connection, `max_requests` | `answer`: `test-http.sh requests` | n/a: HTTP/1.x only | n/a |
| Streams open at once | n/a | `h2_max_streams`, `field_block`: `driver` | 128 requests and 8 others, `strm_open`: `control_errors` |
| Streams that can wait | n/a | `h2_keyed`: `driver` | `h3_live_keys`: `h3_keys` |
| Exchanges that wait, `max_waiting` | `later`, and `arm` finds no cell: `later_keys`, `timer_table` | The same | The same |

## Floods and spoofing

| Attack | HTTP/1.1 | h2 | HTTP/3 |
|---|---|---|---|
| Frames that ask for a reply and carry nothing | n/a: none | 100, then 10 a second, `spend_control`: `driver`. WINDOW_UPDATE spends none: it gets no answer, and costs less than a small request | None: each costs the client a datagram, and `h3_flush` answers many at once |
| Requests begun and reset | n/a | 512, then 32 a second, `spend_reset`: `driver`. Refused streams spend none, and cost less than a small request | The same rate, `h3_fault`: `h3_floods` |
| Field blocks without an end | n/a | `H2_CONTINUATION_CAP`: `h2_continuation_cap`, `h2_continuation_cap_epoll` | n/a: one frame |
| TLS records that carry nothing | goose-tls ends the connection | The same | n/a: QUIC has none |
| Key updates | goose-tls's server ends the connection. With libssl's, the socket / `received` stops reading: `key_updates`, which shows it only with that server | The same | One at a time, `h3_packet`: `h3_update` |
| Forged packets, and keys used too long | n/a: TLS ends the connection | n/a | `H3_FORGERIES` and `H3_AEAD_PACKETS`: `h3_limits` |
| Replies to a spoofed address | n/a: TCP proves the address | n/a | 3 × what came, `h3_datagram_out`: `h3_retry` |
| Connections from spoofed addresses | n/a | n/a | A quarter of the cap, at most 1,024, then a Retry, `h3_crowded`: `h3_retry` |
| Retry tokens forged, moved or old | n/a | n/a | `h3_token`: `h3_retry` |
| Small or unreadable first packets | n/a | n/a | `h3_datagram`: `short_initial`, `h3_failed_admission` |
| Connection IDs that collide in a table | n/a | n/a | `h3_odcid_key`: `odcid_keys` |
| Packets to a closed connection | n/a | n/a | The first, second, fourth, eighth one and so on is answered, `h3_packet`: `h3_limits` |

## Fairness and backpressure

| Protection | HTTP/1.1 | h2 | HTTP/3 |
|---|---|---|---|
| Bytes read from one connection in a turn | `max_read`, `advance`: `unread_rest` / none: an upload can delay the others | The same | 8 batches of 32 datagrams, `h3_ready`: **no test** |
| Bytes sent for one connection in a turn | `ROUNDS` in `advance` / one send a completion: `slow_handler` | `ROUNDS` / `H2_TURN` in `pump_h2`: `slow_handler`. `h2_pass`: `h2_blocked_output` on `serve`, **no test** on `serve_epoll` | 256 datagrams, `h3_flush`: **no test** |
| A publisher's `DRAINED` | One a turn, `advance`: `test-drain-turns` / one a completion, `sent` | n/a: HTTP/1.1 upgrades | n/a |
| Waits that end at once | All that are due, `expire` / 64 a pass, `TIMERS_A_PASS`: **no test** | The same | The same |
| `MORE` only as the client takes it | `answer`, `ROOM`: `contract` | An open window, `schedule`: `driver` | `h3_wants_more`: `contract` |

## Lifecycle

| Protection | HTTP/1.1 | h2 | HTTP/3 |
|---|---|---|---|
| `CLOSED` once for an exchange cut short | `abandon`, from `close_conn` in both: `closed_status` | `h2_abandon`: `closed_status`, `driver` | `h3_abandon`: `h3_wait`, `h3_drop`, `h3_stream_stall` |
| A stop closes what's idle and finishes the rest | `begin_stop` in both: `test-http.sh stop` | GOAWAY first: `test-http.sh stop` | `h3_stop`: `h3_lost_reset` |
| A stop ends within `grace_ms` | `stop_by` in both: `cut_notify` | The same | The same: `h3_wait` |
| A second loop on the thread starts clean | `budget_blocked` clears the charges: `worker_limits` | The same | `h3_end`: `serve_again` |
| Out of descriptors | The clients wait, and are taken as places free: `accept_from` / `accepted`: `test-http.sh emfile` | The same | n/a: no descriptor for a connection |
| Out of the ring's receive buffers | n/a / `rearm`: `ring_buffers` | The same | n/a: its own buffer |
| A full mailbox | `mail_send` returns `FULL`: `mail_codes` | The same | The same |

## Where a platform differs

| Path | Difference |
|---|---|
| `serve` with `ring_direct` | No low-water mark on a file's socket, so a file's wait can hold a full send buffer, uncharged. A connection shed by the budget gets an ordinary close, not a reset. No acknowledgements are sampled, so a reader slower than the socket's steps is closed at `write_ms` |
| macOS, both loops | No acknowledgements are sampled. No `SMALL_BUFFERS`, so under a budget autotuned receive buffers aren't bounded. No cgroup, and `resident` is 0, so the budget is `memory_budget`'s value alone. HTTP/3's freed memory stays with the process, and counts |
| Windows | As macOS for acknowledgements, buffers and the cgroup. One listener |
| `serve_epoll` | A file sent directly can outlive `write_ms` while its exchange waits, and a wait's event behind a file is lost. `serve` counts files in `c.queued` |

## Missing

Nothing known.

## Not verified

| What | Where | How |
|---|---|---|
| Every cell of `serve` over IOCP, HTTP/1.1 and h2c | Windows | Dispatch the CI workflow by hand: `gh workflow run ci.yml --ref BRANCH`. It runs `test/run_tests.py` and `scripts/test-http.sh` there |
| io_uring on x86-64, and real network cards | Linux x86-64 | `python3 test/run_tests.py -O 2`, and `LOOP=uring scripts/test-http.sh` |
