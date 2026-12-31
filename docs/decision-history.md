# Decision history

These notes describe past releases and include superseded designs. See
[current decisions](decisions.md) and [architecture](architecture.md) for new work.

## Goose unmodified

Decided 2026-10-10.

The package uses the pinned Goose checkout without modifying it. Compiler and stdlib
gaps that meet the reporting bar go to [Goose findings](goose-findings.md).

## Workers own their connections

Decided 2026-10-10, task 003.

The program spawns workers and passes each a flat `Config`. A `thread_fn` is compiled
as its own program and copies the non-static globals it uses (§11.2). Spawning stays
in the program because `thread_spawn` cannot take a `thread_fn` passed through a
package function. Each worker runs one loop and owns its connections for their
lifetime. Where workers are spawned was replaced on 2026-10-18 by
[the package spawns the workers](#the-package-spawns-the-workers).

## Connection slots and a spill pool

Decided 2026-10-10, task 009.

Connections live in a worker's `reusable` pool. A slot as the event tag avoids an
fd-indexed table growing to the highest fd across all workers. Read and write buffers
belong to the worker; incomplete requests and output that could not be sent go to a
spill pool. Full buffers in every slot were rejected for their memory cost.

## HTTP in Goose, syscalls in a C shim

Decided 2026-10-11, tasks 010 and 011.

HTTP parsing, routing, response building, loop state machines, messages between threads,
timers, and JSON are Goose. C in `shim/` wraps syscalls and kernel structures that
Goose cannot reach. The package sidecar, `http.build`, selects and compiles each
platform's C files; Goose code needs no conditional compilation.

## io_uring is the default loop on Linux

Decided 2026-10-11, task 005.

`http::serve` is the default on Linux. `http::serve_epoll` remains buildable and tested
as a lower-memory alternative. Linux is the benchmark platform; the
[current comparisons](benchmarks.md) record both wins and losses.

## The ring falls back to an emulation

Decided 2026-10-11, task 011.

Where `io_uring_setup` fails, the ring falls back to `shim/ring_epoll.c`: Docker's
default seccomp profile, disabled io_uring, or an older kernel. The same emulation
runs over kqueue on macOS. `Config.emulate_ring` selects it for tests;
`http::ring_probe()` reports why native io_uring is unavailable. The package does not
log the fallback; the benchmark server does.

## macOS over kqueue

Decided 2026-10-11, task 012.

On macOS, kqueue filters become poll flags. Events for one fd are merged within a
batch so a second event cannot drive a slot freed by the first. Workers share a
listener because separate `SO_REUSEPORT` listeners did not distribute connections.
An accept counter limits an already-ahead worker; a level-triggered listener keeps
declined connections available to others. Near the fd limit, a locked free-fd check
avoids macOS dropping a connection on `EMFILE`. Writability is watched only while
output waits for room.

## Linux error codes on every platform

Decided 2026-10-11, task 006.

Goose sees Linux errno values on every platform. Linux passes them through, macOS and
Windows translate, and `net_strerror` supplies platform text. An unmapped code becomes
1000 plus the platform code. The C shims own this mapping.

## A handler with state is called again

Decided 2026-10-12, task 013.

A handler with state is called again for each part of an exchange, with a flat value
of the program's type kept in the connection slot. Goose cannot suspend or store a
handler (§7.6), so this is how bodies, streamed responses, upgrades, and waiting
answers resume. The [event table](api.md#streaming) defines each call and its lifetime.

## The epoll loop bounds reads per turn

Decided 2026-10-12, task 021.

The epoll loop reads at most `Config.max_read` bytes from one connection per turn,
16 KB by default. A connection left readable goes on a deferred list because an
edge-triggered socket may raise no new event while its sender waits. This prevents
a sustained upload taking a worker for the entire body. Completion-loop latency
beside uploads remains open in task 026.

## Large io_uring sends go inline

Decided 2026-10-12, task 021.

The ring owns memory the kernel touches after a call returns. The shim copies sends
into its own buffers, and the loop copies receives out of provided buffers, because
an `extern fn` cannot retain a Goose argument (§7.10). A send of at least 64 KB with
nothing queued on its socket first tries synchronous `send(2)`; only unsent bytes
need a retained copy. Smaller sends stay asynchronous because a syscall per response
cost small REST responses throughput. Sent inline at every size, HttpArena's baseline,
async, and echo-ws lost 16-18% on 2026-12-11, and latency-1m's CPU per request didn't
fall (task 075).

## Files of 64 KB or more go to the loop

Decided 2026-10-12, task 020.

`http::send_file` hands a file to the loop when the remaining `Content-Length`
response is at least 64 KB: `sendfile` on epoll and the emulated ring, splice through
a pipe on io_uring, and `TransmitFile` on IOCP. Smaller files and chunked responses
use `pread` in pieces. The threshold avoids direct-send overhead for small files; its
[measurement](results.md#static-files) and the remaining 64 KB gap to nginx are
recorded in task 024.

## Waiting through bounded boxes in C

Decided 2026-10-12, task 015.

Waiting uses bounded boxes, a fixed-capacity timer table, and generation-checked
handles, each independent of HTTP. Boxes are C because Goose has neither atomics
nor a wait another thread can end. Goose's typed queues have no bound, allow any
thread to receive, and cannot wake an event loop.

## The log measures the write buffer

Decided 2026-10-12, task 015.

With `Config.log`, `DONE` reports status, bytes, and elapsed loop time. It measures
completion in the write buffer, not delivery to the client, which the loop does not
track per response.

## The API isn't frozen

Decided 2026-10-13, task 027.

The API may change when an idiom improves clarity without costing speed or memory
beyond the benchmark runs' spread.

## Sends to an exchange that no longer waits are stale

Decided 2026-10-14, tasks 027 and 028.

Send checks the key atomically before claiming a queue slot and returns `STALE` for
an exchange that no longer waits. `mail_live` gives any thread the same snapshot
without sending. A send that read a live key before it was cleared can still be
queued; the loop checks each delivered key and drops messages that no longer match
a waiting exchange. Repeating `later` on the same exchange marks its key live again.
Send returns `SENT`, `FULL`, `TOO_LONG`, or `STALE` without blocking; senders can query
the slot size, or -1 for a stale address.

As first decided, both Goose loops cleared the key before `WAKE`, `TIMEOUT`, or
`CLOSED`, when a timer could not be armed, or when a handler answered instead of
waiting. The next entry replaces that for `WAKE`.

## A waiting key stays live through WAKE

Decided 2026-10-14. Replaces clearing the key before `WAKE`, in the entry above.

`later` marks the key before returning, so a reply from another thread can arrive
before the handler returns. The key stays live through a `WAKE` and is cleared after
the handler returns without waiting again, so a reply sent in pieces never finds it
stale between one piece and the handler's next `later`. It is cleared before
`TIMEOUT` and `CLOSED` (since 2026-10-28, an upgraded exchange's stays live through
`TIMEOUT`, a tick that ends nothing), and when a handler answers or stops waiting
instead of waiting. An exchange that finds no room to wait isn't marked at all (2026-12-20,
[later books its timer in the call](#later-books-its-timer-in-the-call-and-a-reply-has-an-address-of-its-own)). `Stream.live` records whether the key is marked, so
only an exchange that waited pays for an atomic write. This covers io_uring, epoll,
kqueue, and IOCP through their shared Goose paths.

## A store for read-only blobs

Decided 2026-10-14, task 025.

The store (`store.goose` over `shim/store.c`) holds byte blobs populated by one thread
and frozen before others read. Queues, `thread_spawn`, or `thread_wait` order writes
before reads. Reads copy ranges into Goose arrays because an `extern fn` cannot return
a view of C memory (§7.10). The data's meaning and response construction remain Goose.
The store imports nothing of HTTP and is reached through `import http.store`.

This avoids a copy per worker for JSON built at startup. Loading it from disk per
request was rejected: it would move memory out of RSS into the page cache and add a
syscall per response. Other REST records still cost a copy per worker.

## An upgraded connection is read while it waits

Decided 2026-10-15, task 038.

A waiting exchange holds back the bytes after it, since the next request must wait
its turn, except an upgraded one: its connection is a stream both ways, so the loops
go on reading it and `answer` hands what arrives to the handler as `BODY` while the
wait stands (`holds_input`). The wait still ends only with `WAKE`, `TIMEOUT`, `end`,
or `CLOSED`, so this adds no state, and the handler sees bytes and the reply in the
order they reached the worker.

**A wait may hold them (2026-12-20, task 088).** A proxy relaying an upgraded
connection must stop reading its client while the upstream can't take more, or hold
what arrives without a bound. `http::hold_input(out)` makes the wait the call began
hold them, as any other exchange's wait does, until it ends. The hold belongs to the
wait, not the connection, so a pause can't outlive the wait that asked for it, and a
handler that forgets to resume can't stall the connection. It's kept in the sign of
`Stream.wait_ms` (`-1 - ms`), which each fresh `later` sets again (a `later` while the
exchange already waits keeps it, since 2026-12-20): no field is added, nothing clears
it, and `holds_input` reads it only when the exchange waits. Rejected: a `Framing` variant, which `after_drain`'s `RawDrain` and the
loops' return to `Raw` would overwrite while both directions' flow control run at once.

## A wait may take a request's body

Decided 2026-12-20, task 090.

A proxy that sends an upload on to its upstream must hear an upstream that answers
before the upload ends, as one refusing it does. It waits on the upstream's socket,
and a wait held the body back, so the upload stopped until the wait ended.
`http::take_input(out)` is `hold_input`'s mirror, in the same sign of `wait_ms`: the
wait the call began takes the body, as `BODY` and then `END`, on HTTP/1.1 and h2.
`holds_input` reads the sign only when the exchange waits, and once the body has ended
the bytes after it, the next request's, are held whatever the sign says. h2 streams,
which have no upgrade, hold unless the sign says take (`holds_body`). A body refused
while a wait takes it now ends the wait, or `serve_epoll`'s sweep, which passes over a
waiting connection, would keep it.

Not changed, each with its reason:

- A body that fits the read buffer, or h2's gathering limit, still comes whole at
  `REQUEST`, which saves a `BODY` per request on the request path. An opt-in would have
  to come before parsing, so `take_input` can't reach it: a per-listener choice is a
  `Config` field, and the case it serves, an upstream that answers a short upload
  before the client sends it, waits only until the body comes or the client's time
  runs out.
- `MORE` still comes only once the body has ended: a proxy driven by its upstream's
  socket writes at `WAKE` and `BODY`, not at `MORE`.
- An end at once, dropping output the client hasn't taken, isn't offered: `end` with
  `keep_alive` cleared closes once the output is sent, and `Config.write_ms` closes a
  client that takes none. An abort would discard the loops' queued sends, and on h2 send
  `RST_STREAM`: a change of its own, for when a proxy shows it needs one.
- A wait that a `BODY` call ends with a whole response keeps its timer until it falls
  due, which `answer` can't cancel: the slot in `Config.max_waiting` comes back by the
  wait's own limit, as after an upgraded exchange's `end`.

**A taken body may be held again (2026-12-21).** A proxy whose upstream stops taking
an upload had to keep taking it, bounded only by `Config.max_body`, which a proxy sets
high for uploads: `hold_input` acted only on upgraded exchanges, and `drop_input` gives
the body up for good. `hold_input` now flips the sign whenever it says the wait
departs from its default, held for an upgraded exchange and taken for a body, so on a
body a taking wait holds it again; `take_input` is unchanged. It acts in any call while
the wait stands, as at `BODY`, without booking the wait again. No field, flag, or loop
code is added: the held wait takes the path a wait at `REQUEST` without `take_input`
already takes. On HTTP/1.1 unread bytes stay in the read buffer; on h2 further DATA
goes to the stream's held run, earns no stream credit, so the client stops at the
stream's window, and comes as one `BODY` once released, while the connection's credit
goes back so other streams move, and `max_body` is checked on receipt. The hold lasts
until the wait's `WAKE`, `REPLY`, or `TIMEOUT`; a `later` or `wait_socket` rebooking
it keeps it, and restarts its timer as any rebooking does. `drop_input` wins over it.
Accepted rather than flagged: on HTTP/1.1 the piece that held, if it ended a
Content-Length body, is followed by `END` in the same pass, while a chunked body's
`END` and h2's wait for the release; and on h2 the stall reset at `Config.write_ms`
can still reset a held stream whose output flow control also holds.

**HTTP/3 gives a body in pieces of at most 65,535 bytes (2026-12-28).** Its stream window
is 1 MiB, and everything ready came as one `BODY`, so a held upload gave a proxy up to
1 MiB at once, which a bounded buffer can't take. The limit, `H3_BODY_MAX`, is h2's
default stream window, the most a handler already has to allow for on h2, and above
HTTP/1.1's read buffer. It holds for every `BODY`, since one that nothing held can be as
long. Rejected: a smaller stream window, which would slow every upload over a long path;
and a `Config` field, which no caller needs yet.

## Tests follow Goose's convention

Decided 2026-10-15, task 041, for goose-http, goose-rest, and goose-compress alike.
Tests follow Goose's own convention, as the Goose repository's `test/` and
`docs/testing.md` lay it out:

- A top-level `test/` holds the tests, in a folder per area.
- Each test is a small program: a `main` with `assert`s, which prints what it checks.
  Its expected output is a golden file, `test/expected/<name>.out`, with
  `<name>.stderr` for lines its standard error must hold, and `<name>.aborts` for a
  test that must abort.
- A test that must not compile carries `// error: <substring>` comments.
- The repository's own runner, `test/run_tests.py` in Python as Goose's is, finds the
  tests, compiles them in batches with `goose --multi-test`, runs each as a process of
  its own and in parallel, and reports every failure without stopping at the first.
  No runner is shared between repositories, as none is with Goose's. In goose-http the
  batch is the typecheck, and `goose build` builds each test, since most tests link C
  that a sidecar names, the package's shim or the box's, which `goose build`
  compiles.
- Helpers the tests share are one imported module, not a copy in each test.

This replaces the test programs `scripts/test.sh` runs by name, where the first failed
`assert` ends a program and hides the rest. A test framework inside Goose was rejected:
Goose has no reflection to find tests, and checking by printing against a golden file
needs none. So were tests beside the code: Goose's compiler already leaves out of a
build what its root doesn't import, so a separate `test/` costs nothing, and it matches
the convention any reader of Goose's own repository knows.

## One name for each place data lives

Decided 2026-10-16, with goose-rest. A thread's queue of messages is a *box*
(`http::Box`), and a message reaches it *by mail*; the shared blobs are the *store*
(`http.store`); a global with a literal value, compiled into the program, is a
*constant*; and the thread that does one kind of slow work, which workers send jobs to
by mail, is a *lane*. These replace "mailbox", "shared store", "a global with a literal
initializer", and, in the slow-work pattern, "service thread" and "backend thread".
The request's state in `http::serve` keeps its name, and no API name changed.

Decided 2026-10-16, with goose-rest: work of minutes that the handler answers with
`202 Accepted`, and that the client then polls, is a *background task*, not a job. A
*job* is the work a handler mails a lane and waits for, as in goose-rest, where a
background task is made of jobs: one that starts it, and one for each poll.

## A crash ends the process, and a service manager restarts it

Decided 2026-10-16.

A crash in any thread, worker or lane, ends the whole process. The service manager
restarts it, with a delay and a limit on restarts in a row
([a crash ends the process](patterns.md#a-crash-ends-the-process)). The package has no
supervisor of its own.

Tina restarts one Isolate after a crash and keeps the rest of its shard running ("let it
crash"). Goose can't do this inside a process: an abort, such as an index out of bounds
or a failed `assert`, ends the program and can't be caught (spec §9.3). A thread can't
be restarted after it fails. Running each lane as a child process would give that
boundary, but it needs boxes and wakes that work across processes on Linux, macOS, and
Windows, and a second way to start the program on Windows, which has no `fork`. That
cost is rejected.

Kept 2026-10-19, task 050. With `thread_spawn_contained`
([aardappel/goose#38](https://github.com/aardappel/goose/pull/38)) in the pin, an abort
can end only its thread, and `http::run` restarting an aborted worker was built and
tested on Linux and macOS. It is kept on the branch `restart-workers`, an experiment not
pursued now: it added a
watcher thread per worker, two queues, C to close what the dead worker opened, and a
second mechanism for lanes, while the dead worker's connections still got no answer.
One finding stays for whoever picks it up: on Linux, a dead ring's io_uring multishot
accept keeps a closed listener in its `SO_REUSEPORT` group, and new connections hang
there, so shut the listener down before closing it.

Kept 2026-10-21, after a second look. Of the branch's costs, the watcher threads, both
queues, and closing the listener from another thread came from its design. The rest are
inherent in an abort that leaves C resources open. A dead worker's connections exist
only in its own Goose memory, so closing them needs each connection's owner recorded in
C at accept and close, which is code on the request path. Without that, their fds stay
open for good, since their idle timers died with the thread. Its ring's memory, its TLS
sessions, a lane's database handles, which keep a transaction's locks, and a box's
count, which `mail_adopt` had to settle, are left the same way. Erlang and Tina restart
inside the process because their runtimes own every resource a unit holds; Goose owns
only its memory. Several processes on one port give the smaller blast radius with no
code ([patterns](patterns.md#a-crash-ends-the-process)): on arm64 Docker, native
io_uring and epoll, two servers on port 29080 lost none of 400 new connections after
one was killed. Two findings stay for whoever picks restarts up:

- A pthread key's destructor runs on a contained worker's thread as it ends, whether it
  returned or aborted, on macOS and glibc. It can close what that thread opened and
  tell `main` which worker ended, with no watcher thread or queue. It must keep its
  state in the key's record: `_Thread_local` values read -1 there on macOS. Windows'
  `FlsAlloc` callback is the likely counterpart, untested.
- Lanes would still need a thread that can name their `thread_fn`: the Goose change on
  the fork's `thread-fn-values`, or a wrapper each program writes.

## A block that returns out of a loop doesn't compile

Decided 2026-12-20.

A `return` in a handler block returns from the worker's `thread_fn` through the loop. It
left the client waiting, and the worker's listener open: on Linux, with two workers, 92
of 200 new connections then hung on epoll and 96 on io_uring. The last worker's return
ended the process with status 0. A `return` in a lane's block ended its thread the same
way. `serve`, `serve_epoll`, and `lane` now hold a linear value (spec §5.5) while they
call the block, and the checker refuses a `return`, or a `return ... from`, that would
leave with it held. It is erased from the generated program.

The trade-off: linear values are experimental in Goose, and the error's advice, to
release the value, is meant for the loop, not the block; the value's name says what's
wrong. If a Goose release drops them, the fallback is a `defer` around each loop that
reports the return and ends the process with status 1.

Rejected: that `defer` now, since it lets a program ship in which one request ends every
worker.

## A stop is a flag in the box, not a message

Decided 2026-10-17, task 044; `mail_stopped`'s wait, 2026-10-18.

`http::mail_stop(box)` sets a flag in the box and wakes its owner, and
`http::mail_stopped(box)` is true once the box is stopped and empty. A `STOP` message
needs a free slot: to a full box at shutdown, its send returns `FULL`, the stop is
lost, and the lane waits forever, which goose-rest's lanes did. Tina reserves part of
its message pool for shutdown, timers, and restarts for that reason; a flag needs no
reserve, since traffic can't crowd it out. A send to a stopped box returns `STALE`, so
a lane that finds its box stopped and empty can close it without dropping a job sent
after. `mail_stopped` waits, yielding in the shim, for the sends in
flight across the stop, since returning `false` to a lane whose box workers were
polling made it spin at 100% CPU. The cost is one more load of the flag on every send,
a locked instruction under MSVC (task 047).

## No .env loader

Decided 2026-10-18, task 046.

`http::env_load`, which put a development `.env` file into the environment through the
placement file's line reader, since removed, was built and dropped. No program called it, and in
production systemd's `EnvironmentFile` and Compose's `env_file` already load one into
the environment that `env` reads.

## The package spawns the workers

Decided 2026-10-18, task 048; the worker's index went with placement on 2026-10-19.
Replaces the spawning in [workers own their connections](#workers-own-their-connections).

`http::run(cfg, worker)` spawns the workers, with up to two values of the program's
between `cfg` and the worker, and returns once every one has returned. Goose
`fb5698125` lets a generic function spawn the `thread_fn` its caller binds, which made
this possible; before it, every program wrote the same spawn loop. Goose has no
variadic parameters, so `run` has an overload for each count of values; two cover
every program in goose-http and goose-rest. The worker comes last, as Goose passes a
function value after a call's other arguments. `http::lane_open` spawns a lane's
threads the same way.

A program that picks the loop for its workers at run time, such as `server/app.goose`,
calls `run` once per choice (2026-10-18). Only a program that must interleave spawning
with other work, such as the REST benchmark servers with their startup handshake, keeps
its own spawn loop.

## Placement is removed until it is measured to help

Decided 2026-10-19, after an independent review; replaces the placement entries of
2026-10-17 and 2026-10-18, which the branch keeps.

Placement, a file per kind of machine that mapped the workers' and each lane's role to
cores, a priority, and `SO_INCOMING_CPU`, with `Config.place`, `Config.role`,
`Config.worker`, seats, `place.goose`, and `shim/place.c`, is off `main`, parked on the
branch `placement` in goose-http and goose-rest. It was never measured to help: on an M1 Pro no layout beat
the OS's own (task 045), and a `low` lane lost about 40% of its rate. It returns only
when bare-metal Linux measures a gain beyond the runs' spread, and then invisible to
programs: the library reads the file, or `GOOSE_PLACE`, and applies it inside `run`
and `lane_open`, with no seat or role in a program's code. A porter from Hono, Elysia,
or Axum shouldn't learn a concept that buys nothing measured.

## Placement stays off main after bare-metal Linux

Decided 2026-10-21, task 045; settles the condition the entry above set.

On a Ryzen 5 9600X under Bazzite 43, no layout beat the floating default on /fast's p99
beyond the runs' spread, at either rate (task 045, "On bare-metal Linux"): pinned
workers, a pinned lane, a lane on a worker's SMT sibling, a lane kept within a set,
`SO_INCOMING_CPU`, and a low-priority lane all went. Leaving a hardware thread free
(`fewer`) was worse at the higher rate. Placement stays on the branch `placement` and
off `main`. The runs measured lightly loaded workers, since oha couldn't load the
server further; a case for placement would need a client that can, and a gain there.

## Lanes are goose-http's, and the one way to a pool

Decided 2026-10-19, after an independent review, with goose-rest.

`http::Lane`, `lane_open`, `lane`, `lane_send`, and `lane_stop` moved here from
goose-rest's `rest::lane`, so that goose-http's own programs and goose-rest's open,
run, and stop a lane the same way, whether it has one thread or several. A lane is the
one mechanism for threads that do slow work: the typed-queue pool of task 051 and
goose-rest's `ask_by`, which sent one key's jobs to one thread, went, so each thing is
done one way. `LaneConfig` keeps only `threads`, `slots`, and `size`. A thread that does
its own timed work between jobs, as `server/backend.goose` and goose-rest's reports
tutorial do, writes the four-line loop that `lane` is; a timed `lane` would add a
concept for two programs. `mail_queued` stays for `lane_send`, outside the user docs.

## Without waiting configured, later gets TIMEOUT at once

Decided 2026-10-19, task 043. Replaced 2026-12-20: `later` finds no room in the call
([later books its timer in the call](#later-books-its-timer-in-the-call-and-a-reply-has-an-address-of-its-own)).

With `Config.mail_slots` or `Config.max_waiting` at 0, `later` finds no timer cell, and
its exchange gets `TIMEOUT` on the loop's next pass, as one past `max_waiting` does. The
loops drain their owed timeouts whether or not they have a box, and every connection's
address has a key of its own, so the `TIMEOUT` reaches the exchange that asked. This
matches what the docs said of a full timer table, and lets a handler that waits run,
degraded, on a server that turns waiting off. Refusing `later` without the configuration
was rejected: a handler would need a second path for the same outcome, which a
`TIMEOUT` already gives it.

## HTTP/2 is modules of http, written in Goose

Decided 2026-10-19, task 014.

HTTP/2 lives in this repository as modules of the `http` package: HPACK in
`hpack.goose` (`http.hpack`) and the frames in `h2frame.goose` (`http.h2frame`), on
bytes alone, and later the connection state, flow control, and stream scheduler beside
the loops. Framing, HPACK, flow control, and scheduling are HTTP: they share the
parser's field rules, the response builders, and the `Date`, and they change the event
loop itself. Goose has no runtime function pointers (spec §7.6), so a separate package
would reach the loop through function values anyway. Like the HTTP/1.1 parser, it is
Goose, since measuring Goose is the point: HPACK and the framing are bounded,
table-driven byte work, 1,500 to 3,000 lines in other implementations.

Rejected: h2 as its own package, which couples to the loop through function values and
duplicates its types; and binding nghttp2, as Aegon does, which leads HttpArena's h2c
profiles (goose-rest's task 048). nghttp2 calls back into the program for each frame
and field, and a C library that calls back into Goose doesn't fit the loop: an `export
fn` must be called on the thread that called `goose_init` (spec §7.11), not a worker.
It would also put protocol work in C, where the shim holds only what Goose can't reach.
The cost is writing and testing what nghttp2 already has, against h2spec. Where TLS
lives is [its own entry](#tls-is-goose-tls-reached-from-the-module-httptls).

## A loop takes several listeners, each with its own mode

Decided 2026-10-19, task 014.01.

A loop listens on `Config.port` and on each of `Config.listeners`, and each listener
has a mode: HTTP/1.1, or h2c with prior knowledge, whose connections must open with
the preface. There is no detection of the preface on an HTTP/1.1 listener. HttpArena
serves 8080 and 8082 from one container, and calling `http::run` once per port would
run twice the worker threads on the same CPUs, which distorts the comparison; TLS on
8081 and 8443 will need several listeners too. The cost is an accept path that goes
over several listeners in each loop.

The names were agreed on 2026-10-19: `Config.h2c` for `Config.port`'s mode,
`Config.listeners`, a list of `Listener { port, h2c }`, and the HTTP/2 settings
`Config.h2_max_streams`, `Config.h2_stream_window`, and `Config.h2_conn_window`.

## h2 serves the handlers' HTTP/1.1 responses, translated

Decided 2026-10-19, task 014.01.

A handler on an h2 stream writes its response with the writers it uses for HTTP/1.1,
and the h2 driver turns the head into a HEADERS frame and the body into DATA. The API
and the writers stay as they are, for a parse of a head the package just wrote. Writers
that emit HPACK themselves for an h2 `Reply` are to be built only if a measurement
shows the translation matters.

The measurement did (2026-10-19): on HttpArena's baseline-h2c, the translation took
16-17% of the server's samples beyond HPACK's own encoding, so it was made cheaper
instead, and a cache of the last head's block per connection followed (2026-12-10:
half the instructions of an h2c request on one connection; 2026-12-11: eight heads a
connection, for routes taken in turn; 2026-12-13: 24 response heads of up to 320
bytes, for a file's head and 20 files taken in turn, task 072). The writers
stay an option, looked at only if a large share remains after the cache: each writer
would gain an h2 branch, and a head that `begin` holds open can't be encoded as it's
written (task 014.01, answers 10 and 11).

## An h2 connection's state is outside its slot

Decided 2026-10-19, task 014.01.

An h2c connection's HPACK tables, settings, windows, and streams are in pools of their
own, and each connection slot holds an `i32` index into the first, -1 for HTTP/1.1. An
HTTP/1.1 connection grows by those 4 bytes and nothing more; a dictionary from slot to
index would have saved them for a lookup per event on h2 connections.

## An h2 stream is an exchange

Decided 2026-10-19, task 014.01.

Each stream is one exchange with its own state, called with the events an HTTP/1.1
exchange gets. A stream's body comes as HTTP/1.1's does: whole at REQUEST when it
fits in the read buffer, else in pieces, so the route chooses between gathering it and
reading it in pieces as before. A stream's `later` key puts its index in the stream
pool where an HTTP/1.1 key has its connection's slot, past every slot and the
worker's, and below it a number of its own
([below](#each-slot-counts-its-own-exchange-and-reply-keys)), so a reply finds its
stream and no other. The slot bits pick a key's
live entry in the loop's box, so each waiting stream has an entry of its own: with
the connection's slot, the streams of one connection shared an entry, and each
stream's `later` made the one before it unreachable (2026-10-30). The box keeps an
entry for each stream the connections may have open at once, up to the 20 bits'
reach, only where a listener may speak h2; a stream past that reach is refused with
`REFUSED_STREAM`. A stream that waits holds back no other stream.

## A later key's number doesn't repeat in its slot

Decided 2026-10-30, task 068.12. Replaced 2026-12-21: the number comes from a counter
of the slot's own
([each slot counts its own exchange and reply keys](#each-slot-counts-its-own-exchange-and-reply-keys)).

Below its 20 bits of slot, a `later` key has a 44-bit number, from a counter of the
worker's (`later_draw`, as it was then). A connection draws one as it opens, each
HTTP/1.1 request adds one to its key, and its close moves the counter past its last
key; an h2 stream draws one as it opens. So no number repeats in a slot until the
worker has counted 2^44 requests and streams, about seven months at a million a
second, and a reply held past its exchange's end returns `STALE` until then. The key is
the exchange's while it lasts, which makes it the worker's handle for an exchange, on
HTTP/3 too, whose streams have slots past h2's.

The key had 24 bits of the connection's generation and 20 of the exchange's number
on its connection. The generation repeated after 2^24 accepts on one worker, about
an hour at the 4,300 a second the audit measured, and with h2 streams drawing from
the same counter, after 2^24 streams, minutes on a busy worker; the number repeated
after 2^20 requests on one connection. A sender holding an address that long, as a
subscriber list or a long poll does, reached whichever exchange then waited with the
same key. Counting a connection's requests in its key costs a request an increment,
where it had a mask and an or.

Rejected: drawing from the counter at each request, a load and a store more for
every request; drawing at the exchange's first `later`, which costs the request path
nothing but changes the key in the middle of the exchange, so it can't name one; and
a counter per slot, a field in every connection.

## TLS is goose-tls, reached from the module http.tls

Decided 2026-10-19, task 014.

TLS is [goose-tls](https://github.com/kaitk/goose-tls), a package of its own: a Goose
API over OpenSSL 3 with opaque handles, whose connections take the bytes the program
read and give back the bytes to send. `http`
imports it only from its module `http.tls` (`tls.goose`), so only a program that
imports `http.tls` declares goose-tls in its root file and builds with OpenSSL and
CMake; `test/http/no_tls.goose` builds without it, and `test/tls/undeclared.goose`
checks that one importing `http.tls` must declare it. This package adds no C for TLS:
the C over OpenSSL, the exception to "C is for what Goose can't reach", stays in
goose-tls, and the crypto, the record layer, and X.509 are OpenSSL's, not Goose.

The loops reach TLS without importing it. `epoll_loop` and `ring_loop` take the TLS of
their listeners as an untyped parameter, and call `tls_open`, `tls_recv` (`tls_take` on
the ring), `tls_seal`, and the rest on it; Goose checks a generic body per
instantiation and resolves the calls in the namespace `http`, so `serve_epoll` or
`serve` without TLS passes a `NoTls`, whose stubs are never
called, and `http.tls` adds a `TlsServer` and its own overloads. No function pointer is
needed, and a program without TLS compiles none of it.

Rejected: TLS in this repository, which would make every program link OpenSSL; TLS
written in Goose, which constant-time crypto and X.509 put out of scope; and, among C libraries,
BoringSSL (no stable API or releases), rustls-ffi (a Rust toolchain in the build), and
BearSSL (TLS 1.2 at most, where HttpArena checks for 1.3). goose-tls's own
[decisions](https://github.com/kaitk/goose-tls/blob/main/docs/decisions.md) record
those in full. The cost: a program serving HTTPS needs CMake and OpenSSL's headers to
build, and its libraries to run.

## TLS is a listener's mode

Decided 2026-10-19, task 014.02.

A listener serves HTTP/1.1, h2c, or HTTP/1.1 over TLS, as `Config.tls` or a
`Listener`'s `tls` says, beside the others in one loop, as
[several listeners](#a-loop-takes-several-listeners-each-with-its-own-mode) decided:
HttpArena serves 8080, 8081 (TLS), and 8082 (h2c) from one container. The context
comes to the loop apart from `Config`, which can't name goose-tls's types: the program
makes one `tls::Context` and gives each worker an `http::TlsServer`
(`http::tls_server(ctx)`), passed to `serve_epoll(cfg, server)` or
`serve_epoll(cfg, fresh, server)`, and since 2026-10-20 to `serve` the same way. ALPN
chooses nothing yet: a TLS listener serves
HTTP/1.1, and TLS on an h2c listener is refused with `EINVAL` until h2 over TLS
(task 014's phase 5).

The names were agreed on 2026-10-19: `Config.tls` and `Listener.tls`,
`http::TlsServer`, `http::tls_server(ctx)`, `http::release(server)`, and
`serve_epoll(cfg, server)` and `serve_epoll(cfg, fresh, server)`, the server last. A
`serve_tls` of its own was the other shape, which would need another name again for
io_uring. The benchmark server serves TLS on its port + 1 (`TLS_PORT`), only when
`TLS_CERT` and `TLS_KEY` are set.

## No kTLS

Decided 2026-10-22, with goose-tls's task 007.

The loops keep every TLS connection's record layer in user space. goose-tls retires
kTLS, its `tls::use_kernel` and the calls after it, and goose-http drops what used
them: the switch in `tls_recv`, the receive of the kernel's non-data records, the
close_notify sent as an alert record, the shim's `recvmsg` and `sendmsg` for them, and
the benchmark server's `KTLS=1`. On the Ryzen 5 9600X, kTLS served small `/json`
responses about 10% faster but 16 KB ones 44% slower (task 014.02), and it needed a
second path through the epoll loop that the io_uring loop never took. It replaces
"kTLS is the context's choice, made by the program" (2026-10-20). goose-tls's
decisions record the reasons in full.

## HttpArena's entry uses the Rust entries' key exchange

Decided 2026-10-20, task 058.

The benchmark server takes `TLS_GROUPS` for goose-tls's `tls::use_groups`, and
HttpArena's entry sets it to `X25519:P-256:P-384`, what the Rust entries' rustls with
the `ring` provider offers. Without it, OpenSSL 3.5's default puts X25519MLKEM768
first, which the Rust entries don't negotiate, and which costs each connection about
6 KB more and each handshake more bytes. The server's default, and any program's,
stays OpenSSL's: post-quantum is right for a real server. Rejected: changing the
default for everyone to match a benchmark.

## The benchmark server's TLS is a build of its own

Decided 2026-10-20, task 055, replacing the epoll benchmark server as the one build
that serves TLS. `server/server_epoll.goose` serves no TLS, as `server/server.goose`
doesn't, and `server/server_tls.goose`, built with `scripts/build.sh`'s `TLS=1`, is the
epoll server with the TLS listener; since the io_uring loop serves TLS (2026-10-20,
task 014.02), it serves the listener on that loop too with `LOOP=uring` at run time.
Linking goose-tls maps libcrypto, libssl, and their libz and libzstd at startup, 2.3 MB of resident pages that the epoll server's peak RSS
carried on every benchmark, with no TLS listener (1012e705: 3.6 → 6.0 MB). HttpArena's
image holds both builds and starts the TLS one only when HttpArena mounts a certificate,
so the one container still serves 8080, 8081, and 8082 together, as the entry above
decided. `scripts/test.sh` tests the epoll and io_uring loops with the TLS build, so
the listener stays tested. Rejected: loading OpenSSL only once `Config.tls` is set,
which is goose-tls's to do, with `dlopen` behind its calls; and keeping one build, whose plaintext cells
carried OpenSSL's pages.

## WebSocket is an optional module over upgrade

Decided 2026-10-19, task 054. Replaces the README's status of WebSocket as out of scope,
which no entry here recorded.

WebSocket (RFC 6455) is in scope, as the optional module `http.websocket`
(`websocket.goose`), on the upgrade that already hands a connection's bytes to the
handler as `BODY`. HttpArena scores three echo profiles on a board of their own, and
framing is bounded byte work of the parser's kind, so it is Goose, as HTTP/2's is. It
needs no change to the loops: the frames are read in the handler's `BODY` calls, a
frame not yet whole and a fragmented message wait in runs of the worker's `gather`
pool, and a WebSocket's state is a flat `http::WebSocket` in the request's state. The
handshake's SHA-1 comes from goose-hash `v0.0.2`, whose C runs it on the CPU's SHA
instructions with a Goose fallback. The module declares goose-hash as `http.compression`
declares goose-compress, so only a program that imports the module declares it in its
root file and links its C; a program without WebSocket builds as before.

The handshake is computed for each connection, as HttpArena's rules require; nothing
is cached. Pings, pongs, and the close handshake are handled inside `ws_read`; the
program sees whole text and binary messages, sends with `ws_send`, and starts a close
with `ws_close`. Text is checked as UTF-8, as RFC 6455 requires of an endpoint. The API
was agreed on 2026-10-19: the `ws_` names, `ws_upgrade(req, out)` taking no state, and
its optional subprotocol parameter.

Rejected: a package of its own, which would reach `Reply`'s stream and the gather pool
from outside, as h2 would have; a C library such as wslay, which would put protocol
work in C; and computing SHA-1 in this package, which goose-hash already tests against
RFC 6455's example. Left out for now: extensions, permessage-deflate among them, which
Autobahn's sections 12 and 13 test; WebSocket over HTTP/2 (RFC 8441); and a strict
UTF-8 check of a single frame before it is whole, which Autobahn scores NON-STRICT in
cases 6.4.3 and 6.4.4.

## Outbound connections: blocking on a lane, readiness on the worker's loop

Decided 2026-10-19, task 053; the names and `ENOSYS` on `serve` were agreed on
2026-10-19.

A program opens TCP or Unix-socket connections to other servers through
`socket.goose`, in two ways, for the two places goose-postgres's decisions run database
work:

- **Blocking, on a thread that runs no loop.** A lane job that runs several queries
  calls `http::connect(host, port, ms)`, `http::send_all(s, bytes, ms)`, and
  `http::recv(s, buf, ms)`, each of which waits up to its time limit, and
  `http::hangup(s)`. This is the transport goose-postgres's blocking facade takes.
- **Non-blocking, on `serve_epoll`'s loop.** A handler starts a connect with
  `http::connect_start`, and `http::wait_socket(out, s, events, ms)` makes its exchange wait
  until the socket is readable or writable, as `later` waits for mail: the handler is
  called with `WAKE`, tag `http::SOCKET_READY`, or `TIMEOUT`. It then reads and writes
  with `http::recv(s, buf)` and `http::send(s, bytes)`, which never block, and learns how
  a connect ended with `http::connected(s)`. This is what goose-postgres's pool for
  HttpArena's `/async-db` builds on, one connection's bytes at a time.

One socket type serves both: a non-blocking fd, which the blocking calls wait on with
`poll`. The C is four thin functions per platform (`net_connect`, `net_connected`,
`net_poll`, and `net_arm`), beside the listener's; Goose's stdlib has no sockets.

**The worker that asked owns the socket.** `wait_socket` adds it to that worker's own
epoll instance or kqueue, with the waiting exchange's key as its tag, once
(`EPOLLONESHOT`, `EV_ONESHOT`), and the loop hands the event to the exchange through the
path mail takes, which finds an h2 stream as it finds an HTTP/1.1 exchange. A query
then never crosses threads, which is the point of the worker's loop for single queries;
a lane that held one pool for every worker would add two queue hops to each query, which
goose-postgres's decisions reject for `/async-db`. The cost: each worker holds its own
share of a pool, `DATABASE_MAX_CONN` divided by the workers, and an idle connection on
one worker can't serve another's request.

**Readiness, not bytes.** The loop tells the handler that the socket is ready, and the
program reads into its own buffers, such as `pg::Conn`'s input, rather than the loop
reading into the worker's buffers and handing bytes over as events, as it does for
accepted connections. The protocol packages own their buffers already; the loop copies
nothing and holds nothing for a connection, so an idle pooled connection costs one fd,
and bytes that arrive while no exchange waits wait in the kernel, not in a buffer of the
loop's that someone must drain. The cost is the readiness pattern's: a `WAKE` may find
nothing to read, so a handler treats `SOCKET_READY` as "try again".

**Where it doesn't run yet.** IOCP (`ConnectEx`) fails `wait_socket` with `ENOSYS`,
and the exchange doesn't wait; io_uring runs it with a one-shot poll (2026-10-22, [io_uring
cancels a socket's poll when its wait
ends](#io_uring-cancels-a-sockets-poll-when-its-wait-ends)), and the emulated ring with a
one-shot registration and the same records, whose readiness a disarm drops
(2026-12-19), so a proxy on `serve` runs on macOS and under Docker's default seccomp
profile. The failure comes at the
call, not at startup as for an h2c or TLS listener, since `serve` can't know whether a
handler will call `wait_socket`. The blocking calls work on every platform, Windows included, where a Unix socket
is `EAFNOSUPPORT`.

**Names, in the blocking `connect` only (2026-10-22).** `http::connect` resolves a
name with `getaddrinfo` in the shim, and tries its addresses in the resolver's order
within the call's time limit: a lane may block, and goose-acme's requests to Let's
Encrypt's directory need a name. `connect_start` still fails a name with `ENOSYS` from
`resolve`, since `getaddrinfo` would block the loop. This replaces "a host is
`localhost`, a literal, or `unix:PATH`" for the blocking call. The time limit covers
the lookup too (2026-11-04): `getaddrinfo` can't be bounded or stopped, so with a
limit it runs on a detached thread of its own, which the call stops waiting for at the
limit, and which ends when the system resolver's own timeouts do. A lookup costs a
thread's start, small beside a lookup, and only the blocking call makes one. Rejected
for that: glibc's `getaddrinfo_a`, which Linux alone has. Rejected for now: a resolver for the loop, on a lane or with a DNS client of its
own, which waits until a handler needs a name; and Happy Eyeballs, racing IPv6 against
IPv4, for a call a lane makes once per connection. A handler on the loop now gets a name's
addresses from a lane with `http::resolve` (2026-12-19, below).

**`http::resolve`, and a bound on lookup threads (2026-12-19).** A proxy looks its
upstreams' names up on a lane and connects on the worker's loop, so `http::resolve(host,
ms)` gives a name's addresses without connecting, and `connect_start` takes one. A
lookup that outlasts its limit keeps its thread, so a resolver that hangs would leave
one thread per call: the shims count the lookup threads running in the process, and past
`RESOLVE_THREADS` (64), fixed, a lookup with a limit fails with `EAGAIN` at once. One
with no limit runs on its caller's thread, which it blocks, and isn't counted. A fixed bound
gives every caller the same rule and needs no setting; waiting for a place within `ms`
was rejected as more code for a resolver that is failing anyway.

**A response reader, and no pool (2026-12-20, task 091).** A proxy on the worker's loop
needs to read an upstream's HTTP/1.1 response in pieces as `wait_socket` wakes it.
The optional module `http.response` gives `http::ResponseReader`, which takes the bytes
the program holds and gives back one part at a time, a head, a piece of the body, or
the end, with how many bytes it used. It's pure: no socket and no change to any loop,
so a program that doesn't import it pays nothing, and every byte cut can be tested. It
copies each head, at most 8 KB, into its own storage, so the program's buffer is free
for the body once the head is read; body pieces are views of the program's bytes.
`http.client` reads its responses with it, so one parser serves both. The blocking
client thus now refuses both `Transfer-Encoding` and `Content-Length`, which it took
as a body that ended the connection's use, and `chunked` in two fields; it takes a list
of equal lengths, `5, 5`, which it refused; and it doesn't reuse a connection after
`close` among a `Connection` field's options, after an HTTP/1.0 response, even with
`keep-alive`, or after bytes past the response. Refusing rather than decoding the
framings a proxy can't pass on unchanged keeps two parsers on the path from disagreeing
where a response ends.

The pool, its limits per upstream, and the state machine stay in the program, which
knows what they are; goose-http documents the check before reuse, a one-byte `recv`
that must give `-EAGAIN`, which needs no new call. Idle sockets aren't watched: a
watch would need an event kind and keys owned by the worker in epoll, io_uring, and the
emulated ring, on every loop, and it still couldn't close the race between the check
and a server's close, which fails the one request the program doesn't send again. An
idle socket's bytes, or its close, wait in the kernel until the program checks it,
as above.

Rejected: a lane that holds every worker's pool (above); the loop reading outbound
sockets as it reads accepted ones (above); a blocking socket with `SO_RCVTIMEO` and
`SO_SNDTIMEO`, which has no time limit for the connect; and a socket module separate
from the loops, which the worker's half needs anyway.

## An HTTP client is an optional module over the blocking socket

Decided 2026-10-22.

`http.client` makes HTTP/1.1 requests, plain or over goose-tls's client TLS, over
the blocking `connect`, `send_all`, and `recv`. It's here because goose-http already
holds what a client needs: the socket and its resolver, and the HTTP/1.1 parts a
response reuses (`line_end`, `trailer_end`, and `field_at` for its fields,
`chunked_len` and `dechunk` for a chunked body; since 2026-12-20, `http.response`'s
reader, [above](#outbound-connections-blocking-on-a-lane-readiness-on-the-workers-loop)).
As `http.tls` does, it costs a program that doesn't import it nothing, and only one that
does needs goose-tls.
goose-rest's client and goose-acme's `https.goose` each wrote half of it; both use this
one instead.

- It blocks, with a limit on each wait, so it runs on a lane or in a program without a
  loop. A client for a handler on the loop would drive `connect_start` and
  `wait_socket` across `WAKE`s, which needs a state machine Goose can't hide behind
  one call; it waits until a handler needs it, as the loop's resolver does.
- A session keeps one connection and reuses it for the same scheme, host, and port. It
  checks with a recv that doesn't wait whether the server has closed the connection,
  rather than send a request again after a failure, which could repeat a POST.
- A request's block adds to it through calls that take `req`, so the request's buffers
  stay the call's own. Its failures are `http::Error`s, `call` naming the step.

Rejected: a client in goose-rest, which uses nothing of goose-rest's and would leave
goose-acme with its own; and a package of its own, which adds a repository to every
pin move of goose-tls and goose-http, for code that needs goose-http's parts.

## A WebSocket client is an optional module on http.client's session

Decided 2026-11-01; on a session since 2026-11-07.

`http.wsclient` opens one WebSocket from a thread that runs no loop, the same place
`http.client` runs. It opens the connection with `http.client`'s `open`, `put`, and
`take`, on a copy of a `Session`'s settings, so a WebSocket has the same wait limit,
deadline, `via`, and trusted certificates as an HTTP request, with no second TLS path
to keep in step. After 101 the client writes masked frames and reads unmasked ones.
It imports `http.websocket` for the opcodes, `ws_accept`, and `ws_utf8`, so a program
that uses both sides learns one set of names.

The opening request offers no extension. permessage-deflate stays out, as it does on
the server.

A caller connects, sends one text or binary frame, receives one whole message, and
closes. A ping is answered with a pong inside the receive. Fragments of one message
are joined before the caller sees them. A Close from the server is answered, and a
frame that breaks the protocol is answered with a Close before the socket closes, as
RFC 6455 §5.5.1 and §7.1.7 ask. A failure is an `http::Error`, and `call` names the
step.

The frame writer stays in this module: the server's writes unmasked frames into a
`Reply`, and the client's writes masked ones to a socket.

Rejected: driving the connection through the server's `WebSocket`, whose frames are
unmasked; putting the client in `http.websocket`, which would make every server that
uses WebSocket compile goose-tls; and permessage-deflate, which needs an extension
this package still refuses.

## Every convenience is a composition of public parts

Decided 2026-10-22, task 059.

A function that decides and acts in one call, such as a check that writes its own
refusal, is a convenience over public parts that a program can call on their own: a
check returns its verdict, and a separate function writes the response; a protocol
function takes the bytes and fields it reads, not a whole `http::Event`; and a resource
a worker keeps, such as the pool that `http::gather` fills, is one a program can reach.
The convenience stays, as a short composition of its parts, so a direct user writes
what it wrote before.

Programs and frameworks built on goose-http compose these parts. A framework answers
in its own error shape, keeps its handler's inputs in a context of its own rather than
an `Event`, and holds its buffers where its other buffers are. Where only the composite
is public, it has to wrap the composite, fake the composite's inputs, or rebuild it. A
rebuilt part drifts from the original, and its buffers sit in a second arena beside the
package's.

A part leaves the request path's cost as it is: a split that adds instructions to a
request doesn't land, as for every idiom ([the API isn't
frozen](#the-api-isnt-frozen), task 027). Breaking changes cost least before v0.5.0
is tagged.

Rejected: keeping only composites and adding a parameter to each for the cases a
caller needs, such as a flag that suppresses a refusal or a callback that writes it,
which grows every composite and still hides its parts; and hooks a framework registers
with the package, which Goose's function values, which can't be stored (spec §7.6),
don't allow.

## The gather budget counts bytes promised, and refuses at admission

Decided 2026-10-22, task 059. Replaces, of [WebSocket is an optional module over
upgrade](#websocket-is-an-optional-module-over-upgrade), `ws_upgrade(req, out)` taking
no state, and runs that nothing bounded.

What a handler holds past its call, a gathered body and a WebSocket's frames not yet
read, is in runs of each worker's pool, `http::gathered`, under a budget: the most
bytes the pool may promise its runs at once, 64 MiB per worker unless
`http::gather_budget` sets another. There is always a budget, and every run is under
it. A budget is a promise: a run is promised the most bytes it may ever take when it
is admitted, and refused there, where a refusal has an answer. It never grows past
that promise, so nothing admitted fails for lack of room later.

- **A body is admitted at its head.** `http::gather_head` promises the rebuilt head and
  the body: a Content-Length's exact size, in a run placed whole then, which never grows
  or moves; or a chunked body's limit, in a run that doubles from 16 KB as it fills, up
  to that. A body the budget can't hold gets 503 with `Retry-After: 1` from `gather`,
  and the connection closes rather than drain the body under memory pressure. Replaced
  on 2026-12-10 by
  [a gathered body is promised its bytes as they arrive](#a-gathered-body-is-promised-its-bytes-as-they-arrive).
- **A WebSocket is admitted at its upgrade.** `http::ws_admit` promises its limit and
  131 bytes: a message nearly at the limit and a control frame not yet whole after it,
  in one run, since a frame not yet whole takes only the bytes it lacks. A connection
  that doesn't fit gets 503 with `Retry-After: 1` from `ws_upgrade`, and the connection
  stays open, as no body follows. `WebSocket.limit`'s default went from 1 MiB to
  64 KiB, so the default budget admits about a thousand connections per worker rather
  than 63. Replaced on 2026-10-24 by
  [a WebSocket is promised its bytes while it holds a message](#a-websocket-is-promised-its-bytes-while-it-holds-a-message).
- **The parts are public**: `gather_budget`, `gather_promise`, `gather_piece`,
  `gather_clear`, `release_gather`, `gather_head`, and `ws_admit`. A framework answers a
  refusal in its own shape and keeps its own runs in the same pool, under the same
  budget.
- **The budget is per worker, set by a function**, `gather_budget(bytes)`, in `main`
  before `run`, which each worker copies at spawn, or in a worker before its loop. A
  `Config` field would be read by code the loop doesn't call, and a budget passed to
  each call, as goose-rest's `Budget&` is now, is the program's to thread through.
- **A program that never gathers has no pool.** Its workers' globals don't copy it,
  and nothing on the request path reads it. Main's globals still hold the pool's empty
  header and the budget's three numbers, as Goose initializes every module's globals
  there.
- **The loops' own spill stays apart.** A connection's held bytes and queued output are
  the loop's, which a handler can't reach without a field in `Reply`.

The trade-off: the budget bounds the bytes the runs are promised, not the pool's
length, which the worker keeps for its life. A freed run leaves a gap that a larger
run can't use, so the length can pass the budget by what fragmentation leaves free.

Rejected: a budget on the pool's length, as goose-rest's `Budget` is. A length can be
checked only when a run is placed, so it can't hold a promise of growth not yet
placed: a chunked body or a WebSocket's message would be refused partway, after the
client had sent part of it. And it needs a mirror of the runs in use that predicts
where `alloc_slice` puts the next one (spec §5.4), a scan of every run for each run
placed, which repeats the pool's own hidden search. Counting both the length and the
promises needs the mirror still. Also rejected: a count of the bytes in use, which
grants a growth when it comes and so refuses it then; and a budget of 0 for none, which
leaves a program's runs bounded only by `Config.max_conns` times its limits. A Goose
slice pool that reported its free spans, or allocated within a bound and failed
otherwise, would let the length be bounded too.

## io_uring cancels a socket's poll when its wait ends

Decided 2026-10-22, task 053.

On io_uring, `wait_socket` queues a one-shot `IORING_OP_POLL_ADD` for the waiting
exchange's key, and the loop hands its completion to the exchange as epoll's event,
`WAKE` with `SOCKET_READY`. The connect stays `connect_start`'s non-blocking one, which
the poll then waits on for writable, as epoll does. `IORING_OP_CONNECT` would need a
second `connect_start` for the ring and a second kind of completion to route, where
the poll needs neither.

When the wait ends another way, by `TIMEOUT`, by mail, by another socket's readiness,
or with its connection's close, the loop cancels the poll (`ring_disarm`), and the
shim marks its record stale, so a completion already in the queue is dropped. The
cancel, not a stale mark alone, is what's needed: an io_uring poll holds a reference to
the socket, so a socket the handler hangs up at `TIMEOUT` would stay open, and its
peer, such as a database waiting for a query, would never see the close. The stale
mark covers the completion that arrived before the cancel. Epoll needs neither: closing
the socket removes it from the poller. epoll and kqueue keep the trap that task 053
records, a `WAKE` in the exchange's next wait.

A wait can also end in the code that every loop shares: an answer in the call that
waited, over HTTP/1.1 or h2, or an h2 stream's reset or 413 (2026-10-22). That code
calls `net_disarm(key)`, which only a thread that `ring_bind` bound points at its
ring's cancel; elsewhere it does nothing. An exchange's key has its own number, and a
stream's too, so on epoll and kqueue the event after the wait ends matches no later
wait. The shim's thread-local, which `net_arm` already uses, spares
that code a parameter for one loop's need. Only an exchange that waits makes the call.

The key takes all 64 bits, more than a ring tag's 62, so the shim keeps it in a record
and the completion carries the record's index, under the tag `RING_SOCKET`, which no
connection has. That completion is read only on the path for completions that match no
connection, and the shim tells it from receives and sends by the bit it already tests
for cancels, so the request path costs nothing more. Each wait that ends, and each
connection's close, makes one call, which returns at once when nothing is armed.

Rejected: a stale mark alone, which keeps a hung-up socket open; and a generation per
wait in the tag, for which the key has no bits left.

A socket hung up while its exchange still waits on it is the same case
(2026-12-20). The loop may not have submitted its poll yet, which then watches the
socket that takes the fd next, or completes with `-EBADF`, and either wakes the key;
once submitted, the poll holds the socket open until the wait ends. `http::hangup`
calls `net_unarm(fd)`, which on io_uring makes stale and cancels the fd's records, as
`ring_disarm` does a key's, so the exchange gets `TIMEOUT`, as on the other loops. The
records keep their fd, and a count per fd of its records polling or reported lets a
hangup return at once when, as usual, the socket's wait has already ended; only
otherwise does it scan the records. A scan on every hangup cost 13% of the rate beside
10,000 waiting exchanges, on a bench that hangs up a socket per request; the count
costs an increment and a decrement per wait. Rejected: a list of records per fd, which
costs each wait more to speed only a hangup that finds one; and a bit per fd, which
can't tell when the last of two arms of one fd ends. Also rejected: submitting the
ring before the close, a system call that still leaves the submitted poll's wake and
its hold on the socket; and closing through io_uring, which cancels neither.

## ALPN chooses h2 over TLS

Decided 2026-10-22, task 061. Replaces [TLS is a listener's
mode](#tls-is-a-listeners-mode)'s "ALPN chooses nothing yet".

A TLS listener serves h2 or HTTP/1.1, as the handshake's ALPN chose: h2 where the
context's protocols list `h2` and the client offered it, HTTP/1.1 otherwise. The
program decides by the list it gives goose-tls (`["h2", "http/1.1"]`), and goose-http
adds no name. The loops choose the driver when the first plaintext arrives after the
handshake, before the HTTP/1.1 parser sees it: the h2 driver's connection state is
allocated then, as accept allocates it for h2c, and the h2 frames run over the record
layer unchanged. An HTTP/1.1 connection over TLS pays one `tls::alpn` call, at its
first plaintext, and a compare per receive after it, since the loop keeps the answer
in the connection's `h2` (-2) rather than ask per receive: asking goose-tls each time
cost 31 instructions a request. A plaintext program, whose loops take `NoTls`, pays
nothing (task 061 has the counts). TLS on an h2c listener is still refused with
`EINVAL`: h2c is h2 by prior knowledge, over TCP.

An idle h2 connection, over TLS or not, is sent GOAWAY before it closes (RFC 9113
§9.1), and over TLS close_notify after it, on both loops, as a stop already did. It
then lingers as a refusal does.

Rejected: a `Listener.h2` flag. ALPN is the context's, and a loop has one context for
all its TLS listeners, so a flag could disagree with what the handshake advertised. A
program that wants h2 on one port and only `http/1.1` on another runs a second set of
workers with a second context. A context per listener would need a new name in the
API.

## The benchmark server offers h2 on both TLS ports

Decided 2026-10-22, task 061. Replaces that task's decision 2, which kept h2 over TLS
to 8443 and ALPN `http/1.1` alone on 8081.

The benchmark server's TLS listeners, HttpArena's 8081 and 8443, share one context
that offers `["h2", "http/1.1"]`, served by one set of workers. Keeping 8081 at
`http/1.1` alone took a second context, and with it a second set of workers, idle in
every TLS profile: about 2.7 MB of resident memory per worker, 170 MB on a server with
64. HttpArena's pages ask for `http/1.1` alone on 8081, but its validation allows
`h2` there, and the load tool of its 8081 profiles (json-tls, static-tls, 8gbit), wrk,
offers no ALPN, so those profiles still measure HTTP/1.1.

Rejected: a context per listener, which would need a new name in goose-http's API for
one benchmark's ports.

## The program chooses a connection's context at its ClientHello

Decided 2026-10-22, for goose-acme's task 001. Narrows [ALPN chooses h2 over
TLS](#alpn-chooses-h2-over-tls)'s "a loop has one context for all its TLS listeners":
a connection still starts from that context, and the program may move it.

ACME's TLS-ALPN-01 (RFC 8737) answers a client that sends the challenged name in SNI
and offers ALPN `acme-tls/1` with a challenge certificate, and every other client
with the server's, on the same port; a renewed certificate reaches new connections
while open ones keep theirs. goose-tls has the parts: `tls::choose_context(ctx)` pauses
each handshake after the ClientHello with `tls::HELLO`, and `tls::server_name`,
`tls::offers`, and `tls::use_context` read the hello and move the connection. So
goose-http adds only the place where the program's code runs at that pause:

- `http::TlsServerOf<C>`, a worker's TLS server that holds a program value, the
  chooser, made by `http::tls_server(ctx, chooser)`. `http::TlsServer` is
  `TlsServerOf<OneContext>`, so `http::tls_server(ctx)` and code that names
  `TlsServer` are unchanged.
- At `tls::HELLO`, the handshake calls `http::tls_hello(chooser, conn)`, which the
  program declares in the namespace `http` for its chooser's type, as goose-acme's
  programs declare `acme::challenge_start`, then goes on. The program calls
  `tls::choose_context(ctx)` once, before the workers start, since a context must be
  set to choose before it accepts.
- The chooser is the worker's, and changes only through `tls_hello`: a challenge or a
  renewal reaches it as the program arranges, such as mail the chooser takes at the
  next hello.

A one-context program pays nothing per request: the check for `tls::HELLO` sits where
the handshake is advanced, which a connection leaves once its handshake is done, and
`OneContext`'s `tls_hello` is empty. The chooser sits after the buffer, since an empty
struct takes a byte, and ahead of the other fields it moved them, which changed
clang's loads of them. On macOS (clang, the TLS benchmark server), what this adds is
the handshake's check and its second call, and nothing else; gcc's count on Linux,
with valgrind as task 061 counted, is still to take. `serve(cfg, server)` and
`serve_epoll(cfg, server)`, the forms without `fresh`, take only a `TlsServer`: with a
generic server, Goose finds them as generic as `serve(cfg, fresh)`, and a call is
ambiguous. A program with a chooser passes `fresh`.

Rejected: a chooser passed to `serve` as a function value, which Goose can't store,
and which each loop would pass down to the handshake; a hello event for the handler,
a new `Event` kind on the request path; a context per listener, which can't tell an
ACME client from a browser on port 443; and making `TlsServer` itself generic, which
would make every program that names it, such as goose-rest's `rest.tls`, write a type
parameter.

## Upgraded streams can request output drain notifications

Accepted 2026-10-23; task 063. `after_drain` and `DRAINED` let a publisher keep one
bounded batch in flight per upgraded connection. The pending bit is a `Framing`
variant, so ordinary HTTP connections gain no fields or queue storage. Both loops
deliver the event after their queued output reaches the socket; connection failure
cancels it through the existing `CLOSED` event. Plain HTTP costs +0.1 user
instructions per request on the emulated ring and +0.3 on epoll (task 063).

A general `try_send` admission API would need output accounting exposed to every
handler, and retry storage in the application. A drain credit lets the publisher
retain the next message instead. This is opt-in producer flow control, not a
hard limit on handlers that continue sending without waiting for a credit.

Rejected: `MORE` for upgraded connections, which every WebSocket handler would get
after each message, a call each, and which closes a connection whose handler sends
nothing there; and holding a slow subscriber's mail in the worker's box, with `FULL`
for the publisher, which lets one subscriber fill the box for every other connection.
Server-Sent Events already have their credit in `MORE`.

## io_uring cancels a closing connection's requests by their tags

Decided 2026-10-23. Replaces `ring_close`'s cancel of every request on the fd, which
the io_uring loop has queued since it was added, unrecorded.

A connection's socket can have two requests in the kernel when it closes: its
multishot receive, while the loop's `reading` says one is queued, and the one send in
flight, whose record the shim keeps as its slot's first. Its other requests, a TLS
connection's and an upgraded one's included, are sends queued behind that one, which
the shim drops. Sockets that `wait_socket` armed are other fds, which
`ring_disarm` cancels ([io_uring cancels a socket's poll when its wait
ends](#io_uring-cancels-a-sockets-poll-when-its-wait-ends)). `ring_close` now takes the
connection's tag and whether its receive is queued, and cancels the receive by the tag
and the send by its record's address, then closes the socket. (It took the receive's
tag, or 0 for none, until [io_uring keeps a connection's sends by its
slot](#io_uring-keeps-a-connections-sends-by-its-slot).)

The cancels are still needed: a queued request holds the socket, so a connection the
server closes, with its receive armed or a send that its client doesn't take, would
otherwise stay open, and its client would never see the close (`http_client.py`'s
`slow`). Stale completions don't need them: the tag's generation and the slot's
generation in the shim already drop those.

The kernel serves a cancel by fd by walking every bucket of the ring's poll table,
where a cancel by user_data looks in one. On a Linux laptop under HttpArena's
limited-conn profile, 10 requests per connection over 4,096 connections, that walk was
9.9% of a server's samples. There the client closes first, so its receive has usually
ended and the server queues no cancel at all.

The close is no longer hard-linked behind the cancel: a cancel by fd needed the fd
open, and one by user_data doesn't. A file's send cancelled in its splice into its pipe
closes the pipe rather than keep it, since the pipe may hold the piece.

Rejected: a cancel by tag of the receive alone, which leaves a send to a client that
doesn't read holding the socket open; and the shim tracking whether each fd's receive
is queued, which needs the fd on the completion path, where the loop already knows.

### Bodies from 256 bytes are compressed

Decided 2026-10-23, task 022.

`http::Compression`'s `min_size` is 256 bytes, down from 1,024. gzip at level 1 saves
bytes on the wire from about 160 to 192 bytes of JSON on: below that, its 18 bytes of
header and trailer and the 24-byte `Content-Encoding: gzip` line outweigh what it
saves. Measured on prefixes of HttpArena's `/json/50` body and its `dataset.json`, with
goose-compress `v0.1.4`: at 256 bytes, compressing saves 36 and 56 bytes; at 512, 216
and 245; at 128, it costs 23 and 11. At 1,024, an 888-byte JSON answer such as
`/json/5?m=7` went out raw where Aegon's gzip sends 385 bytes. HttpArena's json-comp
no longer asks for it: its harness at `3717e25` sends `/json/25`, `/json/40`, and
`/json/50` only, so the change leaves that benchmark's bytes as they were. nginx's default
`gzip_min_length` is 20 bytes, and Aegon's json-comp entry compresses from 64.

The trade-off: a body of 256 to 1,023 bytes now costs a compression call, a few µs at
level 1.

### gzip level 2 by default

Reverted 2026-12-18: `http::Compression`'s `level` is 1 again for gzip and deflate.
HttpArena's board run of PR 2044 on 2026-12-18 (Plod v0.5.30, goose-http v0.8.6) showed
no gain on json-comp. At 4,096 connections the rate was 1,088,000 requests a second,
against 1,170,000 at level 1 on 2026-12-17 (v0.8.1), 7.0 percent fewer, with CPU per
request up from 55.1 to 59.2 µs; at 16,384, 1.063 million against 1.131 million, 6.0
percent fewer. The score's credit for smaller bodies, (1,487/1,445)², about 1.059,
leaves a net of about -1.6 percent, as the 8-worker run below predicted (0.986).

Decided 2026-12-17. `http::Compression`'s `level` is 2, where it was 1, for gzip and
deflate; zstd stays at 1. goose-compress tunes its levels 1 and 2 for responses of a few
KB: level 2 searches the hash chains lazily for up to 4 candidates, where level 1
compares one (goose-compress's `docs/decisions.md`, "Levels follow libdeflate's"). For
a production server it is the better default: 3 percent fewer bytes on small JSON for
every client, on a slow link most, at a cost that is a fraction of a request's.

Others' choices for the same bodies: valk's server compresses at its own deflate's
level 1 by default (`HTTP_COMPRESS_LEVEL`), a hash table of 2 candidates a position
with a one-step lazy look for matches of up to 12 bytes. viltrum's deflate has no
levels: hash chains searched 4 deep, ending at a match of 32 bytes, with one step of
lazy matching, a quarter as deep past 8 bytes, and only matches of up to 4 bytes
inserted inside, which its comments say were swept on HttpArena's json-comp bodies.
goose-compress's level 2, 4 deep, ending at 16, inserting inside matches of up to 6
bytes, is the closer of the two.

Measured on Tiamat (Ryzen 7 5800X3D, WSL2, Linux 6.18), gcc 15.2 with `-O3
-march=native`. HttpArena's three json-comp bodies, one gzip call each, best of 3
rounds of 41 batches of 500 calls: 993, 1,370, and 1,628 bytes at level 1, a mean of
10.33 µs; 966, 1,326, and 1,574 at level 2, 11.71 µs, 13 percent more. Plod's
HttpArena entry without a `Server` field, which makes 1,487.0 bytes a response at level
1 and 1,445.3 at level 2, served json-comp's three requests in turn to wrk, 4 threads
on CPUs 0-7, 512 connections, 8 s, 6 alternating rounds with a fresh server each. Score
is HttpArena's for json-comp, the rate times the square of level 1's bytes over level
2's:

| Server's workers | Level 1, thousand requests a second | Level 2 | Rate | Score |
|---|---|---|---:|---:|
| 4, one on each of 4 cores, their siblings idle | 91.5 (76-103) | 92.5 (79-96) | +1.1% | 1.070 |
| 8, on both hardware threads of 4 cores, as on HttpArena's host | 136.5 (126-142) | 127.2 (112-131) | -6.8% | 0.986 |

With one worker a core the runs spread too widely to show a cost. With two workers
sharing a core's L2, as on HttpArena's Zen 2 host, level 2 cost what its time a call
predicts when compression is about half the server's work, and the score was a wash.
HttpArena closes each connection after 25 requests, so compression is a smaller share
of a request there. If HttpArena's run shows no gain on json-comp, this is reverted.

The trade-off is on large bodies, where level 2 is the slower: on Silesia's files,
goose-compress measured level 1 at 121 to 617 MB/s on the Ryzen and level 2 at 79 to
319 MB/s on an M1 Pro, not side by side. Level 3 and above lost on json-comp in task
022's measurement. A program that wants level 2 sets it in its `Compression`.

### No Server field by default

Decided 2026-12-17. `Config.server` is empty by default, so responses carry no `Server`
field unless the program names one; it was `goose`. RFC 9110 §10.2.4 makes the field
optional and warns that a detailed one can help an attacker, and OWASP's HTTP Headers
Cheat Sheet advises removing it or making it say nothing about the software. It also
costs every HTTP/1.1 response 15 bytes: on HttpArena's json-comp, which scores bytes a
response squared, Plod's entry sends 1,487 bytes a response instead of 1,502. viltrum
sends no `Server` field unless its program sets one, and valk's response writer writes
none.

The benchmark server (`server/app.goose`) sets `server: "goose"`: TechEmpower's
verifier requires the field, and `scripts/http_client.py tfb` checks it.

## Timers fall due by the precise monotonic clock

Decided 2026-10-24, task 065. Replaces the coarse clocks that `net_clock_ms` read
since the shim was written (task 002), on Linux and macOS.

`net_clock_ms` is the loops' clock: each pass reads it once, and their timers, request
deadlines, and idle sweep count by it. It read `CLOCK_MONOTONIC_COARSE` on Linux, the
time of the last scheduler tick, and `CLOCK_MONOTONIC_RAW_APPROX` on macOS, the value
at the last context switch. Up to 4 ms stale at `HZ=250`, it made a waiting answer
late twice: the wait counted from a start that had already passed, and on waking the
stale clock could say the timer wasn't due yet. On a Ryzen 7 5800X3D under WSL2
(kernel 6.18.54.1, `HZ=250`), goose-http's server with 8 workers and `/delay/10` under
wrk at 64 connections answered at a median of 12.2 ms on both loops; with
`CLOCK_MONOTONIC`, at 10.2 ms, p99 10.5 ms. HttpArena's async profile is closed-loop
on `/delay/10` at 32,000 connections, so its rate is the connections over that time.

`CLOCK_MONOTONIC` and macOS's `CLOCK_MONOTONIC_RAW` are read without a syscall: on that
machine 20.9 ns a read against the coarse clock's 4.3 ns, 17 ns more per pass. The wall clock that the `Date` field reads
once a pass, in whole seconds, stays coarse. Windows' `GetTickCount64` is unchanged:
its completion port's waits are in milliseconds at the system timer's resolution
anyway.

Rejected: a second, precise clock for the timers alone, beside the coarse one for
deadlines, which would read two clocks a pass to save 17 ns; and nanosecond waits
(`epoll_pwait2`, as viltrum v1.5.1 uses), which help only deadlines finer than a
millisecond, and `later` takes milliseconds. Waits finer than a millisecond were
taken up on 2026-12-11, below: whole milliseconds made waits end in waves.

Since 2026-12-10 a wait's timer is armed from a reading of the clock taken as the
handler returns, plus one millisecond, not from the pass's reading: that one is older
by the pass's work so far, and both count whole milliseconds down, so a timer fell due
up to a millisecond and more before its time whenever another event woke the loop at
its deadline. With a second connection's requests keeping a worker busy, 92 to 98 of
100 waits of 2 ms ended early, on both loops; `test/timers/never_early.goose` checks
that none does. Arming reads the clock once more, 21 ns, and a wait lasts up to a
millisecond longer. On the Ryzen 7 5800X3D (WSL2, kernel 6.18.58.1), the server with 4
workers on CPUs 0-3 and wrk on 4-15 with 8 threads and 2,000 connections on
`/delay/10`, two 10 s runs each: before, 38% of waits on io_uring ended early, by
the server's own clock; after, none. The mean latency on io_uring went from 14.3 to
15.3 ms, the rate from 139,000 to 130,000 a second; on epoll from 12.85 to 13.2 ms,
and from 154,000 to 150,000. HttpArena's async profile on the same machine (32,000
connections, 4 CPUs, three alternating rounds of one run) gave 223,000 to 234,000
requests a second after, against 233,000 to 249,000 before. On Windows, whose tick
advances every 15.6 ms, a wait can still end early.

Since 2026-12-11 a wait's timer counts microseconds of std's `clock_ns`, armed at the
reading as the handler returns plus the wait and one microsecond, and falls due by a
reading taken after the pass's events. The loop's wait for the next timer is worked
out from a fresh reading too, and io_uring waits for it to the microsecond
(`ring_wait` takes microseconds); epoll, the emulated ring, and IOCP round it up to a
millisecond. The loops' other deadlines keep `net_clock_ms`. Whole milliseconds cost
more than their rounding: a wait ended up to a millisecond past its time, plus the
pass's work before the loop slept, so the waits of requests that came in over a few
milliseconds ended in the same pass, and their responses went out together, as one
submission of a few hundred sends on io_uring. The requests those brought back came
in together and waited together again: on io_uring the waves held 200 to 230
responses, and a response waited 3 ms on average from its TIMEOUT to its send's
completion. Counted to the microsecond, the waits end in the order their requests came
in, and the waves break up. A pass with timers armed reads the clock once more, about
20 ns, and none without. On the Ryzen 7 5800X3D (WSL2, kernel 6.18.58.1), the server
with 4 workers on CPUs 0-3, wrk on 4-15 with 8 threads and 2,000 connections on
`/delay/10`, two alternating 10 s runs each: io_uring's mean latency went from 14.9 ms
to 11.0 ms (p50 14.8 to 10.4, p99 20.0 to 14.2-16.1), its rate from 132,500 to
180,800 a second; epoll's from 13.1 to 12.2 ms, and from 150,900 to 162,200.
HttpArena's async profile (Plod's entry, 32,000 connections, server on CPUs 0-3,
gcannon on 4-15 with 4 threads, the VM's port range at 1024-65535, `RUNS=3`) went
from 193,500-195,400 requests a second, p99 187-198 ms, to 262,200-274,800, p99
135-148 ms, at the same 355-367% server CPU. `bench/gate.sh` counts the same
instructions within 0.32%.

## 64 provided buffers a ring

Decided 2026-10-24, task 065. Replaces task 005's 256.

io_uring takes a ring's provided buffers in ring order, and the loop gives each back at
the tail, so every buffer is written within a few hundred receives: a worker commits
`ring_buffers` × `ring_buffer_size` whatever its connections, 1 MiB at 256. At
HttpArena's 64 workers that was 64 MiB of a server's memory at any load.

Measured on the machine of the entry above, goose-http's server at 256, 128, and 64
buffers, otherwise the same build:

- `bench/count.sh`, one worker, 10 million plaintext requests, two rounds: 1,924.6
  user instructions a request for each, and 472 to 484 cycles, within the rounds'
  spread.
- `bench/run.sh`, plaintext pipelined 16 deep at 256, 1,024, and 4,096 connections and
  JSON at 1,024, 1 and 4 workers, one 5 s run each: every cell at 64 within 0.99 to 1.04
  times 256's rate, but JSON at 1 worker, 1.11. Peak RSS fell by 0.4 MiB a worker at 4
  workers and by 1.3 to 1.4 MiB at 1.

The cost is on Windows. IOCP and the emulated ring keep their free buffers on a stack,
so they commit only the buffers in use, and IOCP keeps a receive posted into a buffer
only while more than half are free (task 017). With 64, more receives take its
zero-byte path: oha, 1,000,000 plaintext requests at 256 connections, three
alternating rounds, served 74,446 to 75,459 a second at 1 worker against 256's 79,100
to 81,059, and 217,723 to 221,202 at 4 workers against 222,543 to 226,265.

Rejected: a default for each platform, 64 on io_uring and 256 elsewhere, which adds a
platform rule to `Config` for a loop that serves development, not production; a
program on Windows that wants the rate sets `ring_buffers` itself.

## A WebSocket is promised its bytes while it holds a message

Decided 2026-10-24, task 066. Replaces, of [the gather budget counts bytes promised,
and refuses at admission](#the-gather-budget-counts-bytes-promised-and-refuses-at-admission),
a WebSocket admitted at its upgrade.

A WebSocket's run holds bytes only for a message in fragments or a frame split across
reads; a frame that arrives whole is read from the read buffer. Promising its limit at
the upgrade, for the connection's life, bounded a worker's WebSockets by a worst case
that nearly never happens at once: at the defaults, 1,021 a worker. A laptop's or
desktop's few workers refused HttpArena's echo-ws at 16,384 connections: on 4 workers,
1,824 messages a second, the rest of the connections refused with 503 and reconnecting
(Plod's task 061).

Now `ws_take` promises the run what it holds, growing the promise as bytes arrive: to
twice what it promised, or to what it holds where the budget has no room for twice,
and never past `limit` and 131 bytes (2026-12-10). It gives the promise back when the
run is empty: when the message is whole, or the split frame is. A message the budget
can't promise closes the connection with 1013 (Try Again Later) in a Close, RFC 6455's
code for a server that is overloaded, since after the upgrade there is no status to
answer with. `ws_upgrade` no longer answers 503, and `ws_admit` is gone.

A refusal comes at a message rather than at the upgrade, and can come partway through
one: a client that sends a long message in fragments while the worker's budget is
spent is closed when its run must grow. That is the trade the earlier decision rejected
for a body, whose refusal partway has no answer; a WebSocket's has 1013, which costs
the client the same partway through a message as at its first byte. Until 2026-12-10
the whole limit was promised at the first held byte, so nothing failed partway; but a
promise made before the bytes arrive let about 1,000 idle connections a worker, each
holding a frame head's first bytes, pin the 64 MiB budget until `idle_ms`, and the
worker's gathered bodies got 503 meanwhile.

Rejected: keeping `ws_admit` beside the new default, for a program that would rather
refuse at the upgrade, which needs a field in `WebSocket` to keep an admitted
connection's promise when its run empties, and which no program here uses; and raising
the default budget, which only moves the cap.

## HTTP/3 is an optional module, over QUIC in Goose

Decided 2026-10-24, task 067.

HTTP/3 costs more CPU per request than h2, so a program has it only where it asks:
the module `http.h3`, and `Listener.h3` (`Config.h3` for `Config.port`'s) on a TLS
listener, which serves h3 on a UDP socket on the same port. goose-http adds no
`Alt-Svc`; a program that wants browsers to find h3 sends it. A program without the
module builds as it did, and its loops' hooks for h3 are empty.

- **QUIC is written in Goose, here**: packets, frames, streams, flow control, and
  RFC 9002's loss recovery and NewReno, with HTTP/3 and QPACK with the static table
  only. goose-tls's TLS 1.3 server in Goose runs QUIC's handshake in a mode of its
  own, and does the packet protection in its C over libcrypto, where its secrets stay
  (goose-tls's decisions).
- **`Listener.h3` is a flag, beside `h2c` and `tls`.** [ALPN chooses h2 over
  TLS](#alpn-chooses-h2-over-tls) rejected a `Listener.h2` flag because ALPN picks
  between h1 and h2 on a socket the client has reached; h3 is another socket, which
  the client reaches before any ALPN, and the flag gives one listener h3 and another
  none from one context, as HttpArena's entries need 8443 to have it and 8081 not. The
  context's ALPN list must still offer `h3`.
- **The loops take the TLS and HTTP/3 servers as one value**, `H3Pair`, through the
  generic parameter that takes a `TlsServer`, so the loops' code for h3 is behind a
  constant `h3_serves` and costs a program without it nothing.
- **The transport's state is the worker's globals**, its byte runs by place: a
  `Goose` worker copies globals, which may hold no references (spec §11.2), and
  scratch the layers clear is each call's locals, since a global that shrank could
  leave a reference the layers were handed dangling (§5.1).

Rejected: ngtcp2 and nghttp3 through C, as Aegon uses them. They would bring a QUIC
in C for what Goose can do, and a second TLS handshake beside goose-tls's, and
HttpArena's board (`d9438f6`, 2026-10-23) shows them no faster: Aegon's 2.98 M
requests per second on baseline-h3 behind zix's 9.09 M and agensio's 8.63 M, each with a
QUIC of its own. And ALPN alone turning h3 on, which opens UDP on every TLS listener of
a context.

## C where Goose blocks a measured cost, until Goose has a way

Decided 2026-10-24, task 067. Amends [HTTP in Goose, syscalls in a C
shim](#http-in-goose-syscalls-in-a-c-shim).

Where Goose has no way to do something at the speed a profile shows it needs, and no
clear Goose workaround exists, a thin C function in `shim/` does it, the gap goes in
[findings](goose-findings.md) and to Goose's maintainer, and the C goes once a Goose
release has the way. The first was `net_move`, `memmove` for HTTP/3's byte copies: at
Goose's default `-O2`, static-h3 spent 44% of its user instructions in `copy_into`'s
byte loops, and answered 31% more requests a second without them. At `-O3`, where gcc
vectorizes the loop, `memmove` is still 1.3% ahead. HTTP itself stays Goose.
`net_move` went on 2026-12-10, when the copies moved to the language's `move_from`,
which is that `memmove` without a shim.

Rejected: reworking HTTP/3's buffers so its copies are `append`s, which goes against
the globals that only grow (above) and changes the stream buffers throughout; and
waiting for Goose, with static-h3 bound by copies meanwhile.

## A program can keep small files in a worker's cache that follows the disk

Decided 2026-10-24, Plod's task 062.

`http::serve_cached` serves files as `open_precompressed` and `serve_file` do, from a
cache that each worker keeps:

- The program chooses it at the call that serves a route, with a byte budget. A
  program that never calls it has no cache: the cache is the worker's globals in
  `file.goose`, which only the workers that use them copy.
- It holds files of at most `FILE_CACHED_MAX` (128 KB) where the loop copies a
  response's bytes (TLS, h2, HTTP/3), and of at most `FILE_PIECE` (64 KB) where the loop
  sends files itself (plain HTTP/1.1, as `Stream.direct` says), which sends larger
  ones without a copy. It sends a cached file whole in the request's turn. A response
  then holds nothing of the cache after its turn, so a file replaced meanwhile needs no
  count of readers, and a response holds a copy of at most 128 KB, two of `send_file`'s
  pieces. Larger files are read from the disk as before.
- It follows the disk. Each request stats the file, and each copy it tries, in place of
  opening them, and compares the chosen file's size, modification time to the
  nanosecond, and inode with what the cache read. A change reads the file again. The
  inode catches a file replaced by `rename` at the same length and second, and one put
  back with its old time, as HttpArena's staleness probe does both. A copy found
  missing isn't looked for again while the cache holds the same version of its
  original (2026-12-11): the original, served in its place, is current, and a copy made
  later is found once the original changes.
- `.br`, `.zst`, and `.gz` copies are files of their own in the cache, chosen as
  `open_precompressed` chooses them.
- A file that doesn't fit what is left of the budget is served from the disk. Nothing
  is evicted, and the cache isn't freed: a file's entry keeps its path, and is read
  into again when the file changes.

Why: on static-h2, the opens, `fstat`s, `pread`s, and closes of each request cost more
kernel time than the response's sends (Plod's task 062). The cache cuts the kernel's
cycles a request from 57 K to 29 K, and answers 60% more requests a second. On
HTTP/1.1 over TLS and on HTTP/3 it gains 18% and 13%, where the sends cost more.

The 128 KB limit followed on 2026-12-11. With 64 KB, `vendor.js.br` (67 KB), one of
HttpArena's 20 static requests, was opened, read in two pieces over two turns, and
closed on every request. On Tiamat (Ryzen 7 5800X3D, WSL2 kernel 6.18.58.1, Ubuntu
26.04), with a server of 4 workers on io_uring on CPUs 0-3 serving `serve_cached` with
a 1 MiB budget, and h2load on CPUs 4-15 requesting HttpArena's 20 static URLs with
`Accept-Encoding: br;q=1, gzip;q=0.8`, 256 connections, 10 s, 3 runs each, alternated:
h2 (`-m 32`) answered 260.6 K to 264.3 K requests a second against 223.5 K to 230.7 K,
at 61.2 K to 61.6 K server cycles a request against 68.7 K to 70.5 K; HTTP/1.1 over
TLS (`--h1`) 148.4 K to 151.0 K against 140.6 K to 142.9 K, at 98.2 K to 99.6 K
cycles against 103.3 K to 105.0 K.

Remembering missing copies followed the same day. With it, HttpArena's 2.25 stats a
request fall to 2: its fonts and images have no copies, and their `.br` and `.gz` were
looked for on each request. The stats took 23% of the server's cycles on h2. Measured
as above against the 128 KB limit alone: h2 271.2 K to 273.7 K against 265.3 K to
266.9 K, at 59.0 K to 59.5 K cycles a request against 60.6 K to 61.1 K; HTTP/1.1 over
TLS 153.9 K to 154.2 K against 151.1 K to 151.9 K, at 96.0 K to 96.4 K against 97.7 K
to 98.3 K.

On Linux, an inotify watch stands in for the stats (2026-12-11). Each worker that calls `serve_cached` has an inotify
instance of its own (`net_file_changes` and `net_file_watch` in `shim/net.c`), which
watches each file the cache has stated, and every directory on the way to it from `/` or
the working directory, for entries made, removed, renamed, or changed in attributes,
and the file for writes and attribute changes. `file_stat` keeps what the last stat of a
path found, and the loop reads the instance without blocking once a pass, after its
wait and before the pass's events (`file_pass`, 2026-12-12; at first each request read
it): any change makes every kept answer stale, and the next request stats again. The
kernel queues the change before the write or rename returns, so a request received
before the wait returned is answered with the new bytes. One read within the pass after
the wait, as h3's `recvmmsg` rounds and the epoll loop's reads do, can bring a request
sent after a change that the pass's read missed: that response comes from the last
stat, and the next pass's carry the change. A pass costs one `read` that finds nothing,
where each request made two stats with their path walks. Read once a pass rather than
once a request, static-h3 makes 0.07 syscalls a request in place of 1.07, and its kernel
cycles a request fall about 14% (task 072). The worker stops watching, and stats each
request as before, where a path runs through a symbolic link, whose target's
directories would go unwatched; where the file or its directory lies on a filesystem whose changes the
kernel may not see (anything but ext2-4, XFS, Btrfs, tmpfs, overlayfs, F2FS, and ZFS:
NFS, CIFS, 9P, FUSE, virtiofs, and WSL's `/mnt/c` among them), the file checked on its
own since a container may bind-mount one file from such a filesystem into a local
tree; where a directory on the way can't be read, which `inotify_add_watch` needs, or
is removed between the stat and the watch; or where the watches or instances run out
(`fs.inotify.max_user_watches`, `max_user_instances`, 128 by default, one a worker
until 2026-12-17).
A loop closes its worker's instance as it returns (`net_file_unwatch`, 2026-12-11), so
a program that goes on after its loops doesn't keep an instance a worker.
macOS and Windows stat as before. The stats ask with `statx`'s `AT_STATX_FORCE_SYNC`,
so that on NFS or CIFS they go to the server rather than answer from attributes the
client cached for up to a minute; local filesystems ignore the flag. What a watch
misses and a stat sees: a write through `mmap`, which inotify doesn't report, and a
filesystem mounted over a directory on the way. Each worker kept an instance of its
own rather than share one for the process, until 2026-12-17 (below): with one
instance, a generation the workers compare, and a watcher that moves it on, a request
that arrives before the watcher runs is served stale.

Overlayfs stays on the list (2026-12-11). Files served from a container image lie on
overlayfs, so leaving it off would bring back the stats a request in containers. A
change made through the overlay is reported. A change to its lower layers under a
live mount isn't, but the kernel's documentation calls the overlay's behavior after
one undefined anyway.

Measured on Enkidu (AMD Zen, 16 logical CPUs, WSL2, Ubuntu 26.04) with the server above
(`examples/h3` with `/static/` through `serve_cached`, 1 MiB budget, 4 workers on
io_uring on CPUs 0-3) and h2load in Docker on CPUs 4-15 as HttpArena runs it, 8 s after
a 3 s warm-up, 5 rounds alternating `main` (0dd5671b) and the watch: static-h2
(`-c 256 -m 32 -t 4`) answered 196.3 K to 202.9 K requests a second against 167.6 K to
178.1 K, at 58.1 K server cycles a request against 69.7 K and 1.04 syscalls against
1.79; static-h3 (`-c 64 -m 64`) 88.2 K to 91.8 K against 83.5 K to 88.7 K, ahead in
every round, at 135.7 K cycles a request against 139.3 K. The first round of
goose-http's h2 runs, cold, is left out of their ranges: 173.6 K with the watch, 130.6 K
without. Rechecked after the file's own filesystem check, `statx`, and the budget check
before the watch, the same way with 3 rounds against `main` at `fb145fc9` (`v0.6.2`):
static-h2 209.3 K to 213.4 K against 175.4 K to 182.1 K.

The watch's costs, which the benchmark doesn't exercise:

- Any change in a watched directory, `.` and `/` included, makes every kept answer
  stale, and each file's next request stats it twice and adds the watches on its path
  again. A server whose working directory changes often, as an SQLite database's
  `-journal` made and deleted at each write, or a served directory that takes uploads,
  then pays more a request than one stat, at churn near the request rate.
- A worker that stops watching stats from then on, even when its reason passed, such as
  a directory removed during a deploy. Workers can then differ in cost, with nothing
  reported.
- Watches stay on directories and files renamed out of the path, as with
  `mv static static.old` at each deploy, and their changes keep making answers stale.
  They count toward `max_user_watches`. Closing the instance at a change would drop
  them, but closing an inotify instance waits for the kernel to free its marks, which
  can take milliseconds in the request's turn.
- What `file_stat` keeps, its paths among them, is held apart from the files and bounded
  by the same `budget`, so the two together can reach twice `budget`.

Costs: each worker holds its own copy, since workers share nothing. HttpArena's
requests reach 19 files, 258 KB, so 16.5 MB at 64 workers, and its entry's budget of
1 MiB bounds that at 64 MiB. The workers share one copy since 2026-12-17 (below).
Where nothing watches, a stat per file tried still costs
a path walk: 2 a request on HttpArena's files, 6 K to 17 K kernel cycles a request
more than serving from memory with no check. A copy added beside an original that
doesn't change isn't served until the original changes. An in-place rewrite at the
same size, within one tick of the file system's clock, isn't seen, watched or not; a
replacement by `rename` is.

Rejected: a cache filled once and never checked, which HttpArena's rules and its
staleness probe refuse; checking only the chosen copy, which would keep serving a
stale `.br` after its original is replaced; sending a cached file over several turns,
which needs a count of the responses still reading it, since Goose frees memory only
at scope exit, and so caching files too large to copy whole in one turn;
`inotify` as a source of events in each worker's loop, which would add a descriptor
to every loop (the watch above is read in `serve_cached` instead); and stating relative to a descriptor held on the root (2026-12-11), which keeps
serving the old tree once the root is replaced or a symlink above it is swapped, with no
check cheaper than the walk it saves.

The workers share one copy of each version of a file (2026-12-17). Each worker had
read its files into a buffer of its own, so 64 workers serving HttpArena's 20 static
files held 64 copies of them, 324 KiB each. A table for the process in
`shim/shared.c` keeps a shared blob for each path, of the version that its size,
modification time to the nanosecond, and inode name. A worker whose cache lacks the
version it stated asks the table, under the table's lock, and reads the file into a new
blob only where the table holds another version or none; the new blob takes the old
one's place there, and the last worker that held the old one frees it. A worker's entry
holds a reference to its blob, so a request copies the bytes into its response with
plain loads (`shared_append_held`), with no lock and no count changed. A response
still holds nothing of the cache after its turn. Workers that read one version at once
each read it, and the first to put it wins. `budget` still bounds what each worker's
cache holds. On Tiamat (Ryzen 7 5800X3D, WSL2 kernel 6.18, Ubuntu 26.04), Plod's
HttpArena entry with 64 workers on io_uring on CPUs 0-7, and h2load on CPUs 8-15
requesting HttpArena's 20 static URLs over TLS with `Accept-Encoding: br;q=1,
gzip;q=0.8`, 256 connections, `-m 32`, 8 s, 4 runs each, alternated, a fresh server
each: the cgroup's memory at its peak, less inactive files as `docker stats` counts
it, 212.7 to 223.4 MiB against 233.4 to 242.5 MiB, at 420.1 K to 425.1 K requests a
second against 402.3 K to 421.3 K. Rejected: `http.store`, which is frozen at startup
and can't follow the disk.

The workers share one inotify instance (2026-12-17), which replaces the instance a
worker above. `fs.inotify.max_user_instances` is 128 by default for each user, and a
container's root shares the count with the host's root daemons, so a server of 64
workers, or two of them, could run out; each worker without an instance then stated
its files at every request, which nothing reported. The first worker to call
`serve_cached` opens the instance, the workers add their watches to it, and the last
loop to return closes it. Each worker learns of a change through an epoll instance of
its own that holds the inotify descriptor: the kernel marks it ready in every worker's
before the write or rename that caused the change returns, so a request received
before the wait returned still gets the new bytes, which a watcher thread couldn't
promise (above). A pass where nothing changed costs an `epoll_wait` that finds
nothing, on a descriptor no other thread uses, and a load of the process's generation.
A worker that finds the descriptor ready moves the generation on and then reads the
queue empty, so a worker that finds it emptied finds the generation moved. The
watches count once for the process toward `max_user_watches`, not once a worker. A worker
that can't join, or whose watch runs out of `max_user_watches`, has the process print
one line to stderr, once, with the error. On Tiamat (as above), Plod's HttpArena entry
with 64 workers on io_uring on CPUs 0-7, its files in a directory with no symbolic link
on the way, and 100 K static-h2 requests as above, counted with `strace -c -f`: with
`max_user_instances` at 40, the workers before held 30 instances and made 0.84 `statx`
a request, the others stating each file; one instance made 0.002, and none at all
(the limit at 1) 1.76, with the line on stderr. At the default limit, 3 runs each,
alternated, a fresh server each, 8 s: 322.5 K to 326.5 K requests a second at 10.66 to
10.75 µs of the server's CPU a request, against 321.6 K to 329.8 K at 10.68 to 10.85 µs
before.
Rejected: each worker reading the shared instance once a pass, which has every pass of
every worker take the instance's locks and its file's count, lines that 64 cores would
pass between them.

## Shared blobs carry one message to many workers

Decided 2026-10-28, for Campfire's cable fan-out.

A program that sends one message to many connections on several workers can put it in a
shared blob (`shared.goose`, `shim/shared.c`) and mail each worker its handle instead of
the bytes. A blob is a refcounted, immutable byte string in one process-wide table;
`send_shared` copies a range of it into the connection's output.

- The bytes cross threads once, not once per worker, and a box's slots hold handles, so
  they stay small whatever the message's size.
- A handle is a slot and a generation, as `handle.goose`'s: the last release advances
  the generation, so a stale or forged handle is refused rather than read. Each slot
  packs its generation and count in one atomic word, so a retain or release is one
  compare-and-swap, and a lookup takes no lock; the table grows in chunks that never
  move.
- A program that never calls `shared_put` pays nothing: the table is empty and nothing
  on the request path looks at it.

Why: Campfire's broker copied each publication into every reader's delivery mail. With
the body put once and described by handle, its 64-reader fan-out rose from 1,905 to
2,871 messages a second, and CPU per message fell 40%, together with two changes of its
own that coalesce frames (once-campfire-goose `9542706`, M1, Docker's arm64 VM, 3 rotated
rounds).

Rejected: copying into each worker's box, which sizes every slot for the largest message;
and a pointer with no generation, which a use after the last release reads.

## Shared blobs' free list behind a mutex, not a spinlock

Shared blobs (`shim/shared.c`) are found through a slot table whose lookups take no lock;
only the free list does, for a few instructions at a put and at a last release. That lock
is the platform's mutex, as `mail.c`'s. Uncontended, a mutex and a spinlock each cost one
atomic. Contended, a program often runs more threads than cores (Campfire runs four
workers, its broker and a checkpointer on four CPUs), and a spinning waiter whose holder
was preempted burns its whole time slice; a new chunk's `calloc` and page faults, once
per 4096 slots, also run under the lock. A mutex sleeps instead.

Rejected: a bare spinlock (the first version); and a spinlock with `pause`, a bounded
spin then a yield, and chunks allocated outside the lock, which keeps a fast path no
profile asked for, at a couple of lock operations per published message.

## Shared ranges go out from their blobs

Decided 2026-10-28, for Campfire's cable fan-out.

`send_shared` on a plain socket doesn't copy the range into the output. The loop records
it, retained, at its offset in the write buffer, and sends the buffer and the ranges
together: one `sendmsg` of up to 64 runs on epoll, and a ring send that holds the
ranges' references until its completion, or the connection's close, on io_uring, the
emulated ring, and IOCP, where it's a `WSASend` of up to 64 buffers (2026-10-30). Only
what the socket doesn't take is copied, into the connection's pending output, as
before.

- The loop names its write buffer when it gathers, and `shared_defer` defers only into
  that buffer: a handler that builds a `Reply` around a buffer of its own, as Campfire
  does for a deferred POST, gets the range copied there. h2 and TLS output, which go
  through other buffers or need contiguous plaintext, copy.
- Deferred bytes count toward `Config.write_buffer` before each body piece and `MORE`,
  so a handler that defers at each `MORE` is flushed as one that copies is.
- Gathering is on only while a loop drives a connection, and every range is settled or
  handed to a ring send before the turn ends, so none outlives its connection.
- Traffic that never calls `send_shared` pays a thread-local load before each body piece
  and `MORE`, and the epoll loop's `shared_pending` checks around a send.

Why: each of Campfire's readers copied every message body into its output. Sent from the
blob, its 64-reader fan-out rose 19% with 11% less CPU per message (M1, Docker's arm64 VM,
3 rotated rounds), and with its per-worker delivery 4,177 against 3,796 messages a second.

Rejected: deferring into any `Reply`'s buffer by offset, the first version, which put the
ranges in the loop's output at another buffer's offsets when a handler's buffer wasn't
the loop's. `MSG_ZEROCOPY` wasn't tried.

## A worker has an address of its own, and wakes its exchanges locally

Decided 2026-10-28, for Campfire's cable fan-out; local wakes go right after the
worker's mail since 2026-10-29.

A worker's box has one key past its connections' slots, `worker_address()`, whose mail
calls the handler with `WORKER`. `wake(to, tag)` from the worker that owns `to` queues
the wake in the loop instead of the box, and the loop delivers it once the call that
asked returns, right after the worker's mail or at the end of the pass.

- A publisher mails each worker once, not one exchange per worker chosen to stand for
  it, so nothing has to hand that role on when the exchange ends.
- A wake to one's own exchange needs no slot, so the box is sized for the publisher's
  mail alone. It is checked as a send is, against the live key, and the loop checks
  the whole key again when it delivers.
- Programs that never call `wake` pay a length check per pass.

Why: Campfire's broker had mailed one representative connection per worker, which
then kicked the others through the box. With worker addresses and local wakes, and
the empty-socket recv skip, its 2,000-reader saturated fan-out rose 11% with 7% less
CPU per message, and the box shrank from 2,048 slots to 512. Delivering the wakes
right after the mail cut its 64-reader delivery p99 from 8.26 to 4.14 ms (5800X3D,
once-campfire-goose `a62f2f8` and `d1e12a1`).

Rejected: waking through `mail_send` to one's own box, which needs a slot per wake;
and delivering wakes only at the end of a pass, which left them behind every other
event in it.

## A wait may hold for more completions, behind `Config.ring_batch_us`

Decided 2026-11-12, for Plod's $12 Server Challenge entry (Plod's task 063).

With `ring_batch_us` above 0, an io_uring wait that would block first waits for a
pass's 256 completions, up to `ring_batch_us` and never past the timeout the loop
passes, which ends at the next timer. Only if that brings none does it wait for the
first as before, so an idle worker pays two enters a wake. The default, 0, keeps one
wake per completion. The emulated ring and IOCP ignore it.

Why: at a few thousand requests a second over thousands of connections, each
request woke the worker on its own. The entry on one process, Docker's arm64 VM on
an M1 Pro (Linux 7.0), 1 CPU, 4,000 k6 users at the challenge's think times divided
by 20, about 6,500 requests a second: at 1,000 µs, `io_uring_enter` calls fell from
1.14 to 0.11 a request and context switches from 0.38 to 0.11 (`perf stat`, 20 s).
CPU a request fell in each of three alternating rounds, by 3.4, 2.9, and 7.4 µs
(31.6 against 35.0 µs at best). A request waits up to `ring_batch_us` longer at low
load, so it stays off by default.

Rejected: Linux 6.12's minimum wait (`IORING_ENTER_EXT_ARG` with `min_wait_usec`),
which does it in one enter, but the kernels goose-http serves include 6.8; and a count
of completions to wait for beside the time, which the pass's size already sets.

## Direct descriptors and rings past the first, behind `Config.ring_direct`

Decided 2026-11-12, for Plod's $12 Server Challenge entry (Plod's task 063).

With `ring_direct`, the io_uring loop accepts each connection into a slot of its ring's
file table and receives, sends, splices, shuts down, and closes it there as a fixed
file. A table holds `RLIMIT_NOFILE` slots, so when the accepting ring's slots are
taken, accepts move to a ring with a quarter of its slots free, or to a new one, up to
16 a worker, and past that to any with a slot free. Ring 0 waits; the others submit
and collect in the same `ur_wait` without waiting, and share one eventfd that ring 0
polls, which the kernel signals when work reaches a ring that had none queued. All of
it is in `shim/uring.c`: Goose sees a connection's fd as a flag bit, its ring, and its
slot, and `net_close`, `net_peer`, and `net_shutdown` route such an fd to the thread's
ring.

- Accepts are single-shot, 32 a listener in flight, as only they give the peer's
  address, which the slot keeps for `http::peer`. Each accept counts against its
  ring's slots from when it's queued, so a table never fills under an accept.
- At full tables a listener's accepts stop with none in flight, as only an accept's
  completion queued the next. A direct close queues them again, starting at the next
  listener each time, so that one listener's clients don't take every slot that frees,
  and a cancel at `max_conns` that finds none in flight ends the accept itself: without
  either, the listener took no client again (2026-12-26).
- `send(2)` can't reach a direct descriptor, so a send of 64 KB or more queues as a
  smaller one does.
- A cancel of a connection's tag goes to every ring, as the tag doesn't say which.
- A close waits for the connection's shutdowns in flight. The kernel runs a shutdown
  from io-wq and finds a fixed file by its slot only then, and frees a closed slot to
  the next accept first: a shutdown queued before the close hit the next connection
  in that slot, which h2spec's TLS run showed as an EOF in 23% of runs (2026-11-12).
- The emulated ring and IOCP ignore the setting: their connections stay plain
  descriptors, as outbound sockets on every ring do.

Why: the challenge's box gives a process 65,535 descriptors, and every client holds
a connection, so the entry ran a process per 64,000 connections. With 3 processes,
SQLite's page cache was thrown away at nearly every read, as each process's commits
change the WAL the others read: 42.0 to 42.7 µs a request against 21.4 to 22.0 for
one process with direct descriptors, batched waits, and exclusive locking (Docker's
arm64 VM on an M1 Pro, Linux 7.0, 1 CPU, 4,000 k6 users, two runs each). At 4,000
connections, direct descriptors cost nothing measurable: 21.4 µs in each of three
alternating rounds against 21.1 to 22.8 without. With `RLIMIT_NOFILE` at 512, the
same load ran on 8 rings with no failed request, and the process held 16 descriptors;
each extra ring adds an enter a pass, 2 µs a request at 8.

Rejected: `IORING_OP_FIXED_FD_INSTALL` or `getpeername` for the peer, which need a
free descriptor, the one thing a full table lacks; one process per 64,000
connections, the cache cost above; and registering accepted plain descriptors into
the table, which still needs a free descriptor per accept.

A wait reaps its rings starting at the next one each call, so that one ring whose
completions fill a pass doesn't keep the others' waiting (2026-11-14).

## A receive that found no buffer waits for one

Decided 2026-11-14, for Plod's $12 Server Challenge entry (Plod's task 063).

A multishot receive that ends with `ENOBUFS` isn't queued again in the same pass. The
loop keeps its connection's tag in a queue, and at the end of each pass queues those
connections' receives again, oldest first, through `ring_recv_spare`, which queues one
only while the connection's ring will have a provided buffer free for it at the next
wait, beside one for each receive queued since the last by either call. On io_uring that is the
larger of the buffers given back since the last wait and `ring_buffers` less the
completions not yet reaped, since the loop gives each buffer back in the pass that
reaps it and the kernel, with `IORING_SETUP_DEFER_TASKRUN`, fills none between waits.
The emulated ring and IOCP count their free buffers. A receive that ends otherwise,
as after a cancel, takes the same queue. A new connection's first receive, and one
queued again after a stall or a wait, still go at once: each comes from its own
connection's event, once. They count against the buffers free, so a receive queued
from the queue finds its buffer: the kernel issues the receives queued at a wait
before receives already armed take buffers. One that failed again would go to the
queue's end, behind every connection that found no buffer since.

A connection in the queue has no receive queued, so a close, the sweep's timeouts,
and a stop treat it as any connection that isn't reading, and its entry is dropped
once its tag no longer matches.

Why: with more connections sending in one pass than a ring has buffers, each receive
queued again at once failed again at once, and the failures filled each pass of 256
completions. 400 connections each sending a request at once, 50 rounds, 4 buffers,
one worker (WSL2, Linux 6.18): 11.2 to 13.8 `ENOBUFS` completions a request and 12 to
16 completions in all before, against 0.86 to 0.92 and 2.9 after, plain and with
direct descriptors.

Counting only its own receives, `ring_recv_spare` let new connections' first receives,
queued earlier in the pass, take the buffers it had counted on: while 20,000 users
connected, about 1,000 a second of the receives it queued failed again and went to the
queue's end, and the slowest request waited 4.0 to 5.7 s. Plod's $12 entry, 64 buffers,
k6 at 20,000 users against a server held to 0.4 CPU, four runs, four, and two (Ryzen 7 5800X3D,
WSL2, Linux 6.18): 10,864 to 10,990 req/s, slowest 1.5 to 2.4 s, and 34.2 to 34.7 µs a
request with receives queued again at once; 11,567 to 11,687, 4.0 to 5.7 s, and 32.2 to
32.5 counting its own; 11,669 to 11,728, 1.40 s, and 32.1 to 32.2 counting all.

Below capacity it costs nothing measurable: against `v0.5.19` at the default 64
buffers, `bench/run.sh`'s ten cells, Plod's HttpArena profiles, 36 runs each of
`async`'s 32,000 connections, and IOCP under `bench/oha.sh` stayed within their runs'
spread (2026-11-14, [results](results.md#2026-11-14-the-re-arm-against-v0519-below-capacity)).

Rejected: parking in the shim, which a receive's completion can't do, as it gives the
tag but not the socket; and a fixed number of receives a pass, which still fails
those beyond the buffers free.

## Only a stream's progress keeps an h2 or h3 connection

Decided 2026-12-10.

An h2 connection's deadline is `idle_ms` from the last time one of its streams moved:
the preface, a HEADERS frame's bytes or a DATA payload taken, or a HEADERS or DATA frame
written. `h2_answer` returns whether a turn moved a stream, and only that moves the
deadline, on both loops. PING, SETTINGS, PRIORITY, WINDOW_UPDATE, empty frames, and
CONTINUATION don't, so a header block has `idle_ms` from its HEADERS to arrive whole.
`write_ms` no longer applies to h2. An h3 connection past its handshake closes with a
CONNECTION_CLOSE of `H3_NO_ERROR` once no request stream has moved for 30 s: a
HEADERS frame whole, new bytes of a body, or bytes out acknowledged. Its QUIC idle
timeout stays as RFC 9000, section 10.1, has it, restarted by every packet; the stream
time is one `i64` in its `H3Conn`. A stream that waits (`later`) still has its own limit: on HTTP/3, as on h2, a
connection whose exchange waits isn't closed for it, and one of its streams whose
response stalls is reset alone. TCP needs nothing more to stay open; QUIC's idle
timeout does, so such a connection sends PINGs, which a client that's gone doesn't
acknowledge.

Until 2026-12-10 any bytes in or out moved an h2 connection's deadline, and every h3
packet its idle timeout, so a client that sent a PING a minute kept a connection
forever, whatever its streams did. A stream past the 8 KiB that a body may gather into
the read buffer calls `REQUEST`, and `http::gather` then promises the whole
Content-Length: 64 h2 streams that each sent just over 8 KiB of a 1 MiB body held the
worker's 64 MiB gather budget for as long as the PINGs came, and every gathered body on
the worker got 503. A client with a window of 0 kept its responses queued the same way,
since `write_ms` timed only bytes the socket hadn't taken, as did a header block sent a
byte per CONTINUATION.

`write_ms` goes for h2 because the deadline is moved only at a stream's move: a deadline
of `write_ms` set while output waited would stay that short once the output drained,
and an idle connection would close at `write_ms` after a long response rather than at
`idle_ms`, unless the time of the move were kept. For a client that
stops reading, see [a later
decision](#an-h2-response-has-idle_ms-for-the-socket-to-take-some-of-it). Since
2026-12-21 `write_ms` applies again to a stream that flow control holds, as a limit of
the stream's that doesn't touch the connection's deadline
([decision](#an-h2-stream-that-flow-control-holds-for-write_ms-is-reset)).

Rejected: a time limit of its own for each stream, which needs a field in each stream
and a timer, where a stalled stream of a connection whose other streams move is real
work by the same client; and counting a CONTINUATION, which lets one header block take
`idle_ms` a byte.

## A gathered body is promised its bytes as they arrive

Decided 2026-12-10. Replaces, of [the gather budget counts bytes promised, and refuses
at admission](#the-gather-budget-counts-bytes-promised-and-refuses-at-admission), a body
admitted at its head.

`http::gather_head(g, req)` promises a body's run its rebuilt head alone, and
`http::gather_piece(g, data, limit)` promises the body's bytes as they arrive, for
`gather`, a WebSocket's held message, and a framework's runs alike: a piece that takes
the run past its promise grows the promise to twice what it was, or to what the run
then holds if more, and never past `limit`; where the budget has no room for that, to
what the run holds. `gather_piece` returns the status to answer: 200, 413 past
`limit`, or 503 where the budget can't hold even what the run would hold. `gather`
answers the 503 with `Retry-After: 1`, gives the run back, and closes the connection,
as at the head; a WebSocket closes with 1013. On
h2 the 503's END_STREAM is followed by RST_STREAM with NO_ERROR, as for any response
that ends before its request; HTTP/3 now sends STOP_SENDING with `H3_NO_ERROR` there
too, where it had read the rest of the request and dropped it. A Content-Length body's
run grows as a chunked one's does, rather than being placed whole at the head.

Until 2026-12-10 a body was promised its whole Content-Length, or `limit` for a body
whose length comes only at its end, before any of it arrived. On HTTP/1.1 only
`body_ms` between pieces bounds a body, so about 64 connections that each announced
1 MiB and sent a byte every few seconds, or 4 at a limit of 16 MiB, held a worker's
64 MiB budget, and every other body the worker gathered got 503. On h2 and HTTP/3 one
connection did the same with 64 streams that each sent just over 8 KiB of a 1 MiB body,
for as long as any of its streams moved. Now a body holds at most twice what it has sent.

The trade-off is the one the earlier decision rejected: a body can be refused partway,
after the client has sent part of it. But `gather` already refused partway, with 413
for a chunked body past `limit`, and a 503 costs the client the same partway as at the
head. A body's run can be up to twice its size before `END`, where a Content-Length
body's was exact.

The rule lives in `gather_piece` so that every caller of `gather_head` and
`gather_piece`, a framework's as well as `gather`, grows the same way: a framework that
kept the whole-body promise would leave its program pinnable as before. So
`gather_head` lost its `limit`, `gather_piece` gained one and returns a status where it
returned a bool, and a framework answers 413 and 503 as `gather` does. A run promised
its most up front with `gather_promise`, given that most as `limit`, never grows, as
before.

Rejected: keeping `gather_head`'s promise of the whole body for frameworks, with the
growth in `gather` alone, which left a framework's gathered bodies open to the same
pinning; and capping a Content-Length body's promise at its length rather than at
`limit`, which needs a field in `Gather`, as nothing at `BODY` carries the length; the
promise stays within twice what the run holds either way, and the loops deliver no
byte past the length.

## h2 and HTTP/3 send a response's trailers

Decided 2026-12-10. Reverses, for response trailers, task 018's scope, which left
gRPC out.

`http::end(out, trailers)` on an h2 or HTTP/3 stream writes the trailer lines after the
body, as a chunked HTTP/1.1 response has them, and marks where they start with the
stream's framing, `Framing.Trailers { at }`, which takes no more room than
`Framing.Length`. The h2 driver holds the lines in the stream's `head`, idle once
HEADERS went, and sends them as a HEADERS frame with END_STREAM where END_STREAM would
otherwise go, on the last DATA or on the response's HEADERS. It encodes the block as it
writes the frame, so the client reads the HPACK table's changes in the order they were
made, and a change invalidates the kept head blocks as any other does. HTTP/3 queues
the trailers' HEADERS frame after the DATA; its QPACK has no dynamic table, so there
the order can't matter. gRPC needs this: it sends `grpc-status` in trailers after the
response's DATA, and a client takes a response without it for a failure.

The handlers' API doesn't change: `end` already took trailers, and dropped them on h2
and HTTP/3. HTTP/1.1 pays a length check in `end`; an h2 response without trailers
pays a check of its framing in the driver and of `head`'s length where END_STREAM
goes, 0.65% more instructions a request on `bench/gate.sh`'s h2c scenario (the median
of 3 runs of 1,000 requests at each revision, one worker, Docker on an M1 Pro, kernel
7.0.14-linuxkit). The trailers' encoding is a function of its own, `h2_write_trailers`:
written out in the driver's `local_end`, where h2c never runs it, it took a single
run's difference from 0.47% to 0.94%.

Rejected: a field in `Stream` or `Reply` for the trailers' offset, which every
HTTP/1.1 exchange would carry; and encoding the trailers at `end`, where a closed
window can hold them behind other streams' HEADERS encoded later, so the client would
read the table's changes out of order.

## One port serves HTTP/1.1 and h2c with prior knowledge

Decided 2026-12-10. Replaces [several
listeners](#a-loop-takes-several-listeners-each-with-its-own-mode)'s "There is no
detection of the preface on an HTTP/1.1 listener."

A plaintext HTTP/1.1 listener also serves h2c with prior knowledge (RFC 9113 §3.3): a
connection whose first bytes are HTTP/2's preface, in one read or several, goes to the
h2 driver with the bytes already read, as it would on an h2c listener. HttpArena's gRPC
profile sends h2c to port 8080, an entry's HTTP/1.1 port.

Detection is implicit, with no listener mode or setting, since a client's first bytes
already say which protocol it speaks. The HTTP/1.1 parser refuses the preface's request
line, `PRI * HTTP/2.0`, with 505, so `answer` compares the connection's bytes with the
preface only there, before its first request, and a request that parses pays nothing.
The epoll loop then allocates the h2 state in `go`, where it does for h2 that ALPN
chose. The io_uring loop does it in `feed`, which also serves its emulations and IOCP,
at the cost of one compare of the connection's state per receive: in `pump`, the
hand-off would add `pump_h2`'s captured state to the arguments of every call. TLS
listeners don't detect the preface, since ALPN chooses h2 there. On an HTTP/1.1 port,
an invalid preface gets HTTP/1.1's 400, so h2spec runs there without its test 3.5/2.
`bench/gate.sh` found no cost: every scenario took 0.04% to 0.41% fewer instructions a
request (the median of 3 runs of 1,000 requests at each revision, one worker, the
epoll loop, Docker on an M1 Pro).

Every listener may now carry h2 streams, so a loop with a box (`Config.mail_slots` and
`Config.max_waiting`) always keeps their live entries (`h2_live_keys`): about 8 MB of
address space at the default `max_conns`, zeroed by `calloc`, so its pages are committed
only as streams use them. Two keys a slot, since 2026-12-20, make it about 16 MB.

Rejected: a listener mode or setting for it, another name a porter would learn; and
`Upgrade: h2c` (RFC 7540 §3.2), which RFC 9113 removed.

## A worker remembers the last field block it accepted

Decided 2026-12-10, task 071.

`parse` keeps, in a worker global (`http::fields_memo`), the last field block of up to
256 bytes, blank line included, that it accepted, with the HTTP minor version and what
it found: the body's length, chunked, Expect, keep-alive, and the field count. A
request whose block starts with those bytes, at that version, ends where it did, and
takes them, with its fields sliced from its own buffer. What `parse` checks in the
fields depends only on their bytes, the version, and the caller's body and field
limits, which a reuse checks again; a refused block is never kept. The request line is
parsed every time.

A global is each worker's own copy (spec §11.2), as `serve_cached`'s cache is, so the
memo adds no field to a connection, `Reply`, or `Config`. One per worker suffices
because a worker's clients mostly send one block, request after request.

Rejected: a memo per connection, which every connection would carry.

## io_uring keeps a connection's sends by its slot

Decided 2026-12-11, task 073.

`shim/uring.c` keeps each connection's queued sends and generation in a record
indexed by the connection's slot in the loop, the low 32 bits of its tag, which
`ring_send` and `ring_close` take. It indexed them by fd number. fd numbers are the
process's, so each worker's table grew to the highest fd any worker held: every
connection cost 24 bytes in every worker's table, 1.5 KB at 64 workers. A worker's
slots are its own and dense, so its table now grows only with the connections it
holds. HttpArena's connections-1m profile scores memory per connection.

`ring_close` takes the connection's tag and whether its receive is queued, since the
shim needs the slot on every close and still cancels the receive only when one is
queued. A stale send's completion after the slot's next connection takes it sees
another generation and touches nothing, as a reused fd's did. A direct descriptor's
shutdowns in flight, which hold its close back, are counted with its peer address,
per ring and direct slot, since `net_shutdown` and `net_close` have only the fd.
`net_close` on a direct fd, which the loop uses only once it stops, leaves the
connection's sends to `ring_destroy`, as it always has for a plain fd.

Measured on Tiamat (Ryzen 7 5800X3D, WSL2 kernel 6.18.58.1, Ubuntu 26.04): Plod's
HttpArena entry (Plod `b6dbb845`) built natively against goose-http `a558e9e4` and
this change, 16 workers on CPUs 0-15, each N a fresh server in its own cgroup. A
Python client opened N keep-alive connections, sent one GET on each, read the
answer, and held them idle; the numbers are the cgroup's `anon` growth from the
idle server to N held. Plain is two passes each, which agreed within 0.5%; TLS
(TLS 1.3, ALPN http/1.1) is one.

| | Before | After |
|---|---|---|
| Plain, 10,000 connections | 1,733 B a connection | 941 B |
| Plain, 100,000 | 988 B | 517 B |
| Plain, slope from 10,000 to 100,000 | 905 B | 470 B |
| TLS, 20,000 | 4,564 B | 3,966 B |
| TLS, 60,000 | 4,092 B | 3,695 B |

The cgroup's total, kernel memory included, fell by 418 B a connection on the plain
slope (4,779 B to 4,361 B).

Rejected: shrinking the fd-indexed table's record, which keeps its growth with the
process's fd numbers and the worker count.

## A route's literal segment is compared as the path is read

Decided 2026-12-11.

`matches` compares a pattern's literal segment with the path byte by byte, decoding an
escaped unreserved byte as `same_segment` does, and stops at the first byte that
differs. It finds the end of the path's segment only for `:name` and `*name`. It
found that end first for every segment, so every route a request tried scanned the
path's segment before comparing a byte. A program's routes are tried in order, so
the routes before the one that matches are rejected for every request: Plod's gRPC
entry tries 18 routes before `GetSum`, whose first segment is 26 bytes. On HttpArena's
unary-grpc profile the change cut 26% of the server's cycles a request and added 30%
to its rate ([results](results.md#2026-12-11-the-routers-literal-segments-on-httparenas-unary-grpc)).
What a route matches is unchanged.

## h2's older heads and requests take a run that grows

Decided 2026-12-13, task 079.

An h2 connection keeps the heads and requests it saw before the last, for
`h2_head` and `field_block` to reuse their blocks, in a run of the worker's spill pool
each. The run grows by doubling as the connection keeps more, up to 23 heads of 320
bytes or 7 requests of 256, and goes back to the pool as the connection closes. The
last head and the last request, which the common case of one repeated exchange takes,
stay inline. Fixed arrays for all of them cost 11 KB of every connection's 31 KB,
whether or not its heads varied: an idle h2c connection now costs 20.6 KB, and
baseline-h2c at 4,096 connections 31% less memory. A connection that keeps a static
site's 20 heads holds what it did, and static-h2's rate stayed within its spread
([task 079](../tasks/079-connection-memory.md#the-replay-in-a-run-that-grows-2026-12-13)).

Rejected: a worker's store of heads that every connection's kept blocks point into.
A head's text is the same on every connection, but its block depends on the
connection's HPACK table, so each connection still keeps its blocks, and the store
needs eviction and a generation that each kept block checks; the run is the least
machinery that makes a connection pay for what it keeps.

## HPACK tables take a run that grows

Decided 2026-12-13, task 079.

An HPACK table keeps its entries in a run of a slice pool, `hpack_runs`, one for each
thread: a ring of entries, then their names and values. The first run holds 8 entries
and 256 bytes, what h2load's request fields and this server's response fields take,
and the run doubles as the table needs, up to 128 entries and 8 KB, twice the
4,096-byte table. The live bytes move to the front only while they then fill half the
run or less, so each byte added moves at most once on average, as with the fixed
buffer. The table's owner gives the run back with `hpack_free`, which `h2_release`
calls. The fixed tables were 18 KB of every h2 connection's 20.6 KB, though a
connection's tables held a few hundred bytes. `H2Conn` is now 2.8 KB, and an idle h2c
connection 3.7 KB, from 20.5 KB against `1094bf6b`, this step alone
([task 079](../tasks/079-connection-memory.md#hpack-tables-in-runs-that-grow-2026-12-13)).

The pool belongs to `http.hpack`, so `hpack_decode` and `hpack_encode` keep their
parameters and the module needs nothing of the package's other files. The spill pool
that h2's other runs use would have needed a pool parameter on each of them and on h2's
head encoding.

Rejected: a small inline table that moves to a run when it fills, which needs two
layouts and a branch on every entry read for a few hundred bytes a connection; and
advertising a smaller `SETTINGS_HEADER_TABLE_SIZE`, which a client's first block may
ignore before it sees the settings, and which compresses less.

## The program names the field its proxy writes

Decided 2026-12-16.

`http::client` and `http::forwarded_client` take the name of the field that the trusted
proxies write, `X-Forwarded-For` by default, and read no other. A proxy that writes one
of `X-Forwarded-For` and `Forwarded` usually passes the other on as the client sent it,
and a request doesn't show which one its proxy wrote, so only the program can say. The
cost is that a program behind a `Forwarded` proxy must name it, or it sees the proxy's
address.

Rejected: an order of precedence between the two, which trusts the client's field behind
one kind of proxy or the other; refusing a request whose fields disagree, which turns
away users whose own proxy sent a stale `Forwarded`; and taking the peer's address when
they disagree, which lets a client appear as the proxy.

## HTTP/3's receive windows grow with what the client sent

Decided 2026-12-16; first windows raised 2026-12-16.

A client may first send 1 MiB on a stream and 2 MiB on a connection, and then what it
was first allowed and twice the bytes taken from it, up to 1 MiB and 16 MiB
(`h3_window`). A stream's bytes are kept in one run that reaches to the furthest byte
received, so the windows bound what a connection holds, and growing them with the bytes
taken makes that follow what its client has sent. Twice those bytes stays ahead of a
client's slow start.

A connection's client can make it hold 2 MiB before sending that much, against 16 MiB
with fixed windows. The first windows were 128 KiB and 256 KiB. On a connection whose
congestion window was already large, an upload then waited a round trip for each growth
of its stream's window: with `h2load` over HTTP/3 on Linux, 900 KB at a 100 ms round
trip took 336 ms where fixed windows took 159 ms, about 1.2 round trips more at 10 ms
and 1.8 at 50 and 100 ms. 512 KiB and 1 MiB still cost 900 KB 37 ms at 50 ms, and 1 MiB
and 2 MiB matched fixed windows in every case. A new connection, 20 KB bodies, small
requests, and server RSS showed no difference.

Bytes that a RESET_STREAM or a stopped stream skips give credit back but widen nothing,
since the client never has to send them.

Rejected: keeping out-of-order bytes in pieces, which the HTTP/3 layer, reading each
stream as one slice, would have to join; smaller fixed windows, which slow every
large upload; and first windows of 128 KiB and 256 KiB, for the round trips above.

## A wait runs the kernel's deferred work past its cap

Decided 2026-12-16, for Plod's HttpArena entry (`async`).

With `IORING_SETUP_DEFER_TASKRUN`, a receive's data reaches the ring only as deferred
work that the worker runs when it enters the ring, and since Linux 6.10 an enter runs at
most 20 such items (`IO_LOCAL_TW_DEFAULT_MAX`) and leaves the rest for the next. So
before reaping a ring, `ur_wait` enters it again, with `IORING_SETUP_TASKRUN_FLAG` set,
while the kernel says work is left, the last enter added at least 20 completions, and
the pass has room for more. The extra enters stay inside `ur_wait`, so the kernel
still fills no buffer between waits, as `ring_recv_spare` relies on.

Why: at HttpArena's ratio, about 500 connections a worker below saturation, a quarter
of the server's sockets held an unread request at any moment, and the workers idled a
third of the time. Plod's entry, 8 workers on CPUs 8-15, wrk with
4,000 connections on the other 8, `GET /delay/10`, 8 s (WSL2, Linux 6.18, Ryzen 7 PRO
6850U): 241,000 to 247,000 requests a second before, 347,000 to 351,000 after; latency
fell from 16 ms to 11 ms, and CPU a request from 21 to 18 µs.

Saturated, at 30,000 connections, and on `/baseline11` and `/json/50` at 512, it changes
nothing measurable.

Since 2026-12-18 the enters also stop once the ring holds as many completions as it has
provided buffers (`ring_buffers`, 64 by default), so a pass reaps before the ring's
receives use up its buffers. Unbounded, a pass at many connections a worker ran the
buffers dry: each receive that found none completed with `ENOBUFS` and waited to be
posted again. Measured on Enkidu, goose-http's `build/server` with 4 workers on CPUs
0-3 and the load on CPUs 4-15, 10 s runs:

- echo-ws, gcannon `--ws -p 1`, 1,024 connections (256 a worker): unbounded, 1.00
  `ENOBUFS` completion and 3.0 completions a message; bounded, 0.001 and 2.0, the same
  as without the loop. The rate, 147,000 against 150,000 messages a second, was within
  noise, the client probably the limit. On the board, echo-ws at 16,384 connections (256
  a worker) fell from 4.146M to 3.81M with about 13% more CPU a message after this
  entry's change, while 512 and 4,096 connections held steady.
- `/delay/10`, wrk at 2,000 connections, 2 rounds of 8 s: 116,000 and 121,000 requests
  a second unbounded, 127,000 and 127,000 without the loop, 126,000 and 126,000 bounded,
  so the bound keeps what the loop gave.
- A `ring_entries` of 4,096 changed nothing.

Rejected: `IORING_SETUP_COOP_TASKRUN` instead of `DEFER_TASKRUN`, which reached
318,000 to 336,000 but lets the kernel fill buffers between waits, which the receive
accounting would then have to allow for; and entering again while the kernel says work
is left with no other bound, which under load waits for the traffic to stop and fell to
7,000 requests a second.

## An h2 burst is sealed in pieces and sent whole

Decided 2026-12-17, for Plod's HttpArena entry (static-h2 at 64 workers).

On `serve`, an h2 connection holds a new stream back while the write buffer holds what
the pass has room for, so the driver answers a burst of streams a piece at a time. Over
TLS a piece is 64 KiB, which the loop seals after what the pass has sealed already; it
sends once `Config.h2_pass` is sealed or the burst is answered. The loop goes on with
the burst while the socket takes each send whole: `ur_send` then returns 1, and
`Config.max_queued` doesn't count that send. A connection with sends waiting gets what
`Config.max_queued` leaves, as before. `serve_epoll` is unchanged.

Since 2026-12-17 the pass follows the worker count: `Config.h2_pass` 0, the default, is
2 MiB over the workers, from 64 KiB to 1 MiB in whole 64 KiB pieces, so 1 MiB up to 2
workers, 256 KiB at 8, and 64 KiB from 32; another value fixes it. Each pass of a burst
but the last goes with `MSG_MORE`, and inside `ur_send` at any size
(`ring_send_pass`), and the burst's last pass pushes what the kernel held back. With
`MSG_MORE` a piece's short last segment waits for the next piece, and no pass, however
small, falls into the ring's copy. Why: the passes together are what the workers pass
through the shared L3 at once. HttpArena's board, a Threadripper 3995WX at 64 workers,
has 16 MiB of L3 a CCX for 4 cores, and its leaders send 16-64 KiB at a time; at 1 MiB
passes, 8-13 µs of Plod's 60 µs a static-h2 request went to h2's own memory traffic
(the board's results against its leaders, 2026-12-17). A fixed pass suits one worker
count: 1 MiB is the cheapest at 1 worker, where the earlier measurements below favored
it, and the most expensive at 64.

Measured on Enkidu (Ryzen 7 PRO 6850U, 8 cores and 16 threads, 16 MiB of L3, WSL2,
Linux 6.18), 2026-12-17: Plod's HttpArena entry (Plod `v0.5.28`) built against
`4cae4aaf` and the change, alternating, a fresh server each run, 3 runs of 8 s a cell;
static-h2 with h2load `-c 256 -m 32 -t 8` and HttpArena's URIs and `Accept-Encoding`,
static-tls and baseline with wrk `-t8 -c256`, the load on the CPUs the server doesn't
use. 8 workers ran on both threads of 4 cores, as on the board, and 16 on the same 8
CPUs. Cycles are user and kernel, a request (task 072 has the rest):

| Profile, workers | Pass | Rate, before | After | K cycles a request, before | After | DRAM fills a request, before | After |
|---|---|---|---|---|---|---|---|
| static-h2, 1 | 1 MiB | 97 K | 95-97 K | 37.4-37.7 | 37.6-37.8 | 31-33 | 31-35 |
| static-h2, 2 | 1 MiB | 160-163 K | 162-164 K | 39.0-39.7 | 38.6-39.5 | 34-35 | 33-40 |
| static-h2, 8 | 256 KiB | 226-230 K | 233-235 K | 65.3-65.7 | 65.1-65.5 | 193-201 | 148-156 |
| static-h2, 16 | 128 KiB | 219-221 K | 222-228 K | 69.1-70.4 | 67.6-70.9 | 280-298 | 147-194 |
| static-tls, 8 | - | 115-116 K | 111-117 K | 128.3-132.0 | 129.4-131.7 | 307-340 | 309-313 |
| baseline, 8 | - | 448-449 K | 442-451 K | 38.8 | 38.7-39.1 | 3.8-4.2 | 4.1-4.2 |

At 8 and 16 workers, a quarter to a half fewer fills from DRAM and 2% more requests a
second, for 2.6 and 4 times the sends (0.082 and 0.130 a request against 0.032) and
13-25% more L2 misses; CPU a request stays within the runs' spread everywhere. Of
static-h2's sends, 99.6-99.7% go out inside `ur_send` (sendto against
`sock:sock_send_length`), against 99.0 before.

Why: a burst of 32 streams for static files, about 500 KB, went whole into the write
buffer, was sealed into a second buffer as large, and sent, so each worker went through
about 1.5 MB with the socket's buffers on each pass. From 8 to 64 workers, the memory
traffic a request grew 7 times. Sealed 64 KiB at a time, the write buffer stays in the
core's cache.

Measured on Tiamat (Ryzen 7 5800X3D, WSL2, Linux 6.18): Plod's HttpArena entry, static
files over h2 and TLS, h2load with 32 streams a connection on the other CPUs, a fresh
server each run, before (`41301dec`) and after alternating, 3 runs each.

| Workers, CPUs, connections | CPU a request, before | After | Rate |
|---|---|---|---|
| 1, 1, 4 | 7.78-8.01 µs | 7.60-7.90 µs | same |
| 8, 8, 256 | 9.29-9.33 µs | 9.34-9.46 µs | -3%, the client's limit |
| 64, 8, 256 | 11.60-12.02 µs | 10.70-11.07 µs | +1.5% |

At 64 workers, memory traffic fell from 441-520 to 336-380 cache lines a request (L3
misses and L2 prefetches that missed L3), cycles from 48,800-49,800 to 45,800-46,200,
and the server's peak, 64 workers on 8 CPUs under 256 connections, from 259-262 MiB to
221-227 MiB.

Rejected: sending each piece as it is sealed, at 64 KiB or 256 KiB. A loopback send
cost about 30,000 kernel cycles beyond its bytes, so 7 or 2.5 times the sends cost 17%
and 6% more CPU a request at 1 worker, and 4% at 8. A pass of 512 KiB sent a burst just
over it in two, 3% more at 1 worker.

Rejected at first (2026-12-17), and taken up the same day for the pass by worker count
above: smaller passes, each sent with `MSG_MORE` while the burst goes on, so that a
piece's short last segment waits for the next piece, and the send after one goes out
inside `ur_send` at any size. Tiamat runs 8 workers at a time over 96 MiB of L3; the
board runs 64 at once, 4 to each CCX's 16 MiB. Same setup, 3 runs each, alternating
with 1 MiB passes:

| Pass | 64 workers: peak | Rate | 8 workers, CPU a request | 1 worker |
|---|---|---|---|---|
| 1 MiB | 175-179 MiB | 437,000-441,000 | 15.0-15.2 µs | 11.8-12.0 µs |
| 256 KiB | 164-171 MiB | 421,000-426,000 | 14.4-14.5 µs | 12.0-12.1 µs |
| 128 KiB | 159-163 MiB | 411,000-418,000 | 14.7-14.8 µs | 12.4-12.6 µs |
| 64 KiB | 156-162 MiB | 402,000-409,000 | 15.1-15.2 µs | 12.8 µs |

Each saves memory at 64 workers and costs 3.5-8% of the rate there. Without the inline
last send, a burst's last piece, under 64 KiB, went into a send record, the next burst
queued behind it and was copied too, and malloc's heaps grew by what the sealed buffer
saved. With 1 MiB passes, 99.6% of the sends go out whole inside `ur_send`, so the ring
copies almost nothing.

## A pass answers at most 64 due waits

Decided 2026-12-17, for Plod's HttpArena entry (`async`).

`serve`'s io_uring loop fires at most 64 of the due timers a pass
(`http::expire_at_most`); the rest stay due, so the next pass's wait doesn't block.
`serve_epoll` still fires them all.

Why: at 1,000 connections a worker on `/delay/10`, the connections bunched into one wave
a cycle. A pass traced on one worker sent 630 answers in one enter, 4.4 ms in the
kernel; the clients' next requests arrived during it and waited unread, were read in
passes of 256 completions, fell due within the same few milliseconds, and were answered
in one enter again. Between waves the worker slept about 6 ms. Up to 2,200 of the 4,000
sockets held an unread request at a time, and a request took 16 ms for a 10 ms wait. A
pass that answers 64 sends them in about 0.1 ms, reads the requests that came meanwhile,
and the waves spread out. The kernel's cap on deferred work wasn't the cause: entering
again without the `IORING_SQ_TASKRUN` test, one enter asking for the pass's room, or 256
or 1,024 provided buffers changed nothing.

Measured on Tiamat (Ryzen 7 5800X3D, WSL2, Linux 6.18): Plod's HttpArena entry, plain
HTTP, wrk `-t8` on CPUs 0-7, 10 s, a fresh server each run, alternating with v0.8.1, 2
or 3 runs each.

| Load | v0.8.1 | 64 a pass | 32 | 128 |
|---|---|---|---|---|
| 4 workers on CPUs 12-15, 4,000 conns, `/delay/10` | 241,000-249,000, 16.3 ms, 42% idle | 366,000-369,000, 10.7 ms, 10% idle | 370,000-371,000, 5% idle | 335,000-337,000, 11.8 ms |
| 8 workers on CPUs 8-15, 4,000 conns, `/delay/10` | 383,000, 10.3 ms | 382,000-384,000, 10.3 ms | | |
| 8 workers, 30,000 conns (wrk gets 28,232), `/delay/10` | 412,000-417,000 | 413,000-419,000 | | |
| 8 workers, 512 conns, `/baseline11` | 724,000-727,000 | 721,000-726,000 | | |

32 a pass made 1% more requests a second than 64 with the CPUs 95% busy against 90%;
128 left part of the wave.

## Rings of 512 entries

Decided 2026-12-17. `Config.ring_entries` defaults to 512 submission entries, with
2,048 completions, where it was 1,024. A worker's rings take 68 KiB of kernel memory
instead of 132 KiB, and a process with many workers pays that in each. Completions
seldom approach the limit: the loop reaps up to 256 a pass, and a multishot receive
whose ring has no buffer left ends and waits its turn. A pass that queues more than 512
requests submits early, one system call more, which didn't show in the rate.

Measured on Tiamat (Ryzen 7 5800X3D, WSL2, Linux 6.18): Plod's HttpArena entry over
TLS, with goose-postgres's pool slots added on first use, server on CPUs 0-7, load on
CPUs 8-15, a fresh server each run, alternating with 1,024 entries, 5 or 6 runs each.
Memory is the cgroup's peak, as HttpArena reports it.

| Load | 1,024 entries | 512 entries |
|---|---|---|
| 64 workers idle | 57.1-57.8 MiB | 50.8-51.6 MiB |
| 64 workers, static-h2 (h2load, 256 conns, `-m 32`) | 172-187 MiB, 369,000-411,000 req/s | 166-170 MiB, 386,000-414,000 req/s |
| 64 workers, `/delay` with 32,000 conns (gcannon) | 262-274 MiB, 611,000-674,000 req/s | 256-272 MiB, 621,000-683,000 req/s |
| 8 workers, static-h2 | 374,000-420,000 req/s | 389,000-418,000 req/s |

Kernel memory at load fell 5.7-6.3 MiB at 64 workers; the rest of the peak's spread is
socket buffers, which move by 10 MiB from run to run.

## A refused connection drops at most 64 KiB before its reset

Decided 2026-12-17; task 081. It bounds the linger described in
[the architecture](architecture.md#the-handler-and-its-events), and changes nothing for a
client that stops sending. A refused connection still sends its response, shuts down
its side, and gives the client `Config.linger_ms` to close, dropping what arrives. Now it
drops at most `LINGER_BYTES`, 64 KiB, and is closed past that, on both loops and every
platform. The close resets the connection, as the socket still holds unread bytes, and
the kernel frees its receive queue.

The kernel charges a socket's buffers to the process's memory cgroup. A client that
keeps sending after a refusal, as HttpArena's resilience attacks do, kept its socket's
receive buffer full for as long as the drain lasted: the server, reading and dropping,
let receive autotuning grow it, and the client wrote on until its next read saw the
end. With 32,768 connections in a 4 GiB box, that is the whole box at the default 128
KiB a socket. Where `net.ipv4.tcp_mem`, sized from the machine's memory, leaves room
for that much, the cgroup's limit is what stops it, and the box is OOM-killed. A small
VM's `tcp_mem` throttles the sockets first, which is why the same attacks passed in
WSL2 and Docker Desktop and failed on HttpArena's 251 GiB host.

64 KiB covers the rest of a request sent before the client could see the refusal,
such as a head past `Config.max_head` or a few pipelined requests, so such a client
still closes the connection itself and reads the response first. One that is still
uploading when it's refused is reset after 64 KiB more. A Linux client can still read
a response that arrived before the reset; a Windows one may lose it.

Measured in WSL2 on Tiamat (Ryzen 7 5800X3D, kernel 6.18.58.1), with `tcp_mem` raised
to 2.5 M pages and `tcp_rmem` at Ubuntu's `4096 131072 6291456`: HttpArena's
resilience suite at `aa20525`, Plod's entry at Plod `v0.5.27`, server on CPUs 0-1 in a
4 GiB box, 32,768 connections, the attack client on CPUs 2-15. One run each.

| Attack | v0.8.3 | 64 KiB, then reset |
|---|---:|---:|
| large-upload | OOM-killed | 2,116 MiB |
| header-bomb | 3,317 MiB | 1,729 MiB |
| decompression-bomb | 3,383 MiB | 2,092 MiB |
| hashdos | 3,353 MiB | 2,050 MiB |
| ws-fragment-bomb | OOM-killed | 908 MiB |
| ws-deflate-bomb | OOM-killed | 1,290 MiB |

All 43 attacks passed but slow-read, where a client that reads 1 byte a second holds
the server's send buffers. In the cgroup's `memory.stat`, `sock` was the peak and
`anon` under 200 MiB. What stays is the queue of connections the two workers haven't
read yet, about 64 KiB each.

Rejected: a reset at the first byte after the response, which a client that sent its
whole request at once, a few KiB past the refusal, would see before reading the
response on Windows. Capping `SO_RCVBUF` and `SO_SNDBUF` on every connection: it fixes
the size of every connection's buffers, including the ones whose clients read, and
locks out receive autotuning, for a failure that shows only in a box of 128 KiB a
connection. Task 081 has its numbers. Reversed for `SO_RCVBUF` under a memory budget
(2026-12-18,
[decision](#blocked-writers-are-charged-to-a-per-worker-memory-budget)); `SO_SNDBUF`
stays uncapped.

## A file the loop sends waits in the file while its client doesn't read

Decided 2026-12-17; task 081. Before the loop sends a file itself (`Stream.direct`),
`send_file` sets the connection's `TCP_NOTSENT_LOWAT` to 16 KiB. On Linux, which checks
the mark on the send path, a send then gives the kernel what the client's receive window
lets out and about 16 KiB more, where before it took up to the socket's whole send
buffer; the rest of the file waits in the file until the client reads. Autotuning still
sizes the send buffer, and the receive buffer unless a memory budget caps it (below),
and a client that reads gets its bytes as fast as before. The mark stays set for the
rest of a keep-alive connection. macOS checks it only for writability: a `sendfile`
there took 98 to 229 KB past what a peer that didn't read had queued, so the mark bounds
nothing on macOS, and the loop sets it there only to wait for the socket to drain.
Windows has no such option, and `Config.ring_direct`'s descriptors, which `setsockopt`
can't reach, keep the default.

WebSockets (2026-12-18): `ws_switch` sets the same mark when a connection upgrades, on
both loops, with one call per upgrade. A WebSocket client that doesn't read, such as
ws-pong-flood's, otherwise leaves up to the autotuned send buffer, about 2.5 MB on
loopback, in the kernel, uncounted. With the mark the rest waits in the loop's queued
output, which the memory budget charges as for any blocked writer. Over TLS the mark
applies to the TCP socket, so it limits unsent ciphertext; a direct descriptor keeps the
default, as for files. HTTP/1.1 and h2 keep the default: the mark on every connection
OOM-killed rapid-reset (below), and the upgrade is the first point where a connection
is known to carry WebSocket. The mark is a threshold the send path checks, not an
exact bound, and it applies after the 101 is queued. Echoing frames larger than about
16 KiB plus the client's window takes more sends; the echo-ws rate is still to measure.

HttpArena's slow-read asks each of 32,768 connections for a 300 KiB file and reads a
byte a second. Loopback's 64 KiB MTU grows each socket's send buffer to about 2.5 MiB at
the handshake, so the kernel took each file whole, and the box's `sock` reached 3.8 GiB,
its whole 4 GiB with the rest, within 3 s. As the kernel took it all, such a connection
had nothing to send and counted as idle: `Config.write_ms` never applied, and `idle_ms`
would have closed it after 60 s. Now its file waits, and `write_ms` closes a client that
takes nothing for 10 s.

On io_uring, accepted sockets don't block, and a file's splice into a full socket waits
on a poll of the socket. io_uring runs every splice on a worker thread of its own, and a
splice into a blocking socket held its thread until the client read. With the low-water
mark, every slow reader's splice blocked: 32,771 threads under slow-read, and 640 MiB
of kernel memory for them. A splice into a nonblocking socket returns once the socket is
full, and io_uring doesn't poll for a splice, so the shim queues the poll itself.

Measured in Docker Desktop 29.10.2's VM on an M1 Pro (kernel 7.0.14-linuxkit, 10 CPUs,
12.6 GiB), with `tcp_mem` raised to 2.5 M pages and `tcp_rmem` at Ubuntu's `4096 131072
6291456`: HttpArena's resilience suite at `f0225aa`, Plod `v0.5.28`'s entry, server on
CPUs 0-1 in a 4 GiB box, 32,768 connections, the attack client on CPUs 2-8. slow-read,
one run each:

| goose-http | Verdict | Peak | `sock` | Kernel | Server threads |
|---|---|---:|---:|---:|---:|
| v0.8.4 | OOM-killed | 4,096 MiB | 3,837 MiB | 202 MiB | not counted |
| the mark on every connection | survived | 2,691 MiB | 1,788 MiB | 844 MiB | 32,771 |
| and the splice's poll | survived | 2,019 MiB | 1,762 MiB | 204 MiB | 48 |
| the mark on files only, and the poll | survived | 2,000 MiB | 1,744 MiB | | |

16 KiB is a threshold on unsent bytes, not a bound on memory: what the kernel holds for
a client that doesn't read is that, the bytes sent and not yet acknowledged, and the
socket's own allocation, about 53 KiB of `sock` a connection on loopback. A file larger
than the client's window plus 16 KiB goes to the kernel in more steps, each a splice or
`sendfile` the loop queues
([rate](../tasks/081-resilience-socket-memory.md)).

Rejected: the mark on every connection, set on the listener, which Linux and macOS copy
to each accepted socket. A response the loop queues then waits in the program's memory
rather than the kernel's, for the same bytes. Under rapid-reset, h2 connections, which
the next decision leaves out, held 64 KiB of queued frames each and up to 256 KiB of
input: `anon` reached 1.2 GiB and the box was OOM-killed, where with the mark on files
only it survived at 2,711 MiB. Setting the mark once a connection falls behind is too
late: a file's first splice finds an empty socket, and the kernel takes the file whole.
`SO_SNDBUF`, which the decision above rejects, fixes the buffer's size and turns its
autotuning off; the low-water mark bounds only the bytes not yet sent. Reversed under a
memory budget (2026-12-25,
[decision](#under-a-memory-budget-what-a-client-doesnt-read-waits-in-the-loop)).

## A client that pipelines without reading waits for the write deadline

Decided 2026-12-17; task 081. On `serve`'s loop, an HTTP/1.1 connection that stopped
reading at `Config.max_queued` holds what its receive delivered until the cancel the
loop queued reaches the kernel, and `Config.write_ms` closes it if the client takes
nothing, as on `serve_epoll`. No rule closes it sooner for what it holds.

A first version closed such a connection once it held more than 64 KiB of requests
between bodies. `max_queued` counts what the loop queued, not what the client left
unread: a file's whole remaining length, or a dynamic response's bytes, go in at once.
A client that read throughout and pipelined an upload behind a 300 KB response was
reset. On Linux's io_uring it failed 40 of 48 tries with eight such clients at once, and
on macOS 28 of 48; without the close, none failed.

Without it, pipelining-flood, which writes batches of 10,000 requests on each of 32,768
connections and never reads, comes close to the 4 GiB box. Each loop then holds every
connection's full receive queue until `write_ms`, about 70 to 110 KiB each; the ring
holds up to 250 KiB of input more, which its multishot receive delivered after the stall,
62 KB on average. Measured in the setup of the decision above, one run each:

| goose-http | Verdict | Peak | `anon` | `sock` | Receive queues |
|---|---|---:|---:|---:|---:|
| `serve`, the close past 64 KiB | survived | 1,002 MiB | 14 MiB | 839 MiB | 820 MiB |
| `serve`, no close | survived, 11.8% liveness failures | 3,804 MiB | 822 MiB | 3,046 MiB | 2,366 MiB |
| `serve`, no close, again | OOM-killed | 4,096 MiB | 866 MiB | 2,855 MiB | 2,271 MiB |

The second `serve` run was first reported as `serve_epoll`, but the entry ran the ring:
see task 081, "The close goes". Three later runs of `serve` without the close OOM-killed
two boxes, and peaked at 4,095 MiB in the third, so this decision leaves pipelining-flood
over the 4 GiB box, and task 081 continues. The receive
queues, the largest share, are the kernel's, and only a close or a cap on the receive
window frees them: changing how the ring receives after a stall leaves them as they are.

Rejected: a close gated on the connection's sends making no progress since the stall.
On a healthy connection, receive completions can come before the first send's, and a
file can still be filling its pipe. A shorter `write_ms` for a stalled connection would
close a client on a slow link whose responses each take longer than it, and a smaller
`max_queued` leaves the receive queue as it is.

## A worker's read buffer holds 16 KiB, apart from max_head

Decided 2026-12-17; task 082. Both loops size a worker's read buffer at 16 KiB, or
`Config.max_head` if that's larger, and `answer` refuses a head past `max_head` itself,
which stays 8 KiB. Before, the buffer was `max_head`, so a request of 8 to 16 KB, such
as a 10 KB upload, came in pieces: Plod gathered the body, rebuilt the head, and ran
the route twice. h2's and h3's header limits follow `max_head` and are unchanged.

The buffer is the worker's, lent to whichever connection the loop drives, and a
connection keeps only the bytes left over, so the cost is 8 KiB more a worker, not a
connection. What follows the buffer's size: a waiting exchange on `serve` stops
reading once it holds a buffer's worth, and `serve_epoll` holds at most one buffer of
a client that pipelines without reading, 16 KiB where it was 8. A chunk's size line
and a trailer section, which must fit in the buffer, may be 16 KB where they were 8.

Measured on HttpArena's 8gbit request (`POST /echo`, a 10,240-byte body over TLS 1.3,
keep-alive), Plod's entry at Plod `5be20f88` on goose-http `v0.8.4`, with and without
`max_head = 16384`, at the board's rate a worker, zrk 2.3.0 paced. CPU a request is
the server's CPU time over its 2xx responses.

| Machine | Workers | 8 KiB | 16 KiB |
|---|---:|---:|---:|
| Tiamat (Ryzen 7 5800X3D, WSL2, Linux 6.18), CPUs 8-15, 6,250 req/s over 64 conns, 3 runs each alternating | 8 | 67.0 µs (66.1-68.6) | 64.5 µs (64.4-64.6) |
| Enkidu, the same rate a worker | 1 / 8 / 16 | | 4.1 / 2.5 / 5.4 µs less |

On Tiamat, p99 was 209 against 206 µs and peak RSS 19.0 MB for both.

## Blocked writers are charged to a per-worker memory budget

Decided 2026-12-17; task 081. A connection whose client doesn't take what it was sent is
charged a fixed reservation from its worker's share of `Config.memory_budget` while it
waits, and the charge returns when it drains or closes. On `serve` the charge follows
queued dynamic output, including TLS ciphertext, reaching `Config.max_queued`.
On `serve_epoll` it follows `OUT` with buffered bytes left. Both are
transitions the loops already have, so an ordinary request pays nothing more than a
compare where the ring queued a send. The reservation is 3 MiB, about what one such
connection held when few shared the CPU: 1 MiB was no better, and the peaks and p99
favoured 3 MiB (task 081).

Why: such a connection holds the kernel's send and receive buffers outside anything
the loop counts, and autotuning grows the send buffer, and the receive buffer unless
capped (below), to megabytes. Under HttpArena's pipelining-flood that memory grew
about 650 MiB/s, too fast for a poll of the cgroup's `memory.current` to answer; a
charge taken as a connection blocks answers at once. Each worker keeps its own charges,
so there's no shared ledger or atomic operation.

- **The budget.** 0, the default, is the smallest finite cgroup v2 `memory.max` on the
  process's path; a positive value is that many bytes, or that limit if smaller; -1 is
  no budget. `http::run` works out the share once, before it spawns the workers: three
  quarters of the budget, less the process's resident memory, over the worker count.
  A positive budget whose share is under one charge is an error at the start. A cgroup
  limit that small means no budget and a warning instead: an upgrade mustn't break a
  deployment that works in a small cgroup, while an explicit budget is a deliberate
  bound, so a wrong one should stop the server.
- **Direct files (2026-12-18).** A file sent directly from the file isn't charged: the
  remaining bytes stay in the file and Linux's `TCP_NOTSENT_LOWAT` limits unsent data.
  Charging the full reservation for that wait reset healthy downloads. File bytes still
  count toward read backpressure. A file over TLS goes out as sealed dynamic bytes and
  is charged. A direct descriptor (`Config.ring_direct`) gets no low-water mark, so its
  file wait can hold a full send buffer, uncharged.
- **The shed (2026-12-18).** Stalled pipelines could hold every reservation and
  force a healthy newcomer out. Now the longest continuously charged writer is reset
  (`SO_LINGER` of 0), which frees its socket's queues at once. A plain close would keep
  the send queue until the client read it or the kernel gave up, and a client that
  sends nothing leaves no unread bytes to make the close a reset. Direct descriptors,
  which `setsockopt` can't reach, get the ordinary close. Under memory pressure a
  client that reads but pipelined behind a large response can be shed too.
- **Oldest first (2026-12-18).** A writer stalled since an attack began has held its
  charge longest, so it's the most stale; measurements favoured shedding it over the
  newest. The cost: a long, healthy dynamic download can be reset under pressure.
- **No field for it.** Each worker links charged slots in a FIFO outside the
  connections. Removing a slot on drain, close or eviction keeps a second wait
  from inheriting the first's place. The reservation transfers immediately.
  `serve` checks the victim's generation before closing it at the end of the pass.
- **Not reached.** HttpArena's JSON attacks hold receive queues on connections that never
  block, so no charge reaches them; the small receive buffers below bound them.
- **Small receive buffers (2026-12-18).** Under a budget, each Linux TCP listener,
  TLS ones included, gets a 32 KiB `SO_RCVBUF` before `listen`, which accepted sockets
  inherit: 64 KiB as the kernel counts it, and no receive autotuning. Under an attack,
  accepted connections wait their turn for a provided buffer, and each holds the
  default 128 KiB receive queue meanwhile, so tens of thousands of them fill a 4 GiB
  box. HttpArena's suite at 32,768 connections, peak MiB without and with the cap, on
  Enkidu: json-nesting-bomb 3,690 and 1,645; ws-pong-flood alone 3,122 and 1,183;
  pipelining-flood 2,831 and 1,936; large-upload 2,771 and 1,172. `/echo` with 20 KB
  bodies kept its rate; a 1 MB `/echo` upload over loopback was 15% slower. The cost,
  estimated as window over RTT and not measured: one upload over an 80 ms path tops out
  at about 0.4 to 0.8 MB/s in a memory-limited container. With no budget (-1, no
  cgroup limit, or a limit too small to budget) the buffers autotune as before, so
  benchmarks without a limit are unchanged. HTTP/3's UDP sockets keep their own sizes.

## What h2 holds for a window is charged in bytes

Decided 2026-12-30, task 102. An h2 stream's DATA that its client's windows don't allow
is copied into the worker's spill pool. The budget counted only output the socket didn't
take, so a client with a window of 0 and 128 streams of 1 MiB responses made a worker
hold 128 MiB uncharged, and kept it by granting each stream a byte now and then. The bytes
now count against the worker's share of `Config.memory_budget`, in the same order as
blocked writers.

- **Bytes, not 3 MiB.** The reservation for a blocked socket stands for kernel buffers the
  loop can't count. These bytes are the worker's own. A flat 3 MiB for each such
  connection would fill the share with thousands that hold little. The run's whole length
  is charged until it's freed, since DATA sent from its front frees nothing. A connection
  whose socket is blocked too is charged for both.
- **Room first.** `h2_answer` asks its loop for room before it stores. A check once a turn
  comes after the memory is taken, and holding back new HEADERS misses WAKE, `MORE`, `END`
  and gathered bodies, which answer streams too.
- **The victim closes at once**, inside the turn of the connection that needs the room.
  `serve` otherwise sheds at the end of a pass, and until then the memory would be there
  twice. No handler is running when `h2_answer` asks, and everything a loop does after
  checks a slot again before using it, as it had to for closes within a pass. Where the
  connection being answered is the one to go, nothing is stored: its streams end as at a
  connection error, and the loop resets it.
- **The oldest charge goes, and there's no minimum rate.** A connection keeps its place
  while it holds anything, so a client that trickles credit ages and goes first under
  pressure. Without pressure it costs only what the share has to spare. A minimum for each
  stream would multiply the rate a client needs by its streams, and one for the connection
  would let a busy stream hide the paused ones. Refusing the newcomer instead would let a
  trickler keep the share for good.
- **One that needs more than the share goes alone.** Closing others couldn't make room for
  it.

- **The socket's bytes too (2026-12-30).** A client with its windows wide open that didn't
  read its socket got every response written for it at once, under the one 3 MiB charge: 80
  streams of 1 MiB held 160 MiB. Now a new stream and a body's bytes wait in the read
  buffer while the write buffer holds what the loop allows, `h2_pass` on `serve_epoll` as
  on `serve`, which costs no client its connection. `serve_epoll` had stopped reading a
  blocked socket already, but only after it had answered all it read. A `WAKE` or `TIMEOUT`
  can't wait so: past 1 MiB unsent (`H2_UNSENT`), its answer is stored and charged like a
  window's. At `max_queued`, 76 of 80 woken answers of 16 KiB to a client that reads were
  stored, a copy more each, since the ring counts a send until it completes; at 1 MiB, 16
  were. One response still goes out whole, whatever its size, as on HTTP/1.1.
- **Uploads too (2026-12-31).** The connection's credit goes back as bytes come, so that a
  held body stops no other upload, and the streams' windows alone bound what one
  connection holds. One with 128 uploads to handlers that wait held 8 MiB, and under a
  budget of 64 MiB, 32 of them held 262 MiB of which none was charged. Bodies gathered
  for their `REQUEST` need no wait: 64 connections held 68 MiB at the defaults. Both are
  charged now, in the same bytes and order, before the worker stores them, and 32 such
  connections stay within the share. HTTP/3 already counted its own. Charging only the
  bodies whose handler waits would spare a small POST the count, but leave the gathered
  ones open to any client. The copied head and trailers of a request aren't counted.

The cost: an honest h2 client that reads slowly loses all its streams under pressure,
where an HTTP/1.1 one that drains between responses goes to the back of the order. So does
one whose uploads wait on a slow handler, though the client did nothing wrong: its
connection is reset under pressure, and the handlers get `CLOSED`. And
one connection can now claim the whole share, which took one for each 3 MiB before.

## HTTP/3 shares TCP's memory budget, in bytes

Decided 2026-12-28. What HTTP/3 clients hold is in the worker's own pools rather than the
kernel's buffers, so it's counted as it is, and against the same share of
`Config.memory_budget` as TCP's fixed charges. Before this, clients that asked for large
responses and acknowledged little took a worker to 1.1 GB with 740 connections, up to
3.3 MB for one, and a 64 MB container was killed after about 40.

- **One share, not two.** A fixed part for each protocol would waste one's while the other
  runs out, and a server's mix isn't known. The side with more than half gives way, so
  neither can push the other below half while that one uses it.
- **The longest without its pace goes.** TCP's oldest charge isn't a guide here: an
  HTTP/3 connection holds something all the time it's busy. Ordering by the last movement
  alone let a client that acknowledged a packet every 100 ms outlast a slow one that took
  all it was sent, so a connection has to move an eighth of what it has outstanding.
- **Ended without a closing period.** RFC 9000 (section 10.2) suggests three PTOs in which
  late packets are answered with the close again. They'd keep the connection's state at
  the moment it's needed, and unanswered packets do no harm: the client has been told
  once, or times out.
- **Long runs apart, given back page by page.** Goose's pools don't shrink. Runs of 16 KiB
  and more are most of what's held, and in a pool of their own they're whole pages, which
  `MADV_DONTNEED` returns as each is freed. The stdlib's `slice_pool` has a `trim`, but a
  worker can't have one among its globals.
- **A window of 4 MiB with or without a budget.** A constant: no caller has needed another,
  and it allows 335 Mbit/s to one client at 100 ms.

Measured in containers of 64 MB with one worker, attacked by four clients that open
connections without end, on io_uring and on epoll: resident memory stayed under 50 MB, and
an ordinary client beside them got every response whole.

## A wait doesn't keep a client that takes nothing

Decided 2026-12-19.

`write_ms` closes an HTTP/1.1 client that takes none of its response while the handler
pauses it with `later`, as it does any other. The sweep skipped every exchange that
waits, since a wait has its own time limit, and each TIMEOUT's call to the handler moved
the deadline. Now the sweep skips one only while nothing is unsent, and a WAKE or TIMEOUT
that finds output unsent isn't progress by itself. On h2, see [the next
decision](#an-h2-response-has-idle_ms-for-the-socket-to-take-some-of-it). A
waiting WebSocket whose output is stuck closes at `write_ms` too.

- **What the socket takes is progress.** On epoll, a WAKE or TIMEOUT sends what it can,
  and moves the deadline if the socket took any. It uses the room that a slow reader
  makes before enough is free for EPOLLOUT, so a rule that ignored those sends closed
  readers at 320 KB/s to 2.5 MB/s (`write_ms` 2 s, Linux 7.0 on arm64), which a response
  without pauses kept at 640 KB/s and above. On `serve`, a send's completion is progress,
  and none comes inside a WAKE or TIMEOUT. A send the socket takes in parts completes for
  each part, so a large response handed over in one piece has `write_ms` from its last
  part, not to go whole. A part reports 0 bytes, and the last completion all of them: the
  ring's record holds every byte until then, so `max_queued` and the memory budget go on
  counting them, where bytes given back part by part would let a client hold a large
  record uncharged. On Windows a send still completes once, when it's whole.
- **A very slow reader was still closed**, on both loops. Linux gives a full socket more
  only once about a third of its send buffer is free. With `write_ms` at 2 s, a reader at
  320 KB/s was cut and one at 640 KB/s kept (task 085). Since 2026-12-22 the bytes it
  acknowledges count too ([decision](#a-slow-readers-acknowledgements-are-progress)).
- **No close for bytes queued alone**, as in [a client that pipelines without
  reading](#a-client-that-pipelines-without-reading-waits-for-the-write-deadline).
- **DATA that begins to wait for an h2 window moves its stream.** A stream can wait past
  `idle_ms`, and its connection's deadline with it. Without this, the connection closed
  at once when the window then held its DATA. The stream can't repeat it until that DATA
  has gone.
- **The cost,** in user instructions a request on arm64 Linux, medians of nine under
  callgrind, gcc 15.2, Goose `v2026.6`: 9 on epoll for a route that waits once, and 0 to
  2 without a wait, within the runs' spread. On io_uring, a route that waits once pays
  about 10, and gcc's inlining cost a request alone on its connection 7 more; a check
  that a send's completion now skips saves at least as much on both (task 062). Not
  measured on x86-64.

## An h2 response has idle_ms for the socket to take some of it

Decided 2026-12-19. Replaces, for h2, what [only a stream's progress keeps an h2 or h3
connection](#only-a-streams-progress-keeps-an-h2-or-h3-connection) and [a wait doesn't
keep a client that takes nothing](#a-wait-doesnt-keep-a-client-that-takes-nothing) say of
a client that stops reading.

1. While HEADERS or DATA that the server wrote wait for the socket, trailers, refusals,
   and 1xx included, only what the socket takes, up to the last of them, restarts the
   connection's `idle_ms`. Control frames queued before that point count, and later ones
   don't. A frame written, or HEADERS or DATA from the client, doesn't restart it then.
2. While none wait, a stream's move restarts it, as before. The first HEADERS or DATA to
   wait have a fresh `idle_ms`, as does DATA that a window first holds.
3. A stream that waits (`later`) keeps its connection past `idle_ms` only while the
   connection is open and nothing is unsent: no output of any kind waits for the socket,
   and no stream holds DATA for its window. Control frames that end this have one fresh
   `idle_ms`, which more of them don't renew.

Before, a client could advertise windows of up to 2 GB and stop reading its socket. The
windows took every frame a paused response wrote, so no stream held DATA, the sweep left
the connection to `later`, and each frame written moved the deadline. The connection was
never closed, and its unsent bytes grew for as long as the handler wrote.

- **The point is a place in the output, not a count of response bytes.** TLS changes
  sizes and merges frames, so a count of a response's bytes can't be matched with what the
  socket took. `H2Conn.after` is how many of the unsent bytes were queued after the last
  HEADERS or DATA, and `H2Conn.owes` whether any waited after the last turn. On `serve`, a
  send that merged control frames behind a response completes with them, so reading those
  few bytes counts too.
- **It limits inactivity, not memory.** A client that takes a little every `idle_ms`
  stays, and a handler that writes faster than its client reads still grows the output.
- **Two more clients are closed.** One that uploads for over `idle_ms` and reads nothing,
  while a response waits for it. And one that holds a stream's DATA with a closed window
  for `idle_ms` while no stream moves, though another stream waits quietly.
- **A slow reader is kept where it wasn't.** A response written whole, inside a large
  window, had `idle_ms` from the write to reach the client. Now what the socket takes
  restarts it.
- **On Windows** a send completes only when it's whole, so the socket's progress counts
  once a send, as for `write_ms` on HTTP/1.1.
- **The cost,** in user instructions per request on arm64 Linux: an h2c request costs 30
  more on io_uring (5081 to 5111, 0.6%) and 36 more on `serve_epoll` (4570 to 4606,
  0.8%). HTTP/1.1 costs no more.

Rejected: counting response bytes, as above; a deadline for each stream, which needs a
timer in each; and holding back the handler, which is a separate decision. A stream that
flow control holds while other streams move is reset at `write_ms` since 2026-12-21,
sampled by the sweep with no timer
([decision](#an-h2-stream-that-flow-control-holds-for-write_ms-is-reset)).

A TLS client that sends close_notify and keeps its TCP connection open ended its
connection at once on `serve_epoll`, but on `serve` an exchange that waited kept the
connection, over HTTP/1.1 and h2: it stopped being open, so nothing resumed the wait, and
the sweep went on skipping it. The sweep now skips only an open connection, so this one
closes after `linger_ms`, with `CLOSED` to its handler.

## Later books its timer in the call, and a reply has an address of its own

Decided 2026-12-20. Replaces
[without waiting configured, later gets TIMEOUT at once](#without-waiting-configured-later-gets-timeout-at-once).

`later` books the wait's timer when it's called, not after the handler returns. With
no room, waiting off or `Config.max_waiting` taken, the exchange doesn't
wait: `out.stream.waiting` is false after the call, and the address returned takes no
message. Before, the room was known only after the handler had returned, and its
`TIMEOUT` came on the next pass tagged `NO_ROOM`. A handler had sent its job by then,
so it answered 503 after work had started for a client nobody would answer; and one
that waited again at that `TIMEOUT` met no room again and was called again on each
pass, a spin. Now it knows before it sends. A handler that ignores it answers nothing
and gets 500, and an open response whose `MORE` neither sends nor waits closes, so
neither path loops. The overdue lists, `start_wait`, and `Stream.rearm` are gone from
the loops; `NO_ROOM` with them.

The timer is the exchange's (`Stream.timer`) from `later` to the end of the wait, and
stays booked through `WAKE` and `REPLY`, so a handler woken in the middle waits on
with `wait_on`, which keeps the booked timer: its limit doesn't move, however often it's
woken. A time left in milliseconds, given back to `later`, was rejected: each wake
would cut up to a millisecond from the limit, and a wait woken every 100 µs would end
after a tenth of it. A `later` at the same exchange cancels and books again, so a
re-wait never finds the room its own wait holds taken. At `CLOSED` and `DONE` the
handler's stream has a timer slot of `OVER`, so `later` there finds no room: nothing
would end that wait or give back its timer. Hiding the box was rejected: it changed the
address a handler's table of exchanges is keyed by. `later` keeps `hold_input` and
`take_input` when the exchange already waits, at a second `later` in one call or one
at `BODY`.

`later_reply` is `later` with a second key of the wait's own: the exchange's slot and
the slot's next number
([each slot counts its own exchange and reply keys](#each-slot-counts-its-own-exchange-and-reply-keys)),
with bit 43 set. Mail to it comes as `REPLY`, and mail to the
exchange's key still comes as `WAKE`, so a stream that has given its address to a
publisher can ask a lane and tell the two apart. The reply key stays live while the
exchange waits on, and goes stale at `TIMEOUT`, at the end of the wait, and at the
next `later_reply`; each key is checked when its mail is delivered, so a reply that
was queued for an earlier wait is dropped. The box opens with `key_shift` 43 and two
live keys a slot. A wait's limit ends at its deadline: `wait_on` after it, as
at a `WAKE` the loop takes before its sweep, finds no room, so a handler that mails
itself can't keep a wait past its limit. The trade-off: the box's
table doubles its address space, committed as keys reach its pages.

A handler woken during a reply wait that waits again with `later_reply`, not
`wait_on`, asks for a new reply, and the job's then finds its address `STALE`. It isn't
refused: at `REPLY` the same call asks the next job, and the stream doesn't record which
mail woke it. `docs/api.md` says so where `later_reply` is described.

Rejected: keeping `TIMEOUT` with `NO_ROOM` and adding a refusal flag, which a
`MORE`–`TIMEOUT` cycle could still spin through and which kept the overdue state;
and telling replies from wakes by the tag, which a sender chooses and a late reply
carries as well as a current one.

## Each slot counts its own exchange and reply keys

Decided 2026-12-21. Replaces the worker's counter of
[a later key's number doesn't repeat in its slot](#a-later-keys-number-doesnt-repeat-in-its-slot),
with its period of 2^44 draws, 2^43 once bit 43 marked a reply's key, and the rule
that was to keep that counter from running round early: `LATER_LAST`, a close moving
the counter only a bounded distance (`moved_past`), and the cap of 2^32 − 1 requests
a connection (`MAX_REQUESTS`) that gave `Config.max_requests` of 0 that meaning.

Each worker keeps a number for each HTTP/1.x connection slot and each h2 stream pool
index it has reached, in two arrays that grow with their pools. Each request on a
connection takes its slot's next number, as does each h2 stream as it opens and each
`later_reply` that waits. Closing a connection or freeing a stream leaves the number as
it is. Numbers run from `SOCKET_KEYS` to `REPLY_BIT − 1`, then start again, so a number
repeats in its slot after exactly 2^43 − 2^20 draws in that slot, about 102 days at a
million a second in one slot, whatever the other slots do and in whatever order
connections close. Bit 43 still tells a reply's key from an exchange's. The worker's
own address has number 0. An HTTP/3 stream draws from its pool index's slot, past
h2's. Without a box nothing is drawn, and a key is its slot
alone, so a loop refuses a `max_conns` past 2^20 without a box too, where two
connections' slots would share a key; with a box, whose worker address takes the slot
past them, of 2^20 or more.

The worker's counter let a connection opened just before the counter ran round move it
back up at its close, so a new exchange could get a key used seconds before, and a
stale reply reach it: to a framework that hands an exchange's reply on as the
response, another user's reply. The bounded close rule fixed that only until the
counter first ran round: after that, closes of connections held across it could still
bring recent keys back, so it had no minimum period, and it cost a cap on requests that
changed what `Config.max_requests` of 0 meant. A counter per slot has an exact period,
which no close order changes, and `max_requests` of 0 sets no limit again. Finite
numbers that wrap are what other servers do with their generations, with no exhaustion
policy.

The trade-off: 8 bytes for each slot a worker reaches, kept while it runs, 32 KiB at
4,096 connections and streams; and a request reads and writes its slot's number where
it added one to its key, a cost not yet measured. The arrays sit outside the
connection's struct, so the 2026-10-30 entry's objection to a counter per slot, a field
in every connection, doesn't hold. An address held through a whole lap of its slot can
reach the exchange that then waits there; `docs/api.md` says to drop one at `CLOSED` or
`STALE`.

Rejected: stopping a slot at the end of its range, which would refuse new waits in it
for good and need cleanup where a `later_reply` has already booked its timer; one array
indexed by the whole slot, which would take the connections' range as soon as the first
h2 stream opened; a generation and a serial packed into 43 bits, the short fields the
2026-10-30 entry left; and keeping the worker's counter with its close rule and saying
how long its numbers last, which after it ran round had no bound to say.

## A handler may drop a request's body

Decided 2026-12-21.

`out.drop_input()` gives up the rest of a request's body, so a response can go out
while an upload still comes: a proxy whose upstream answers early, as with a 413 or a
redirect, passes the answer on without reading the rest. Before, `MORE` waited for the
body's end, so such a response stalled until the upload ended. The handler gets no
more `BODY` or `END`. On HTTP/1.x the rest isn't parsed: the connection will close
after the response, so its bytes are read and thrown away raw, which bounds chunk
parsing and lets `MORE` go on with no input. `Config.max_drain` is where reading stops,
not a reason to close: the response goes on, and the client's sends wait in its socket.
That is the cheapest bound. After the response, the linger reads its usual 64 KiB and
what's left of `max_drain`, so the bound is the same whether the socket took the
response at once or not; both counts are thresholds checked after a read. The whole
response is promised only to a client that stops sending within them: one still sending
when the response ends can lose its tail, however it reads, since the close then resets
the connection and TCP discards what the client hasn't read yet. A proxy in front, which reads the response
before it forwards the rest of the upload, isn't affected. On h2 the stream's DATA is thrown away as the connection's
window lets it come, the stream's window isn't opened again, and the stream ends with
`RST_STREAM(NO_ERROR)` after the response, as RFC 9113 section 8.1 asks. The call is
explicit, rather than implied by beginning a response while a body comes, so a handler
that echoes a body while it answers keeps working. On HTTP/3, since 2026-12-28, the
client gets `STOP_SENDING(H3_NO_ERROR)` at the call rather than after the response: QUIC
stops one side of a stream without the other, where h2's reset would end the response
too, and RFC 9114 section 4.1 has the client keep the response. Stopping early saves the
upload's bytes. What comes after isn't parsed, so its length can't be checked.

The trade-off: a client that writes its whole upload before it reads stalls past the
allowance until `Config.write_ms`, and a client that keeps sending can lose the tail of
the response to the close's reset. Engineering around TCP for it, as by reading the
rest of the upload, would give up the bound. A new `answer` parameter, `DISCARDED`, lets each loop pause its
reads where the allowance runs out; a program that doesn't call `drop_input` runs a
few tests more, behind conditions the common requests rarely reach, measured in
`bench/results/2026-12-21-drop-input.md`.

Rejected: closing at `max_drain`, which cut the response the drop was for; parsing the
dropped body to keep the connection, which costs the chunk parser and a request's
worth of reads for one more request; a separate limit for the discard, which
`max_drain` already is; and a time limit of its own, where the response's deadlines
already bound it.

## Not yet decided

### Compression in an optional module

Implemented, with no recorded approval; task 022.

Precompressed files need no codec. Dynamic compression is implemented in the optional
`http.compression` module using goose-compress's gzip, deflate, and zstd encoders. Negotiation and response framing stay in `http`; codecs import nothing of
HTTP. Programs without the module need no codec dependency. Compression remains part
of measuring Goose; TLS crypto is outside this project's scope. Task 022 retains the
split's unrecorded approval and remaining validation.

## h2 and HTTP/3 refuse the control bytes HTTP/1.1 does

Decided 2026-12-19, task 083.

A field value with a control byte other than tab makes an h2 or HTTP/3 request
malformed, as it gets 400 over HTTP/1.1. RFC 9113 section 8.2.1 requires refusing only
NUL, CR, and LF, which was the rule before. A handler now has the same guarantee on
every protocol, and an escape character can't reach a log or a server that the value is
forwarded to. The trade-off: a client that sends such bytes has its stream reset, where
it was served. Bytes past ASCII are still taken.

## h2 and HTTP/3 answer CONNECT with 501

Decided 2026-12-19.

A well-formed CONNECT gets 501 over h2 and HTTP/3, and the handler isn't called for it.
The server makes no tunnels, and a handler that took `host:port` for a target with a
path would misread it. The request is valid (RFC 9113 section 8.5, RFC 9114 section
4.4), so it isn't a stream error; one with a `:path` or a `:scheme`, or without an
`:authority`, is malformed and resets its stream as before. HTTP/1.1 keeps its 400,
which its parser gives any target in authority form. The trade-off: a handler can't
serve as a CONNECT proxy over h2 or HTTP/3, as it already couldn't over HTTP/1.1.

## A chunk's size line holds at most 128 bytes

Decided 2026-12-21.

A chunk's size line, from its first hex digit to its CR, extensions included, holds at
most `MAX_CHUNK_LINE`, 128 bytes, in requests and in the responses `ResponseReader`
reads. A longer line is malformed framing, refused as a bad size line is: 400 and
close before a response, a close once one has begun. `max_body` and `max_drain` count
decoded bytes, and the extensions' syntax was checked but not their length, so 1-byte
chunks with extensions as long as the read buffer let a client send about 16,000 wire
bytes for each decoded byte: about 16 GiB within the default 1 MiB `max_body`, and the
same through the drain. Every chunk but the last carries a decoded byte, so with the
cap a body of `D` decoded bytes takes at most `133·D + 130 + T` bytes on the wire, `T`
the trailer section, which the read buffer bounds. Plain 1-byte chunks run at 6 to 1.
One helper, `size_line`, reads the line for both `chunked_len` and `read_body`, and
looks at no more than 128 bytes and the CRLF, so a long line that comes in one read is
refused at its 129th byte, not scanned to its end. No state is kept, and no struct
grows. Measured against v0.8.13: no change for a Content-Length body or `/plaintext`,
about 3 instructions more for each 1-byte chunk, fewer for long lines, and
chunk-extension-flood's connections refused at once rather than held
([results](../bench/results/2026-12-21-chunk-line-cap.md)).

128 is an implementation limit: RFC 9112 sets none, and no client data says how long
real clients' extensions are. A valid line over 128 bytes, taken before, is now
refused in both directions. 64 would tighten the ratio to about 70 to 1. No setting:
one value serves every client, as `MAX_LINE` does.

Considered: a running excess count for each body, with an allowance per chunk, as Go
has. It keeps long extensions on large chunks, but still allows about 33 to 1 sustained,
and widens `BodyReader`, which is in every exchange, connection, and h2 and HTTP/3
stream. Worth revisiting only if long extensions must be taken. A ratio of wire to
decoded bytes over the whole body lets early data bank credit and needs a counter, and
a wire count for handlers needs a public API and leaves other servers open.

Still open: 1-byte chunks still make one `BODY` call each, and a whole body's
`chunked_len` still measures again from the body's start at each read, bounded by the
read buffer. h2 budgets empty DATA frames but not padding-only ones. An upgrade
answered at `REQUEST` takes the rest of a body still arriving as the upgraded
protocol's bytes, outside this cap and `max_body`, as it did before.

## An h2 stream that flow control holds for write_ms is reset

Decided 2026-12-21. Adds to [an h2 response has idle_ms for the socket to take some of
it](#an-h2-response-has-idle_ms-for-the-socket-to-take-some-of-it).

A client could open a stream, keep its window at 0, and keep the connection alive with
other streams that move. The held stream kept its spilled DATA, its exchange, and a
handler that `begin` left writing, for as long as the connection lasted. HTTP/1.1
closes such a client at `write_ms`.

1. A stream is held when its window or the connection's is at most 0 and it has DATA
   waiting for window, or a response begun with `begin` that `MORE` would be offered
   for. A stream that waits (`later`) with nothing unsent isn't held.
2. Each loop's sweep, about once a second, marks when it first found a stream held, in
   one field of the stream. DATA the stream sends clears the mark; a WINDOW_UPDATE that
   lets none go doesn't.
3. Once a sweep finds a stream held for `write_ms`, the connection's next pass resets it
   with `CANCEL`, as a reset of the server's: `CLOSED` if its handler is owed a call, and
   the other streams and the connection go on. A pass resets at most 8, so a connection
   can't make one pass do 256 resets' work. The cost: N streams held at once are all
   reset only by about `write_ms` plus N/8 seconds (100 of them, with a `write_ms` of
   1 s, from 2 s to 14 s after the window shut), and each keeps its unsent response
   until then.
4. `serve_epoll` lists the connection for its next round rather than running it from
   the sweep, and `serve` resumes it from the sweep only while its sends don't hold its
   input, since a resume would answer the requests held behind them.
5. While a connection's output waits for its socket, neither loop reads its input, so a
   sweep that finds it so doesn't count the time since the last (2026-12-31, task 102).
   Before, a stream whose client had given it credit was reset if another's response kept
   the socket busy for `write_ms`: on `serve_epoll` at any speed, even at 400 MB/s, and on
   `serve` where a sweep came in the pass that drained the sends. Accepted: a client that
   has output waiting at every sweep keeps its held streams, whose bytes the memory budget
   counts.

The earlier entries rejected a time limit for each stream because it needed a timer in
each. This one has no timer: the sweep already visits each connection, and the cost is
one field a stream and a check of its streams a second. The limit is sampled, so a reset
comes between `write_ms` and a few seconds past it, and later for streams past the 8 a
pass resets. Measured in [the results](../bench/results/2026-12-21-h2-stall-reset.md):
up to 0.5% more instructions an h2 request, and within 0.1% for HTTP/1.1, which runs
none of it. As with any reset of the server's, a client's late DATA or trailers for a
stream reset this way are ignored, as RFC 9113 §5.1 requires (below).

HTTP/3 has the same limit since 2026-12-28 (`h3_sweep`): its 30 seconds without a move
are the connection's, so a stream held at a shut window stayed for as long as another
moved. What clears the mark is the client's acknowledgment of the response's bytes rather
than DATA sent, since QUIC sends lost bytes again: a client that acknowledged every packet
but one stream's would otherwise hold that stream. The time such a stream waits counts
only while the connection moves, so an outage of 10 s, which ends no stream today, still
ends none. A stream that waits for the congestion window with nothing sent isn't held:
the streams take turns at each packet, so no client can keep one from its turn alone.

Rejected: closing the connection, which ends the streams that move; and a timer for each
held stream, which the sampled limit makes unneeded.

## An h2 connection ignores frames at or below the highest stream it reset

Decided 2026-12-22.

RFC 9113 §5.1 has an endpoint ignore frames that arrive on a stream after it sent
RST_STREAM, since the peer may have sent them before the reset reached it, and §8.1 lets
a server answer before a request's end and reset the rest with `NO_ERROR`. §5.1 lets an
endpoint limit how long it ignores them, and a connection kept the last 16 streams it
reset, taking DATA or trailers for an older one for a closed stream's: a connection
error, which ended every other stream. A well-behaved client within the default 128
concurrent streams met it: 17 uploads answered early, then DATA for the first that was
already on its way.

A connection now keeps one number, the highest stream it reset, as a maximum, since
resets come out of order. A client stream that isn't open, at or below the highest the
client opened and at or below that mark, gets what a reset stream's frames got: DATA is
debited from the connection's window, its credit given back, and dropped, an empty one
spending from the control budget, and a header block with END_STREAM is decoded, for
the HPACK table, and dropped, spending what a reset does. A block without END_STREAM
can't be trailers: it would open a stream on an id already closed (§5.1.1), and ends
the connection with `STREAM_CLOSED`.

Streams below the mark that closed otherwise, by END_STREAM both ways, by the client's
own RST_STREAM, or unopened below a higher one (§5.1.1), are all closed streams, and are
treated so too. RFC 9113 lets an endpoint do that: §5.1 lets it process and discard
frames minimally for every closed stream, and makes treating a frame on a closed stream
as a connection error a "MAY", where RFC 7540 had a "MUST" for frames after the peer's
END_STREAM or RST_STREAM. Above the mark those frames still end the connection with
`STREAM_CLOSED`, as before, and h2spec's stream-state tests pass. A connection is 120
bytes smaller, with the field below.

A stream a client opens after this side's GOAWAY is ignored the same way (§6.8), as are
its RST_STREAM and WINDOW_UPDATE, and doesn't raise the highest stream the client
opened, so a later GOAWAY can't name a higher one. A second number keeps the highest
stream dropped so: a frame past it names an idle stream, and gets an idle stream's
connection error, where taking every higher id for one the client opened would send
RST_STREAM for an idle stream (§6.4). Before, its DATA ended the
connection with `STREAM_CLOSED`, streams still finishing with it, as when a client's
upload was in flight at a graceful stop. A GOAWAY that goes out between a stream's
HEADERS and its last CONTINUATION named the stream, which is refused with
`REFUSED_STREAM`. A client's own GOAWAY limits only the streams this side would open,
none, so it's answered as Go's server answers it: with this side's GOAWAY, after which
the streams open finish and the connection ends. It had stopped the client's later
streams with no GOAWAY to tell it so.

Rejected: a larger record, which a client still outruns, as it may keep sending on every
stream it hasn't seen the reset of; and one bit a stream id, which grows with the
connection's life.

## The program raises its open-file limit

Decided 2026-12-21.

`http::raise_open_files(need)` raises the soft `RLIMIT_NOFILE` only to what the program
says it needs, bounded by the hard limit (and on macOS `kern.maxfilesperproc`), and
only when the program calls it, as nginx's `worker_rlimit_nofile` is set only when
configured. The kernel charges for descriptors opened, not for the limit, but the limit
passes to child processes, where code that loops to `sysconf(_SC_OPEN_MAX)` or uses
`select()` can break, and `Config.ring_direct` sizes each ring's file table from it,
each slot about 8 bytes of kernel memory and 24 in the ring; a library that `serve` links
shouldn't make that choice for every program. Rejected: raising the soft limit to about
the hard limit in `serve`, as Go and Node.js do on their own at startup.

## A slow reader's acknowledgements are progress

Decided 2026-12-22.

On Linux, an HTTP/1.1 connection whose output waits for its socket has `write_ms` from
the last time its client acknowledged bytes, not only from the last send the socket
took. Linux completes a send that waits, and reports EPOLLOUT, only once about a third
of the send buffer is free (`sk_stream_wspace >= sk_wmem_queued / 2`), and the buffer
autotunes up to `tcp_wmem`'s maximum, 4 MB by default, and to about 2.6 MB at connect on
loopback. A client reading at 64 KiB/s takes 12 s to free a third of the 2.3 MB a
loopback socket held, and one whose buffer grew to 4 MB and that then slows below about
140 KB/s takes more than the default 10 s: `write_ms` closed both while they read
(`test/http/write_progress`, at 2 s, on all three Linux loops).

- **The sweep samples, about once a second.** For each HTTP/1.1 connection past its TLS
  handshake with output waiting in the loop, open or closing after its last response
  (`Connection: close`, HTTP/1.0, `max_requests`, a stop), it reads the bytes the kernel
  holds unacknowledged (`SIOCOUTQ`: sent or queued, and not yet acknowledged). Once that
  has fallen 16 KiB (`ACK_STEP`) below the baseline, the deadline moves to `write_ms`
  from now, and the sample is the new baseline; a smaller fall keeps the baseline, so
  falls add up across sweeps, and a rise, after a send went, is the new baseline. A send
  to a connection with a baseline raises it at once (`refilled`, since 2026-12-30): the
  next sweep's higher count would hide what the client acknowledged since the send, and
  `serve_epoll` closed a client 1.3 s after it had acknowledged 128 KiB. A
  first sample, an empty queue, or a failed read moves nothing, and a sample is
  forgotten when the connection stops writing or closes. Sends the socket takes count
  as before. A handshake keeps `request_ms`, a handler's calls while the client takes
  nothing still don't count ([a wait doesn't keep a client that takes
  nothing](#a-wait-doesnt-keep-a-client-that-takes-nothing)), and h2 keeps its own
  rules. A DRAINING connection, shut down after a refusal or its last response, keeps
  `linger_ms`. A refusal still sending is CLOSING, as a response's close is, and isn't
  told apart: its sends already restart `write_ms` there, and a sample only does the
  same, never shortening a longer deadline.
- **A floor of 16 KiB per `write_ms`.** Any fall counting kept a client reading at 600
  B/s, with MSS 536 and the smallest receive buffer, on a 6 MiB response at `write_ms` 2
  s; at the default 10 s the floor would have been a receive window's step per 10 s,
  around 120 B/s. `ACK_STEP` closes a client that acknowledges less than about 16 KiB
  per `write_ms`, 1.6 KB/s at the default, less what falls between its last send and
  the next sweep. A constant, not a setting: it's well below any reader worth keeping
  and well above a window's step.
- **Nothing on the request path.** The samples are a worker's array of 4 bytes a slot,
  up to the highest slot a sweep has sampled, and a sweep makes one `ioctl` for each
  connection whose output waits: 10,000 writers blocked on one worker cost about 7 to 8 ms
  of CPU a second, under 1 µs each, and moved an unrelated request's p99 from 0.25-0.55
  to up to 0.76 ms; per request, epoll's user instructions were unchanged, and io_uring's 6 more, 0.2%,
  in how gcc laid out its loop (2026-12-22, Ryzen 7 5800X3D, WSL2 6.18, one worker,
  `perf stat`, 200,000 requests on one connection, three runs). Sends and requests do no
  more work. Rejected: sampling only connections within two sweeps of their deadline,
  which cuts the `ioctl`s but would need the 16 KiB within those two sweeps, a floor of
  8 KB/s at any `write_ms`.
- **Limits.** The client sets the pace: it acknowledges in steps of its receive window,
  and one too slow to free a step within `write_ms` is still closed. Over loopback on
  Linux 6.18 (WSL2), with a 16 KiB receive buffer a reader at 64 KiB/s acknowledged at
  least every 0.4 s and one at 8 KiB/s every 1 to 3 s; with the default buffer, 8 KiB/s
  acknowledged every 8 to 16 s, and 16 KiB/s every 4 to 8 s (2026-12-22). A first sample
  can't tell progress from a stall, so a deadline moves from the second. A sweep runs
  when the loop's wait ends past the last sweep's second, and a wait lasts up to a
  second, so on a quiet worker sweeps come up to 2 s apart: with `write_ms` below about
  2 s, a slow reader keeps its response only where its first sample comes before the
  deadline, which no test can pin down; at 1 s, one run closed the 64 KiB/s reader on
  all three loops. `Config.ring_direct`'s descriptors are the ring's, which an `ioctl`
  can't reach: that mode keeps the old rule. Windows, where a send completes once when
  it's whole, and macOS, whose `SO_NWRITE` would be the nearest count, don't sample; how
  macOS wakes a full socket isn't measured.

## The shim keeps a connection's peer once it's asked for

Decided 2026-12-23, for a proxy that tells its upstream the client's address on every
request (task 098).

On Linux, `http::peer` makes a `getpeername` the first time it's called for a
connection, and the shim's `net_conn_peer` keeps the answer, by descriptor, until the
loop closes the socket; the connection's later requests and h2 streams, over TLS or
not, read it. One `getpeername` a request cost a proxy 4.4% of a small `GET`'s
instructions, most of it in the kernel.

- **A table in the shim, shared by the workers.** 20 bytes a descriptor, in blocks of
  1,024 (20 KiB) allocated as a descriptor in each first asks, for descriptors below
  1,048,576; past them, each call asks. A descriptor is one worker's from its accept to
  its close, and the next connection on its number may be another worker's. An entry's
  fields are atomics: a set stores the address words, then releases the port; a read
  acquires the port, then loads the words; a close releases a port of 0. On x86 these
  are plain moves, and the counts didn't move (task 098).
- **Cleared at every close.** `net_close` and the io_uring ring's close clear the entry
  before the kernel can give the number to another connection, and the loops call a
  handler with a connection's `Reply` only before its close. Only `http::peer` keeps
  addresses: `net_peer`, which a program may call on a socket it closes itself, asks
  each time. A program that never calls `peer` allocates no block: it has the 8 KiB
  table of block pointers, and each close, one a connection, a bounds check and the
  load of a null pointer; nothing runs on a request's path.
- **Tested.** `scripts/fixtures/peer_reuse.c` closes a connection whose peer was kept,
  has the kernel give its number to a connection from another address, and reads it
  from another thread; it passes under ThreadSanitizer. `peer_race.c` hands descriptors
  between four accepting threads and checks each kept peer against `getpeername`, and
  catches a clear made after the close. `test-http.sh`'s `peers` and
  `h2-peers` connect from two loopback addresses in turn on every loop.
- **Direct descriptors keep theirs at accept**, as before
  ([decision](#direct-descriptors-and-rings-past-the-first-behind-configring_direct));
  macOS and Windows still ask each call.

Rejected: a field in each loop's connection, which every connection would pay for,
5 to 8% of an idle HTTP/1.1 connection's 0.25 to 0.42 KB (task 079), whether its
program asks or not; taking the address at accept, which needs single-shot accepts on
io_uring, as only direct descriptors use, and a copy for every connection; a dense
table per worker, or one in Goose, whose globals are each worker's, which would cost
a descriptor's 20 bytes once in every worker, since each worker's descriptors spread
over the whole range; and a sparse map per worker, which would hold only its own but
needs hashing, deletion at each close, and growth, more code than the atomics for the
same result.

## A lane nobody waits on can wait without spinning

Decided 2026-12-24, for Waddle's access log (its task 010).

`http::mail_wait(box, ms, spin)` takes `spin`, true by default: false skips the 2,000
`PAUSE`s the wait spins on the box's count before it sleeps in the kernel. The spin
answers a sender that waits on the reply, such as a handler's `later` on a lane, a few
microseconds sooner. A thread whose mail nobody waits on, such as a log's writer, gains
nothing from it, and spins on a CPU the workers need: Waddle's writer, woken once a 64 KiB
batch, spent 93 user instructions and about 860 user cycles a request on it, 6.8% of a
64-byte `GET`'s user cycles with its log on, one worker on one CPU (5800X3D, WSL2).

Rejected: no spin for every wait, which would slow the lanes that answer; a flag at
`mail_open`, which would fix a box's waits to one kind where the caller of each wait
knows best; and a separate `mail_sleep`, a second name for the same wait.

## A request body's gzip is decoded whole, in the compression module

Decided 2026-12-24, for servers that take telemetry: the OpenTelemetry Collector
compresses what it sends with gzip unless told otherwise.

`http::decoded_body(req, body, out, limit)` gives a whole body without its
`Content-Encoding`, and the status to answer: 200, 413, 400, or 415.

- **A call, not a setting of the loops.** They hand over a body as it came, so a program
  that takes no compressed bodies pays nothing, and one that passes them on, as a proxy
  does, still can. The function is in `http.compression`, which already needs
  goose-compress.
- **One limit, for the body and for what it decodes to.** The body has been gathered
  within a limit by then, but the decoder also reads a run of empty members, which decode
  to nothing, so its input is bounded here too. There is no default, as in goose-compress.
- **gzip alone.** It's what clients send. Every other coding, and two applied one after
  the other, get 415, whose answer should name gzip in `Accept-Encoding` (RFC 9110
  section 15.5.16).
- **It returns the status and doesn't answer**, as `gather_piece` does, so a framework
  can answer in its own shape.

Rejected: decoding pieces as they arrive, which needs a decoder that streams, and which
a route that reads its body whole has no use for.

## At max_conns, idle connections give way to waiting clients

Decided 2026-12-24, for Waddle's task 014: HttpArena's keepalive-hoard and window-stall
hold 32,768 connections, as many as two workers' `max_conns`, and a new client waited in
the backlog behind them, unanswered, while the worker idled. Plod's entry survived them
only by a `max_conns` four times as large.

At `max_conns`, a worker keeps accepting while a connection is quiet, and each client it
accepts there takes the place of the one quiet longest, which closes then. Quiet
is between requests with nothing received, unread, or to send; an h2 connection with no
stream open and no frame or field block half read; or one that has sent nothing yet,
which on TLS is one whose handshake hasn't begun, as nginx counts it. One accepted in
the same pass, not read yet, isn't quiet, and the accepts at the cap wait for the pass's
other events, which may hold a request from one that seemed quiet. h2 ones get GOAWAY
once their preface has come, since it mustn't come before this side's SETTINGS, and TLS
ones close_notify, both sent at once before the close, as nginx sends them: a lingering
close would hold the slot the client needs. On a direct descriptor, which `send(2)`
refuses, they go through the ring, whose send is issued before the close cancels it.
With no connection quiet, epoll leaves clients in the backlog; the ring cancels its
accept, but a multishot accept, the emulation's accepting until `EAGAIN`, and direct
descriptors' accepts in flight take every client waiting at once. Those that none gives
way to yet are held, accepted with no connection, and placed as quiet ones give way or
connections close, first come first; while any is held, the ring doesn't accept again.
To the client, held is as the backlog is: connected, and waiting for an answer.

- **As nginx does.** When `ngx_get_connection` finds no free connection, nginx closes
  reusable ones, idle keep-alive connections and those waiting for a first request, from
  the end of a queue in the order they became reusable, up to 32 at a time, and closes
  the new one if none is, which it seldom takes: past its capacity it stops accepting
  (`ngx_accept_disabled`). HAProxy and Caddy leave new clients in the backlog; Envoy's
  overload manager can shorten idle timeouts, if configured.
- **Quiet longest first**, nginx's order: when each fell quiet is its deadline less the
  limit that set it, `request_ms` before a first request or h2 preface and `idle_ms`
  after. Nearest the deadline first, which puts a new connection before a keep-alive
  one, let a client accepted past the cap close one accepted a pass before it, its
  request not yet read, on direct descriptors. The time is a guess where a TLS
  handshake sent tickets, which moves a new connection to `idle_ms` and puts it later
  than it is: a field in each connection for the time alone would cost every program.
- **Per accept, not per sweep.** An earlier form closed, at each sweep, as many as the
  backlog held, which `TCP_INFO` counts on Linux alone. It left a second's wait, closed
  32 a sweep where the count was a guess, as where workers share a listener and another
  might take the client, and never helped the ring, whose accepts had taken the clients
  from the backlog already, and closed them. Closing for a client the worker has in hand
  needs no count, and costs where workers share a listener one close per client a full
  worker takes.
- **Off the request path.** Below `max_conns` nothing runs. At it, a scan of the
  connections keeps the 32 quiet longest, sorted; each accept takes the last that's
  still quiet, with the time it had, and a scan that kept fewer than 32 found them all,
  so that the next waits for the sweep, or for the next pass, where the scan saw one
  accepted in its own, not read yet. The ring drops those gone busy at each pass and
  cancels its accept once none is left, so that it holds few clients.
- **Held, not closed, on the ring.** Closing those its accepts took past the quiet ones
  reset clients that epoll and nginx serve: with 40 clients at a cap of 8, the ring
  served 8 and reset 32. Holding them costs a descriptor each, as many as an accept
  in flight takes once before its cancel, and nothing below the cap. While any is
  held, the ring wakes and scans again every 10 ms, not at the sweep: its sends
  complete a pass later, so a connection still sending at a scan falls quiet after it.

Rejected: a larger `max_conns`, which moves the cap; refusing at the cap, which turns
away clients that could have waited; a queue of quiet connections kept in order, as
nginx keeps one, at a cost on every request; a scan at each accept, which at 16,384
connections costs more than the accept; and one-shot accepts on the ring at the cap,
which would leave the clients past those quiet in the backlog, as holding them does to
the client's eye, at the price of an accept call of their own in each shim, the
emulation's and the completion port's too.

**HTTP/3 does the same** since 2026-12-31. Before, a worker with `max_conns` QUIC
connections ignored new clients, so one waited 30 s behind idle ones. Now one that comes at
the cap takes the place of the connection whose requests moved longest ago, among those past
their handshake with every request over and its response acknowledged (`h3_quiet_at`).
What differs from TCP:

- **A Retry comes first.** A UDP address can be false, so at the cap every new Initial is
  answered with a Retry, and only a client that returns its token ends another. It costs
  the client a round trip.
- **Silence where none is quiet.** A client takes one Retry, whose token holds for 10 s, so
  one sent then would run out while the client waits. Its first Initial, sent again, can
  still connect when a place comes free.
- **At most one scan a sweep finds none**, as over TCP, however many Initials come. A
  client that comes just as another falls quiet may wait for the next sweep and its own
  next Initial, about a second.
- **It closes at once**, with `H3_NO_ERROR`, rather than for three PTOs, which would keep
  the place. The worker remembers the connection IDs of the last 64, so that a late Initial
  of one's doesn't take another's place.
- **No marks.** `max_trusted` is TCP's alone, so clients that nobody knows can still push
  each other's idle connections out.

## Under a memory budget, what a client doesn't read waits in the loop

Decided 2026-12-25. This reverses, where there's a budget, the rejection of the mark on
every connection in [the decision on
files](#a-file-the-loop-sends-waits-in-the-file-while-its-client-doesnt-read).

Under a budget, each Linux TCP listener, TLS ones included, gets a `TCP_NOTSENT_LOWAT` of
16 KiB beside its small `SO_RCVBUF`, and accepted sockets inherit both. A send then gives
the kernel what the client's window lets out and about 16 KiB more, where before it took
up to the socket's send buffer, which autotuning grows to `tcp_wmem`'s 4 MB. The rest of
the response waits in the loop.

- **Why.** What the kernel had taken counted as sent, so a client that stopped reading was
  neither charged nor late, and it kept its bytes for `idle_ms`. 63 clients that each read
  700 KB of a program's files and then nothing took 20 to 27 MB of `sock`. A program in a
  64 MB box, with one worker, was killed in 4 of 5 runs over HTTP/1.1 with TLS and in 2 of
  2 without. With the mark none of 7 runs was, and `sock` stayed under 1 MB: the charge
  comes at once, and the budget sheds the oldest.
- **Not over h2 by itself.** There a connection's pass is made whole before it's sent, 1
  MiB at up to 2 workers, so the bytes move to the program: the same box was killed in 1
  of 2 runs. With `Config.h2_pass` at 64 KiB it wasn't in 4. The default pass stays, since
  a program in a larger box gains from it.
- **What it costs.** A 256 KB response took as long at 50 and 200 ms of delay as without,
  and 1 to 2% longer on loopback. 16 MB at 50 and 200 ms took 4% less and 1% more over
  HTTP/1.1, and the same over h2. On loopback, 16 MB varied more between runs than between
  builds.
- **Only under a budget.** Elsewhere a full send buffer spares the loop some sends, and
  the memory isn't short.

Measured on x86-64 Linux in WSL2, in Docker with one CPU and `serve`'s epoll emulation,
since Docker's seccomp profile refuses io_uring; the delays with netem, 5 runs each,
alternating. io_uring itself wasn't measured, nor HttpArena's rapid-reset, which the mark
killed on 2026-12-17 and which was mended on its own since (task 081).

## Held input is answered in place

Decided 2026-12-25, for Waddle's task 014. On `serve`'s loop, requests pipelined
behind an exchange that waits are held in a run from the spill pool, as before, and
reading stops once a read buffer's worth is held, as on `serve_epoll`. When the wait
ends, the loop answers them from that run in place: rbuf's unanswered rest goes back
just before what's still unread, and the answered front is freed, so that a request
answered from held input copies about a read buffer's bytes. Before, it copied all it
held into a new run for each request that waited, and a multishot receive's completions
already in the ring hold far past the read buffer, so that CPU grew with the square of
the input. Measured on Tiamat (Ryzen 7 5800X3D, WSL2, Linux 6.18), one run each: one
worker on CPU 0, whose handler calls `later` and then `wake` at once, as a proxy's
exchange waits for its upstream, and one connection that sends the GETs in one write;
the server's CPU seconds until all are answered, the same within 0.03 s on the emulated
ring and direct descriptors:

| Requests in the write | v0.8.27 `serve` | `serve` | `serve_epoll` |
|---:|---:|---:|---:|
| 1,000 (45 KB) | 0.01 | 0.00 | 0.00 |
| 5,800 (261 KB) | 0.45 | 0.05 | 0.03 |
| 20,000 (900 KB) | 1.48 | 0.19 | 0.14 |

`bench/count.sh` on the same machine, one worker, three runs, user instructions a
request against v0.8.27: 885.2 against 884.7 on io_uring and 921.3 against 920.9 on the
emulated ring with 16 requests in flight, and 1,901.9 against 1,893.7, and 2,485.8
against 2,479.6, with one in flight (2 million requests), at the same cycles. The code
that runs only with held input moved gcc's layout of `pump`; the `replaying` flag is
tested where a request's input ends. Waddle's `bench/counts.sh` `get64` (one worker on
one CPU, 64 connections, wrk for 5 s, two runs) took 15,487 to 15,491 user instructions a
request on io_uring against v0.8.27's 15,470 to 15,475, and 15,881 to 15,883 against
15,858 to 15,866 on the emulated ring, 0.1% more, with the same system calls: the same
layout, in a loop that also proxies.

A TLS client's close_notify that arrives while the connection holds requests behind a
send, past `Config.max_queued`, waits for them: the send's completion answers them, and
then OpenSSL, asked again, reports the close, as a plain client's FIN after its requests
leaves their responses to go. Behind a wait,
close_notify is the client gone, as a FIN is, on both loops.

Rejected: stopping reading as soon as anything is held behind a wait, which kept the
loop from seeing a client leave until the wait's end, where `serve_epoll` and nginx see
it at once, for no gain: holding a read buffer's worth in place costs the same; and the
held run in a slice-typed loop variable instead of the flag, which cost 340 instructions
a request, as gcc then kept `answer` out of `pump`.

## Pipelined requests aren't held back past a write buffer

Decided 2026-12-25, for Waddle's task 014, whose pipelining-flood ran through `serve`:
rejected. The change answered a connection's pipelined requests on `serve` a write
buffer's worth at a time (`Config.write_buffer`, 8 KiB): past it, `answer`'s callback
stopped between requests, and the loop held the rest unread until that send's
completion, a pass later, as nginx answers one pipelined request and posts the
connection's read event behind the others', and HAProxy bounds the events a poll takes
(`tune.maxpollevents`). The loop goes on answering until `Config.max_queued`, 64 KiB,
fills, as before, and `serve_epoll` still turns to other connections once a turn has
read `Config.max_read`, 16 KiB.

It cost deep pipelines a third of their rate and bought nothing measurable. On Tiamat
(Ryzen 7 5800X3D, WSL2 6.18), the bench server's `/plaintext` on one worker pinned to one
CPU, under `wrk -t 8 -c 2048 -d 12 -s scripts/pipeline.lua ... -- 256` (pipelining 256
deep on 2,048 connections), one run each, took 3.6 million requests a second with it,
5.5 without it, and 5.3 on v0.8.27, as each batch's 33 KB of responses went in four
sends; 40 requests from a new client beside that flood took 2.6 ms at the median with
it, against 1.8. Through Waddle, three runs each of its task 014's pipelining-flood on
the same machine, the new-client probes failed about as often with it as without: 3 of 20,
3 of 16, and 2 of 20 on v0.8.27; 3 of 19, 2 of 19, and 2 of 19 with held input answered
in place ([decision](#held-input-is-answered-in-place)); 2 of 25, 3 of 17, and 2 of 20
with the bound as well; and the container's verdict was 66.7 to 75% for all three. What
cut the flood's cost there was answering held input in place, which removed about 20%
of the worker's CPU and about 40% of its 503s.

## The shim calls io_uring itself, without liburing

Decided 2026-12-26, in task 101. `shim/uring.c` holds the part of liburing the ring uses,
about 300 lines over `io_uring_setup`, `io_uring_enter`, `io_uring_register`, and `mmap`,
with the structs and constants of the system's `<linux/io_uring.h>`. The package linked
liburing into every Linux program, also one that serves only with epoll. Ubuntu doesn't
install it by default, so a program needed `liburing-dev` to build and `liburing.so.2` to
run, from the build machine's version or newer.

The cost is that this code is now ours to maintain: its memory barriers, its rules for
when a submit enters the kernel, and what a later kernel's features need. What keeps it
small is that it serves one kind of ring, with `IORING_SETUP_DEFER_TASKRUN` and no
submission thread, on Linux 6.1 or later, so liburing's paths for older kernels and other
rings aren't there. Its functions keep liburing's names, whose man pages describe them.

- **Building needs kernel headers from Linux 6.1 or later**, where liburing brought its
  own. Ubuntu 22.04's are 5.15's, so a build there needs two newer headers
  ([Linux](development.md#linux)). With liburing nothing built there either, as its
  liburing 2.1 is too old.
- **A second ring never raises `RLIMIT_NOFILE`.** liburing raised the soft limit when the
  kernel refused a file table larger than it. The ring sizes its table from that limit, so
  this mattered only to a program that lowered the limit while it served with
  `Config.ring_direct`; its next ring now fails.
- **It isn't a header of its own**, since `goose build` doesn't rebuild a C file when a
  header it includes changes ([C interop](c-interop.md#where-the-shim-goes)).

Rejected: vendoring liburing, which is far more code than the ring uses; loading it with
`dlopen`, which keeps the dependency and hides it; and a build option, which leaves two
rings to test.

## An h2 connection is read between parts of a long response

Decided 2026-12-31, in task 102. Both loops wrote all that an h2 connection's windows
allowed before they read what its client had sent, so a request beside a response
through `MORE` had no answer in 12 s, and a canceled one went on for 300 MB. Now
`serve_epoll` reads once in each turn before it writes more of a response. `serve` keeps
its receive armed behind a blocked socket until it holds the read buffer's worth, and
acts on it when a send completes. Both also end a turn that the socket alone wouldn't:
`serve_epoll` after `ROUNDS` = 32 writes, on HTTP/1.1 too, and `serve` after `H2_TURN` =
1 MiB on h2. A handler that wrote slower than its client read kept the worker before.

- **Frames aren't acted on behind a blocked socket**, only read. Doing so would need
  a second path through the h2 driver, with its own limits on what those frames may bring:
  HEADERS and DATA bring answers, which wait for the socket so that one connection's
  output stays within its charge. So a client that sends a large upload before it reads
  its responses can still stop both sides, which RFC 9113 section 5.2.2 warns of.
- **The time a socket is blocked still doesn't count** toward `write_ms` for a stream the
  windows hold, since its credit may be among what was read and not acted on.
- **It costs nothing itself on small answers**, but with it gcc 15 no longer inlines the
  ring loop's `spin` into its caller, which costs h2c GETs 3 to 5% on `serve` (Docker,
  arm64, one worker). Forced inline, the new code costs what the old did, and the old
  code forced out of line costs the same 3% more. Goose can't inline a function that
  others return from, so this stays with the C compiler.

## Both loops share five policies, and keep their own I/O

Decided 2026-12-31, in task 102. The audit found fixes that had to be made twice, once in
each loop. Five policies are now written once, as plain functions that each loop calls
with its own state:

| Policy | Where | What was twice |
|---|---|---|
| Whether a slow reader's acknowledgements restart `write_ms` | `acked`, `refilled` in `http.goose` | All of it |
| When a stream that flow control holds expires, without the time its socket was blocked | `h2_stalled` in `h2.goose` | The time's rule, and the mark for `h2_answer` |
| Which TCP connection goes for HTTP/3's share of the budget | `fit_h3` in `budget.goose` | All of it |
| What a connection owes before its socket closes, on the ring | `finish` in `uring.goose` | A shorter copy where the loop ends, which didn't close a response's open file |
| Whether an h2 or HTTP/3 stream holds its body back | `holds_body` in `http.goose` | The test |

Compared with the loops before it, as the task asks: 35 lines of code fewer, and 42 to 44
fewer in each loop's file, comments included. No function takes a parameter that one caller
alone needs. The widest is `fit_h3`, with seven arguments, all of which both loops pass.
CPU time a request is the same within noise for HTTP/1.1, h2c, and h2 over TLS on both loops
(Docker, arm64, one worker, medians of 5). A plain server's code grew by 0.6%, and one with
TLS shrank by 0.5%.

Left apart:

- **`net_udp_buffers`**, ten lines that are the same in `shim/net.c` and `shim/kqueue.c`. It
  has no policy, was never fixed twice, and the header both include is about something
  else.
- **How the ring ends**: it closes sockets itself, not through `close_conn`, whose
  `ring_close` queues the close and detaches a send in flight. The ring might end before
  either is done, and then a file being sent would stay open.
- **Admission, mail and timers, deadlines, stop, and the exchanges of h2 and HTTP/3**: what
  is left there is each one's I/O, or bytes with different owners. Their policy is shared
  already (`roomy`, `retire`, `busy_ms`, `h2_moves`, `owes_408`).
