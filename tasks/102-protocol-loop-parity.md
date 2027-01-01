# 102: The same protections on every protocol and loop

Status: in-progress. Open: the acceptance criteria not ticked below. Lead 11 stays as it
is. The five cells of the matrix that say **no test** moved to
[task 105](105-faster-tests.md).

`Config.memory_budget` covered HTTP/1.1 and h2, but not HTTP/3. A client that asked for
large responses over QUIC and vanished held about 1.5 MB for 30 s, and about 740 such
connections held 1.1 GB. Several reviews had missed it, because each read the new code
alone and none asked whether every protection exists on every path. The gap is closed
([decision](../docs/decision-history.md#http3-shares-tcps-memory-budget-in-bytes)), but
nothing stops the next one.

This task has three parts, in this order:

1. Audit every protection on every protocol and loop, and fix the gaps that reproduce.
2. Add tests that run one contract through every protocol and loop, so a new path can't
   miss a protection without a failing test.
3. Research whether the code paths could be composed better, and unify only where that
   costs no meaningful instructions and weakens nothing.

A good answer to the third part may be that most of it stays apart, with the reasons
written down.

Line numbers here are those of commit `576e3267`. Names outlast them.

## What other tasks own

Read these first. Record a finding that belongs to one of them there, and link to it.

| Task | It owns | This task adds |
|---|---|---|
| 099 | Speed since v0.8.8, a duplication read of the loops, a whole-server security review | The comparison between paths. If both are open, do the loop simplification once, here or there, and say so in both |
| 084 | What each protocol checks in a request (authority, `max_fields`, method length, 100 Continue on HTTP/3) | Nothing on those: link to it from the matrix |
| 081 | The resilience attacks, the budget's design, its clean Windows and macOS runs | Cells for what the budget doesn't charge |
| 095 | Write progress | Its equivalent on h2 and HTTP/3, and on loops that don't sample |
| 063, 065 | Drain credits; the worker floor and timers | Cells only |
| 062 | io_uring's request cost and gcc's inlining | The constraint it found: see [Bars](#bars) |
| 067, 073, 078 | HTTP/3 as built and tuned, send records, migration | Cells only |
| 079, 082 | Memory per connection, the read buffer | Cells for a bound that is missing, not for one that is large |

## 1. Audit

Fill one matrix. The rows are the protections below. The columns are HTTP/1.1, h2c, h2
over TLS and HTTP/3, each on:

- `serve` on native io_uring, with and without `ring_direct`;
- `serve` on the emulated ring, over epoll and over kqueue;
- `serve` on Windows, over IOCP;
- `serve_epoll` on Linux and on macOS.

HTTP/1.1 over TLS is a column too where TLS changes the path, as it does for closes and
buffering. Windows has no TLS, HTTP/3 or `serve_epoll`, and takes one listener.

Each cell is one of:

- **covered**: the function that enforces it, and the test that fails without it;
- **missing**: a reproduction, then the fix's commit;
- **not applicable**: the reason, in a few words;
- **unverified**: the platform it needs, where it couldn't be run.

A test counts only if it fails with the protection removed. Check that by removing it,
because a test's name doesn't prove what it covers. A gap counts only once it reproduces
through the ordinary API with a real client, not from reading. Record what it costs the
server (bytes, seconds, descriptors) and what it costs the client.

Put the finished matrix in `docs/architecture.md`, or in a file it links to, so that a
change to a protection updates it.

### Rows, and what the code has today

This comes from reading the code. The tests are the ones whose subject matches; whether
each proves its cell is part of the audit.

| Protection | HTTP/1.1 and h2 | HTTP/3 | Tests |
|---|---|---|---|
| Memory budget | `charge_blocked` in `budget.goose`, 3 MiB a blocked connection, called by `watch` (`epoll.goose`) and `queue` (`uring.goose`); `charge_held`, the bytes h2 holds for windows and of uploads, called by `room_for` in both | Bytes counted: `h3_fixed`, `h3_holding`, `h3_make_room` | `budget_shed`, `memory_budget`, `unsent_mark`, `h3_budget`, `budget_both`, `send_caps`, `h2_held_budget`, `h2_upload_budget`, `h2_blocked_output` |
| Gather pool | A budget of promised bytes for each worker | The same pool | `gather_pool`, `gather_budget` |
| Output queue | `Config.max_queued` on the ring; the write buffer's limit on epoll | `H3_QUEUED`, `H3_QUEUE_MAX`, `H3_SEND_AHEAD` | `paused_readers`, `h2_paused_output`, `send_stall` |
| Receive windows | `h2_stream_window`, `h2_conn_window`, `give_back` | `h3_consumed`, `H3_STREAM_WINDOW`, `H3_CONN_WINDOW` | `window_credit`, `window_growth`; none found for h2 |
| Head, body and idle deadlines | `busy_ms`, `idle`, `quiet_since`; `h2_waits`, `h2_moves` | `H3_IDLE_MS`, a constant, not `Config` | `h2_stream_idle`, `h2_moves`, `h3_stream_idle`, `h3_wait_idle` |
| Write progress | `sampled`, `acked_step`, 16 KiB each `write_ms`, on Linux; `h2_stalled` for an h2 stream | `h3_sweep` for a stream; `h3_paced`, `H3_STALL_MS`, read under a budget | `write_progress`, `acked_step`, `slow_readers`, `h2_stream_stall`, `h2_unread_credit`, `h3_stream_stall` |
| Handshake deadline | The sweep, with no 408 before `tls_ready` | `H3_PROVE_MS` | `handshake_idle`, `h3_failed_admission` |
| Connection cap | `max_conns`; the quietest gives way (`roomy`, `quiet_at`, `give_way`) | `h3max_conns` in `h3_accept`; see lead 4 | `scripts/test-http.sh`'s `many` |
| Stream cap | `h2_max_streams`, 128, up to `H2_STREAM_CAP` | `H3_STREAMS`, `H3_UNI_STREAMS` | none found by name |
| Control and reset floods | `H2_CONTROL_BURST`, `H2_RESET_BURST`, `H2_CONTINUATION_CAP` | `H3_RESET_MS` | `h2_continuation_cap`, `h3_floods`, `h3_resets` |
| Amplification and spoofing | Not applicable: TCP proves the address | 3 times what came, `h3_crowded`, `h3_retry` | `h3_retry`, `short_initial` |
| Backpressure to handlers | `h2_offers_more`; the loops' MORE rule for HTTP/1.1; `drop_input` | `h3_wants_more`; `drop_input` stops the client at once; `BODY` of at most `H3_BODY_MAX` | `stream`, `h2_paused_output`, `drop_input`, `h3_drop`, `h3_pieces` |
| A turn's share of the loop | `max_read` on epoll, no limit on the ring; `TIMERS_A_PASS` on the ring, all due timers on epoll | `H3_BATCH` datagrams, a bounded number of batches | none found |
| CLOSED exactly once | `close_conn`, `h2_abandon` | `h3_abandon`, `h3_kill` | `closed_status`, `waits_closed` |
| Graceful stop | `begin_stop` | `h3_stop`, `h3_end` | `stop_first`, `cgroup_and_stops`, `h3_stops` |
| A second serve on the same thread | `budget_blocked` resets TCP's charges | `h3_end` clears `h3fds`, so `h3_listen` sets up again | `serve_again` |
| Resource exhaustion | Descriptors, connection slots, mailboxes, provided buffers | Descriptors, send records, slots | `sys_errors`, `ring_buffers`, `open_files` |

Add a row for any other limit in `Config` or named as a constant in `http.goose`,
`h2.goose`, `h3.goose`, `epoll.goose`, `uring.goose` or `budget.goose`. For each buffer
that grows with what a client sends or fails to read, find its bound and what charges it.
That question would have found the original gap.

### Known differences

These are documented. Put them in cells, and reopen one only with new evidence.

- HTTP/3 uses its own idle and handshake constants, not `Config`'s.
- `Config.max_requests` limits HTTP/1.x only (`docs/api.md`).
- On `serve_epoll`, a response sent directly from a file can outlive `write_ms` while its
  exchange waits, and a wait's event behind a file is lost. The ring counts files in
  `queued`.
- `ring_direct`, macOS and Windows don't sample acknowledgements. With `ring_direct`
  there is no low-water mark either, and a shed connection gets an ordinary close.
- `NET_SMALL_BUFFERS` is applied in `shim/net.c` only, and `cgroup_limit` and `resident`
  work on Linux only.

### Leads

All have been tried. **Open: 11 and 14.** 14 matters most. The
numbers of leads 2, 5, 8, 10, 11 and 14 are from Linux on arm64 in Docker, one worker,
h2c.

1. **h2 responses that the client's window holds aren't charged to the budget.** Reproduced
   and fixed 2026-12-30: the bytes held are charged, and room is made before more is stored
   ([decision](../docs/decision-history.md#what-h2-holds-for-a-window-is-charged-in-bytes)).
   With shares of 12 MiB, clients that asked for 128 MiB each took the process of
   `test/h2/h2_held_budget` to 1,642 MiB at `56ecf251`, and none was reset. With the fix all
   were, and the test, extended since, peaks at 150 to 157 MiB (Linux on arm64). HttpArena's
   `window-stall` with 8,000 connections of 64 streams, each asking for `/json/50`, got
   the benchmark server killed at 4 GiB on both loops. With the fix it lived, at 3.3 GiB,
   and answered 8 of 9 probes or more (2 workers, Docker). An h2 request that fits its
   windows costs 2% more CPU there on `serve_epoll`, and 3 to 5% on `serve`. Lead 9's fix
   adds nothing on `serve_epoll` and 2 to 4% on `serve`. HTTP/1.1 stays within the runs'
   spread. Builds that differ only in code they don't run differ by up to 4%, so count the
   instructions on Linux outside Docker (`bench/count.sh`).
   Two limits stay:
   up to 3 MiB of TCP's charges may exceed the share beside HTTP/3's own buffers, the floor
   that was there before, and credit that comes in the same read as a new request is
   applied after that request is admitted, so a connection that holds nearly the whole
   share can be reset although it was about to drain. The lead was: `queue`
   (`h2.goose:773`) copies what the windows don't allow into `st.out`. The loops charge
   only output the socket didn't take. A client that keeps its window at 0 and asks for
   large whole responses on 128 streams would make the worker hold them all, uncharged,
   until `h2_stalled` (`h2.goose:324`) finds them held for `write_ms`. Resets go out 8 a
   sweep, so the last wait longer. This is the closest match to the HTTP/3 gap, whose
   comparable bytes are now counted. Measure the resident size with many connections.
2. **h2 uploads hold bytes that nothing counts.** Reproduced and fixed 2026-12-31: what a
   body holds, gathered or while its handler waits, is charged before it's stored, and
   released with it
   ([decision](../docs/decision-history.md#what-h2-holds-for-a-window-is-charged-in-bytes)).
   The connection's credit goes back as bytes come, on purpose, so the streams' windows
   alone bound what's held. Before, with a budget of 64 MiB and a share of some 46 MiB,
   `serve_epoll` and `serve` alike held, with none of it charged:

   | Uploads | Held | Process grew by |
   |---|---|---|
   | 1 connection, 128 to handlers that wait | 8,388,480 bytes | 9 MiB |
   | 32 such connections, `max_waiting` 4096 | 256 MiB | 262 MiB |
   | 64 connections, 128 bodies each being gathered, no waits | 64 MiB | 68 to 70 MiB |

   Now the last two stay at 48 to 51 MiB. HTTP/3 already counted its own: 32 connections
   that sent 65 MB had 20 of them ended. The copied head and trailers of a request aren't
   counted. `test/h2/h2_upload_budget` has one connection's bodies, another's that take
   its place, and a piece that doesn't fit, after which the next connection may have the
   whole share. Charging a small POST cost nothing that could be told from the noise, 4%,
   so count it with `bench/count.sh`. `body` is an `inline fn`, since without that gcc moved
   `advance` and `time_h2` out of both loops' own functions.
3. **A slow h2 reader has no minimum rate.** Decided 2026-12-30: it stays so. A rate for
   each stream multiplies what a client needs by its streams, one for the connection lets
   a busy stream hide the paused ones, and neither bounds what is stored at once. Lead 1's
   charge bounds that, and under pressure the client that has held longest goes. The lead
   was: any DATA frame clears `stalled_at`
   (`data_frames`, `h2.goose:729`, and `schedule`), so a client that opens its window a
   byte at a time keeps the response. `test/h2/h2_stream_stall` keeps such a client on
   purpose, so this is a decision to revisit, not only a bug. HTTP/1.1 on Linux needs
   16 KiB each `write_ms`. HTTP/3 is as h2: a byte of a response acknowledged keeps its
   stream (`h3_sweep`), which `test/h3/h3_stream_stall` keeps on purpose too, and
   restarts the connection's idle period (`moved_at` in `on_ack`).
4. **An idle QUIC connection doesn't give way at the cap.** Reproduced and fixed 2026-12-31
   ([decision](../docs/decision-history.md#at-max_conns-idle-connections-give-way-to-waiting-clients)),
   with `test/h3/h3_give_way`. `h3_accept` and `h3_retry` refused in silence at
   `h3max_conns`, where TCP closes its quietest connection. With `max_conns` 2
   and two clients silent after one answer, a third waited 30.2 s on `serve_epoll` and on
   `serve`. Over TCP it was served in 1 or 2 ms. PINGs every 10 s didn't keep a place, and
   a small request every 25 s did for the 80 s of the run. Such a request is about 47
   bytes of UDP payload, so about 19 a second would hold 558 places (both computed).
   A budget lowers the cap. Measured on Linux on arm64, where it depends on what the
   process holds as it starts:

   | `memory_budget` | 1 worker | 2 workers | 4 workers |
   |---|---|---|---|
   | 32 MiB | 176 | 101 | - |
   | 64 MiB | 558 | 279 | 133 |
   | 128 MiB | 1,270 | - | - |
   | 256 MiB | - | - | 673 |
5. **WINDOW_UPDATE spends no control budget.** Settled 2026-12-31: it stays so, and the
   comment on `H2_CONTROL_BURST` is corrected. One costs the server 32 to 37 ns, or 102 to
   108 with 128 streams open. A PING within the budget costs 79 to 90, in smaller batches,
   and a request for 2 bytes about 600, which nothing limits: 2.5 to 8 ns a byte sent
   against 22 to 24. `nghttp -a -w 14 -W 16` sent 149 to 317 of them in task 014.01,
   "Flood budgets", so charging each would end real connections.
6. **epoll's sweep lacks a test the ring's has.** Refuted 2026-12-31: on `serve_epoll` a
   connection that waits is always `OPEN`, and a comment in `sweep` says why. `answer` ends
   a wait before it closes (`fail`, `call`), `bye` gets none that waits, and a
   `close_notify` closes at once. The ring's `notify` is what closes one that waits. An
   assertion after every turn didn't fail in 17 tests, 9 of which had waits on
   `serve_epoll`.
7. **TLS output that no plaintext caused, on the ring.** Reproduced and fixed 2026-12-31,
   for libssl's server only, which a program gets with `GOOSE_TLS_SERVER=openssl` as
   goose-tls is first built. It answers each KeyUpdate that asks for one, and `received`
   sent the answers without a look at `blocked`. One client that sent them and read
   nothing took the process from 8 to 75 MiB in 30 s, and `write_ms` didn't end it: the
   socket went on taking about 45 KB a second, which restarts it. While a body is dropped
   (`drop_input`) it was the same, since `max_drain` counts plaintext, and those records
   have none. Now the ring stops reading at `max_queued`, and past it counts the answers of
   a connection that drops a body toward `max_drain`. `serve_epoll` was bounded already,
   as it stops reading while a send would block. goose-tls's own server ends the
   connection after 32 updates in a row.
   `test/tls/key_updates` runs this over HTTP/1.1, h2, a wait, an upgraded connection and a
   dropped body, and then has each served again. The default build ends such a client, so
   only a run with libssl's server shows the fix: there `serve` and the emulated ring gave
   more than 1 MB in all five cases without it, and at most 0.4 MB with it. For that run,
   set `GOOSE_TLS_SERVER=openssl` and a `GOOSE_HOME` of its own, since a configured build
   keeps its server. It costs a TLS request nothing measurable.
8. **Input that nothing counts.** Settled 2026-12-31: both stay, as they cost CPU only. A
   stream past h2's limit gets REFUSED_STREAM for 255 to 365 ns, less than a small
   request. A ring connection that is CLOSING drops input for 0.23 ns a byte at full
   speed, where an ordinary upload costs 0.35. It goes on while the client takes the
   response: at 50 MB/s for 45 to 75 s that took 1 to 4% of a core. `serve_epoll` doesn't
   read then.
9. **h2 responses that the windows allow can pass 3 MiB on one blocked connection.**
   Reproduced and fixed 2026-12-30: new streams and bodies wait while the write buffer is
   full, and answers at `WAKE` past 1 MiB are charged in bytes
   ([decision](../docs/decision-history.md#what-h2-holds-for-a-window-is-charged-in-bytes)).
   `test/h2/h2_blocked_output` asks for 80 responses of 1 MiB with its windows open and
   doesn't read. Before, `serve_epoll` wrote all 80 MiB at `HEADERS`, `END`, the end of a
   gathered body and `WAKE`, and `serve`, on io_uring and emulated, at all but `HEADERS`,
   charged 3 MiB, over h2c and TLS. The process grew by 160 to 170 MiB (Linux on arm64).
   Now 1 or 2 MiB are written, and at `WAKE` 80 MiB, charged 83. `MORE` and pipelined
   HTTP/1.1 stopped after 1 to 3 MiB before. What stays: one response larger than 3 MiB is
   undercounted on both protocols, and response headers and trailers, whose size the
   program sets, aren't counted at all.
10. **Window credit isn't seen while the socket is blocked.** Reproduced and fixed
    2026-12-31: the time a connection's output waits doesn't count toward `write_ms` for
    its held streams
    ([decision](../docs/decision-history.md#an-h2-stream-that-flow-control-holds-for-write_ms-is-reset)).
    A client gave stream B credit at once and read stream A steadily. `serve_epoll` reset
    B at every speed tried, 1 to 400 MB/s, once A had lasted past `write_ms`. `serve` did
    so only where a sweep came in the pass that drained the sends: 1 of 120 on io_uring
    and 9 of 120 on the emulated ring. With a browser's windows and the default
    `write_ms`, one of 8 runs on `serve_epoll` lost a stream, at 200 KB/s.
    `test/h2/h2_unread_credit` runs this over h2c and TLS. Accepted, as in lead 3: a
    client whose output waits at every sweep keeps the streams it holds. That's likelier
    on the emulated ring, whose sweeps come with its sends: beside downloads of 1 MB, 100
    ms apart, a held stream stayed for all of 30 s there, and was reset in 3 to 4 s on the
    other two, with a `write_ms` of 2 s. A sweep that finds
    the socket blocked counts the whole second before it as blocked, so short blocks at
    the right times prolong a hold too (read, not reproduced). `serve` can still lose the
    race where a stream was held for nearly `write_ms` before the socket blocked, or with
    a `write_ms` near the sweep's second.
11. **New answers take the connection's window before stored ones.** Confirmed 2026-12-31,
    but not as suspected; left as it is, as it harms only the connection whose client
    causes it, and what was tried made other cases worse. The write buffer isn't the cause: both loops answer all
    the input they hold and then run `schedule` before they read more, and a stored answer
    beside 100 to 120 requests was whole within 2.5 s. The connection's window is: a
    request in the same read as the connection's WINDOW_UPDATE is answered from `queue`
    and takes the credit before `schedule` runs. With a window of 64 KiB, 32 answers of 4
    KB always outstanding and all credit given back at once, a large answer got 0.17 MB in
    6 s while some 14,000 small ones went out. With 100 outstanding and a `write_ms` of 1
    s, 18 to 20 small ones were reset; at the default, none in 30 s. h2load with that
    window had 60,200 of 60,200 answered. It harms only that connection.

    Running `schedule` as a WINDOW_UPDATE reopens the connection's window helped, and isn't
    enough:

    - With 100 answers of 16 KB and a `write_ms` of 1 s, `serve_epoll` then reset 40, where
      today it resets none.
    - `schedule` takes `h.turn` against a list from which `local_end` removes streams, so a
      stream that ends moves the turn past another. A first try at mending that made
      `serve_epoll` worse.
    - Where both windows are spent, and one read brings the connection's WINDOW_UPDATE, the
      stream's and new HEADERS, an early `schedule` finds the stream still held.
    - Leaving `h2_answer` early instead costs a send for each WINDOW_UPDATE of 1 byte: 4.5
      µs on `serve_epoll`, against 0.3 for `schedule` in place and 0.04 now.
12. **`head_first` gives a small HTTP/1.1 body more time.** Confirmed 2026-12-31, and
    documented (`docs/api.md`); it stays so. Without the option such a body shares the
    head's `request_ms` in total. With it, it has `body_ms` between its pieces, as a longer
    one does (`busy_ms`). With both at 1 s and a byte of a 9-byte body every 700 ms, the
    client got 408 after 1.4 s without it, and 200 after 6.3 s with it, on both loops and
    the emulated ring, on Linux and macOS.
13. **A full ring worker with `max_trusted` wakes every 10 ms.** Closed 2026-12-31: not in a
    steady state. `max_trusted` is below `max_conns`, so there's always a guest, and once
    it may give way the ring sleeps as `serve_epoll` does: 1 wake a second on both, with
    the guest silent, stopped in a head, answered, or waiting. The ring wakes up to 100
    times a second only until a new guest that began a request has had 500 ms
    (`GUEST_MS`). On `serve_epoll` it's the same for a guest that begins at once, 90 a
    second to 92, and 2 to 85 for one that begins 80 ms later. That's some 30 to 50 wakes
    for each such guest. epoll's rule isn't open to the ring, which cancels its accepts at
    the cap and so can't tell whether a client waits.
14. **Neither loop reads a connection while its output is pending.** Reproduced and fixed
    2026-12-31 ([decision](../docs/decision-history.md#an-h2-connection-is-read-between-parts-of-a-long-response)).
    Beside a response through `MORE` with its window wide open, a request for 2 bytes had
    no answer in 12 s at 2 and at 50 MB/s, and after RST_STREAM 300 MB more came. Now both
    come within about 1.5 to 3.5 MB, on every loop, over h2c and TLS
    (`test/h2/h2_read_turn`). The work on it found two more, fixed with it: a handler
    that writes slower than its client reads kept the worker (`test/server/slow_handler`),
    and `serve` could cut the end of a response to an h2c client that had shut its side
    (`test/h2/h2_half_close`).

    Left as it is: a client that writes a large upload before it reads can still stop both
    sides. Its cost, on arm64 in Docker, one worker: none on `serve_epoll`, on HTTP/1.1,
    or for POSTs, within 2.6% over h2 with TLS, and 3 to 5% for h2c GETs on `serve`, all of
    it from gcc no longer inlining `spin`. The seams didn't change that.
15. **`max_queued: 0` stalls every connection on `serve`** after its first answer.
    Reproduced and fixed 2026-12-31: `serve` refuses a value below 1 with `EINVAL`
    (`test/http/max_queued`). It was over plain HTTP/1.1: a second request got nothing in 2 s.
    `blocked` is then true with nothing queued, so no send completes to end the stall.
16. **Fixed: an HTTP/3 request's head had no deadline.** Found by the audit and reproduced
    2026-12-31. Any new byte on a request's stream set `moved_at` in `h3_frames`, for the
    whole connection. A client that announced a HEADERS frame of 1,000 bytes and sent a
    byte of it every 10 s kept its connection for the 100 s of the run, on both loops.
    HTTP/1.1 answers it 408 after `request_ms`, and h2 closes it at `idle_ms`. Now h2's
    rule holds: a HEADERS frame moves the connection once it's whole, a body as its bytes
    come, and a frame's type and length or an unknown frame never. `h3_request_in` leaves
    a bool on the stream, `in_body`, which says what the next bytes are, and `h3_frames`
    reads it. The same client is closed after 30 s, on both loops. A busy stream beside it
    keeps the connection, as on h2. `h3_head_idle` tests it.

**CPU time of the fixes for leads 2, 7 and 10**, a request, against `18ae38fe` (Docker,
arm64, one worker, medians of 7): HTTP/1.1 and h2 GETs didn't change on `serve` or
`serve_epoll`, within -1.2 and +1.1%. An h2 POST of 500 bytes costs 1.6% more on `serve`
and 3.3% on `serve_epoll`, which now count its body. Over TLS (medians of 5)
the most was 1.2% more, for the same POST on `serve`. Lead 16's fix wasn't measured, as
the load client has no HTTP/3: it adds a byte to each stream and a test to each frame.

**What the budget cost on x86-64.** Counted 2026-12-31 with `perf stat` on a Ryzen 7 5800X3D
under WSL2 (gcc 15.2, one worker, a fixed number of requests from `h2load`, medians of 3).
Before is `56ecf251`, the commit before lead 1's fix, budget is `6d690238`, and fixed is
that with the change below. User instructions a request:

| Workload | `serve`: before | budget | fixed | `serve_epoll`: before | budget | fixed |
|---|---|---|---|---|---|---|
| HTTP/1.1, 16 pipelined | 871 | 883 | 866 | 816 | 819 | 819 |
| HTTP/1.1 keep-alive | 1,863 | 2,232 | 1,953 | 1,671 | 1,718 | 1,721 |
| h2c GET, plain text | 2,263 | 2,631 | 2,198 | 2,250 | 2,543 | 2,166 |
| h2c GET, JSON | 2,453 | 2,820 | 2,388 | 2,439 | 2,730 | 2,355 |
| h2c POST, 500 bytes | 4,720 | 5,396 | 4,726 | 4,390 | 4,883 | 4,363 |
| HTTP/3 GET | 8,793 | 8,809 | 8,807 | 8,821 | 8,810 | 8,820 |
| HTTP/3 POST, 500 bytes | 18,232 | 18,298 | 18,289 | 18,214 | 18,238 | 18,326 |

Runs of one build differed by at most 1.0% on h2 POST, 1.2% on HTTP/3, and 0.1% on the
rest. The budget cost h2c 11 to 16%, in cycles 3 to 9%, and HTTP/1.1 keep-alive on `serve`
20%, in cycles 1%, since the kernel does most of the work there.

- **On h2 the cost was arguments, not the budget's own work.** `h2_answer` calls the
  loop's `room_for`, which can close other connections and so captures the loop's state.
  Goose passes what a nested function captures as arguments, through every function that
  may reach it: `queue` went from 12 to 41 or 46, `field_block` from 29 to 53 or 58. With a
  `room_for` that captures nothing, GETs cost 2 to 3% less than before, and POSTs 4 to 5%
  more.
- **gcc inlined much the same functions.** Forcing `remote_end`, `feed` and `received`
  inline in the generated C moved h2 by at most 1.1 points. clang 21 had the cost too: 9%
  on GETs and 8% on POSTs.
- **The change** makes the functions every request goes through `inline fn`s, so the
  arguments aren't passed. Goose ignores `inline` on a function that calls another with a
  function value, such as the handler or a block. So those calls, in `field_block` and
  `frame`, moved to functions of their own. It changes no protection.
- **HTTP/1.1 keep-alive on `serve`** had `feed` and `received` moved out of line. As
  `inline fn`s they give back 279 of the 369 instructions. Most of the 90 left came with
  lead 1's fix, which added 94. Their lines weren't traced.
- **It costs code size.** The plain server's text grew from 911 to 1,078 kB.

**HttpArena's resilience suite** on the same machine, with WSL2 limited to 12 GB: all 43
attacks, one at a time and each in a fresh 4 GiB container on 2 CPUs, once for `56ecf251`
and once with the change above. Up to 32,768 connections. `window-stall` ran with
`RES_STALL_COUNT=50`, because at its default it asks for `/json/5000`, which the entry
answers 400, so it holds nothing.

- `56ecf251` survived 42. `window-stall` got it killed at 4,096 MiB.
- With the change, the server survived all 43. `window-stall` peaked at 3,874 MiB, and the
  server answered 42 of 43 liveness checks.
- No other attack took either version past 2,044 MiB. Each recovered within 0.3 s.
- `fd-exhaustion` left 2 of 8 liveness checks answered on both.
- `dheat` offers only TLS 1.2 with finite-field DHE. Both refused every handshake.

| Attack | `56ecf251`, peak MiB | With the change, peak MiB |
|---|---|---|
| `window-stall` | 4,096, killed | 3,874 |
| `slow-read` | 2,031 | 2,044 |
| `pipelining-flood` | 1,946 | 1,968 |
| `json-bignum` | 1,867 | 1,871 |
| `large-upload` | 981 | 1,295 |
| `redos-headers` | 451 | 591 |
| `ws-pong-flood` | 100 | 155 |
| `huge-chunk` | 215 | 156 |
| `rapid-reset` | 115 | 63 |

The last five rows moved the most, both ways. They are single runs, and their spread wasn't
measured, so they don't show whether the change or the budget moved them.

Earlier runs without the change, at `6d690238`, agree on `window-stall`: two runs of
`56ecf251` were killed at 4,096 MiB, and two with the budget survived at 3,886 and 3,804.

**A 1 GB upload** to waddle on one io_uring worker in a 1 GiB cgroup, medians of 5: 1,277
MB/s at `b2bffb0` and 1,241 at `e11fded` nearby, with ranges that overlap, and 47.0 MB/s for
both at 80 ms.

## 2. Contract tests

Build one table of cases that runs the same behavior through every protocol and loop. A
case says what the client does and what must hold, such as "a client that stops reading is
closed or its stream reset within this time, and the worker's memory stays under this". A
driver for each protocol supplies the client's part: connect, ask, stop reading, read
slowly, upload slowly, vanish, reset.

- Start from what exists. `h2_stream_stall` and `h2_paused_output` already run one
  behavior on both loops over h2c and TLS. `test/check.goose` and `test/h3client.goose`
  hold the shared helpers.
- List every combination in one place. One that doesn't apply says why there, so that
  leaving out a new protocol or loop fails the test rather than passing silently.
- Test outcomes that a client or the handler can see: closed, reset, refused, CLOSED once
  with its status, bytes held. Don't require the same mechanism: h2 resets a stream where
  HTTP/1.1 closes a connection.
- Prove which loop ran. `require_ring` does it for native io_uring, and `emulate_ring`
  chooses the emulation.
- Watch the running time. The deadlines need short `Config` values, but
  HTTP/3's are constants. See how `h3_stream_idle` and `handshake_idle` get past them.

Decide with evidence whether one table works. If the drivers come out larger than the
tests they replace, keep separate tests, and keep the list of combinations as the check
that none is missing.

**Done 2026-12-31: one table works.** `test/server/contract` runs 12 behaviors on 5
protocols and 3 loops, 150 combinations of protocol, loop and case that apply and 30 that
don't, at once, in 6.7 s. The shared outcome is small: what the client was told, whether it
was closed, `CLOSED` with its status and count, and that it came near its limit. The part
that differs is what a client sends, and the test holds all of it in some 620 lines, where
`h2_stream_stall` and `h2_paused_output` take 690 for h2 on two loops. It replaces no
test: those check what one protocol does in more detail, such as which stream is reset.
Faults put back in each protocol and loop changed its output, and so did leaving out a
protocol or a loop. HTTP/3's 30 s passes because the handler, on the worker's thread, sets
its connections' clocks back. A protocol or loop the library gains must be added to the
table by hand.

## 3. Composition

Find each policy that is written more than once, and decide whether the copies are
accidental or reflect a real difference. Write the decision down either way.

A pattern that already works here is a plain function over a small state, which each loop
calls with its own numbers and which is resolved at compile time: `busy_ms`, `idle`,
`owes_408`, `sampled`, `acked_step`, `notifies`, `roomy`, `spared`, `quiet_since`,
`h2_moves`, `h2_queued`, `h2_stalled`, `h2_waits` and `charge_blocked`. `answer` and
`h2_answer` serve both loops already. The first question is how far that pattern extends:
policy as functions, with each loop supplying only its I/O.

### Candidates

| Seam | Where it repeats |
|---|---|
| Connection lifecycle | `quiet_at`, `give_way`, `acked`, `stalls`, `sweep`, `begin_stop`, `delivered` and `timed_out` in both loops |
| Deadlines | `wait` and `time_h2` in `epoll.goose`, `touch` in `uring.goose` |
| Shedding | The `h3_over` and `charge_stillest` block: `epoll.goose:1063`, `uring.goose:1266`. Both close at once for HTTP/3's sake. `shed_for` on the ring closes at the end of the pass |
| Teardown | The end of `ring_loop` repeats part of `close_conn` |
| Exchange, h2 and HTTP/3 | `h2_abandon` and `h3_abandon`; `owe_answer` and `h3_owe_answer`; `refuse_stream` and `h3_refuse`; `emit` and `h3_emit`; `call` and `h3_call`; `body` and `h3_body`; `kept_request` and `h3_kept_request` |
| Request and response heads | `field_block` and `h3_field_section`; `h2_head_block` and `h3_head_block` |
| MORE | `h2_offers_more` and `h3_wants_more` |
| Optional modules | `NoTls` (`epoll.goose:75`) stubs every `tls_*` and `h3_*` hook, `TlsServerOf` (`tls.goose:291`) stubs the `h3_*` ones again, and `H3Pair` (`h3.goose:4233`) forwards every `tls_*`. A new hook is written in three places |
| Shims | `net_open_listener`, `net_open_udp`, `net_udp_buffers`, the shared listeners, name lookup and `net_file_*` in `shim/net.c`, `shim/kqueue.c` and `shim/net_win.c` |

Look beyond the table too. For example, could one description of "what this connection
owes and since when" feed the deadlines, the shedding and the give-way choice on all
three protocols? See how other servers divide this, and note the source and version of
anything that informs a decision.

### Decided

Five of the six proposed seams are unified, a commit each, on 2026-12-31
([decision](../docs/decision-history.md#both-loops-share-five-policies-and-keep-their-own-io),
with the numbers and the comparison with the original): write progress, stalled h2
streams, `fit_h3`, teardown on the ring, and `holds_body`. The sixth, `net_udp_buffers`,
stays apart. A reviewer that hadn't written them kept three as they were. It found that
the ring's end must not go through `ring_close`, and that a test masked `h2_stalled`'s new
mark. Both are changed.

Left apart, with the reason:

- **Admission** (`quiet_at`, `guest_at`, `take_turns`, `give_way`): the scans need most of a
  loop's state, or a callback. `roomy`, `spared` and `guest_since` already share the order.
- **Mail and timers** (`delivered`, `timed_out`), **deadlines** (`wait`, `time_h2`,
  `touch`) and **stop** (`begin_stop`): what is left in each loop is its own I/O. The policy
  is in `retire`, `waits_for`, `busy_ms`, `h2_moves` and `owes_408`.
- **Exchanges of h2 and HTTP/3** (`abandon`, `owe_answer`, `refuse`, `emit`, `body`,
  `kept_request`): window credit, retransmission and who owns the bytes differ. The part
  that is the same protects nothing by itself.
- **Request and response heads:** the decoders' states and the scope of an error differ.
  The rules are shared (`h2_name_ok`, `h2_value_ok`, `h2_request_ok`). Task 084 owns Expect.
- **MORE:** the common part can't say whether a stream may have it.
- **Optional modules:** a hook that is missing in one place mostly fails to compile, and a
  table at run time would cost every program.
- **The other shims:** what looks alike differs in errors, clocks and handles.
- **One record of what a connection owes, for every protocol:** TCP's deadlines and QUIC's
  acknowledgement, congestion and pacing clocks measure different things. One record would
  hide which protection each enforces.

### Real differences

Don't unify across these without a new argument:

- epoll reads and writes until `EAGAIN` (`advance`). The ring submits and completes
  (`received`, `sent`, `pump`, `rearm`).
- A socket holds h2's output. HTTP/3 keeps each stream's bytes until they are
  acknowledged, and may send them again.
- epoll holds unsent bytes in `c.out`. The ring counts `queued`, with sends in flight that
  a close must outlive.
- epoll leaves connections in the backlog at the cap. The ring holds accepted ones.

### Rules for a seam

- It removes a place where a protection can be forgotten. Fewer lines alone isn't a
  reason.
- It needs no flag or callback for one caller, and no larger shared struct on the request
  path. If it needs either, leave the copies apart.
- Goose can't store function values and has no `noinline`, so a shared function is
  specialized or inlined where it is called. Check what the compiler made of it.
- **Compare it with the original at the end**, each seam alone and all of them together,
  against the commit before the first. Keep one only if a fix to one loop now reaches the
  other, and the result is easier to follow. Revert it if the lines only moved, if a reader
  has to look in more places, or if the shared function takes parameters or branches that
  one caller alone needs: that's the wrong abstraction. Record the lines before and after,
  and have a reviewer who didn't write it look for overengineering.
- The copies behave the same first. Where they differ, the audit decides which is right,
  in its own commit, before the merge.

## Bars

**Security comes first.** A merge never weakens a protection on any path. The contract
tests for the paths a seam touches exist and pass before it is changed.

**Speed.** Measure user instructions and cycles for each request before and after, for
each protocol and loop a change touches, by the method in `agents/benchmarks.md`.

- For HTTP/1.1 and h2c on epoll, `bench/gate.sh BASE HEAD` fails past 1%, and a commit
  compared with itself differs by at most 0.02%. It covers neither the ring, TLS nor
  HTTP/3.
- For those, use `bench/count.sh` where perf has a counter, or cachegrind or callgrind as
  `docs/development.md` and `docs/known-issues.md` describe. If a path can't be measured,
  don't unify it.
- Proposed limits, since the repository states only the gate's 1%: a seam may add at most
  0.1% on HTTP/1.1 and 0.5% on h2 and HTTP/3, and the sum of all seams stays within them
  too. A refactor has no benefit to a request that would pay for more. Measure each
  method's own noise first, and raise a limit that is below it.
- A security fix reports its cost separately. Past 1%, record why it is worth it.
- Small layout changes alter gcc's inlining. Sharing one `advance` between both drivers
  cost HTTP/1.1 about 170 instructions, and one call of `go` from the sweep about 250
  (comments in `epoll.goose`). Compare the generated code with `bench/codegen.sh`, and
  see task 062.

**Pay for what you use.** A program without TLS or HTTP/3 pays for neither, in
instructions or in size. Record the code size and compile time of a plain, a TLS and an
HTTP/3 build before the first change and after the last.

## Order

1. Record the baseline: tests, instructions, code size and compile time.
2. Fill the matrix. Try the leads, then every empty cell.
3. Fix each gap that reproduced, one small commit each, with a test that fails without
   the fix. Update the matrix in the same commit.
4. Add the contract tests.
5. Write the composition decisions, including what stays apart, before changing any code
   for them.
6. Unify one seam at a time. Each is its own commit, measured and easy to revert. Revert
   one that misses a limit, and record its numbers.

Steps 1 to 4 are worth shipping without the rest.

## Where it can be checked

| Platform | What it can verify |
|---|---|
| macOS arm64 | `serve` on the emulated ring over kqueue, `serve_epoll` over kqueue, TLS and HTTP/3. `/usr/bin/time -l` counts instructions, with the kernel's in them |
| Linux arm64 in a container | Native io_uring with `--security-opt seccomp=unconfined`, else the emulation; `serve_epoll`; TLS and HTTP/3; callgrind and cachegrind. Docker Desktop's VM has no instruction counter for perf |
| Linux x86-64 | perf counts, real NICs, h2spec without emulation. CI's Linux runner has io_uring |
| Windows | IOCP. MinGW can check that the shims compile, not how they behave. CI runs the tests on `main` and by manual dispatch |

Report what only Windows or x86-64 can show as unverified, with the command to run there.
Don't infer it from another platform.

## Acceptance criteria

- [ ] The matrix is in the docs. Every cell is covered with a function and a test, not
      applicable with a reason, or unverified with the platform it needs. None is missing.
      Five limits have no test: task 105.
- [ ] Each test the matrix names was seen to fail with its protection removed.
- [x] Each lead above is marked reproduced, with its fix's commit, or refuted, with the
      reason. Lead 11 is reproduced, and stays.
- [ ] Each fixed gap has its own commit, a test that fails without it, and its cost.
- [x] The contract tests run in `scripts/test.sh`, and leaving out a protocol or loop
      fails them. If one table didn't work out, the reason is recorded and the list of
      combinations is still checked.
- [x] `docs/decision-history.md` says, for each candidate seam, whether it was unified or
      left apart, and why.
- [ ] Each unified seam has before and after instructions and cycles for every protocol
      and loop it touches, within the limits, and no test was weakened for it.
- [ ] Code size and compile time are recorded for plain, TLS and HTTP/3 builds, and the
      plain build pays for neither module.
- [ ] `scripts/test.sh` passes on Linux and macOS, with `H3=1`, and on Windows through CI
      or is listed as unverified. Linux and macOS passed on 2026-12-31, both on arm64, with
      `H3=1` on macOS. So did every step on Linux x86-64 with the change to `h2_answer`'s
      `inline fn`s, run as separate parts, with `test-h3.sh`'s client outside Docker: Docker
      Desktop's containers can't reach a server in WSL2 there, with or without the change.
- [ ] Tasks 081, 084, 095 and 099 link to the findings that belong to them.
