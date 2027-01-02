# Known issues

Environment traps and incidents met while building, testing, and benchmarking
goose-http, grouped by platform. A date records when an incident happened. Setup steps
are in [development](development.md).

## Every platform

### Goose's program cache fills the disk

Goose keeps each compiled program's generated C and build log in
`~/.goose/build/prog/`, one entry per program and source path, and never removes them.
Every worktree adds a full set for the tests it runs, so a day of parallel worktrees
reached 75 GB and nearly filled a disk (2026-12-10). The entries are rebuilt on the next
compile: delete those not recently used, such as
`find ~/.goose/build/prog -mindepth 1 -maxdepth 1 -mmin +120 -exec rm -rf {} +`, and
remove worktrees once their branch is merged.

### A client that shuts its side gets no deferred answer

A plain HTTP/1.x client that shuts its sending side after a whole request, as
`nc -N` and some proxies and test scripts do, gets an answer written at `REQUEST`, but
none to one that waits (`later`, `wait_socket`) when the loop sees the shutdown before
the answer is ready: it takes the shutdown as the client gone, and the handler gets
`CLOSED`. The loop sees it only after the bytes before it, so pipelined requests that
fill the read buffer can delay it past the answer, which then goes. Node and nginx do
the same; Go's `net/http` answers. A test of a deferred route keeps its sending side
open until the answer comes ([API](api.md#answers-that-wait)).

### A held upgraded connection outlives its client's shutdown

On both loops, an upgraded exchange whose wait holds a full input buffer
(`hold_input`) keeps going after its client shuts its side, until its wait ends or
the client stops reading. The loop reads to the end only after the bytes it holds,
which come as `BODY` once the hold ends; the read that finds the end then gives the
handler `CLOSED`. A publisher that holds its client's bytes while it waits for an
upstream ends the hold when the upstream takes more, so this lasts as long as that
wait.

### serve_epoll loses a wait's event while a file waits for the socket

On `http::serve_epoll`, a `WAKE`, `REPLY`, or `TIMEOUT` that comes while the socket
hasn't taken a file handed to the loop with `send_file`, or the bytes queued before
it, can be lost: when the socket can't take the rest of them in that turn, the loop
answers nothing until the file has gone, and the wait is over by then. Only such a
file loses it: with buffered output alone, the loop still calls the handler. `MORE`
comes once the file has gone and any request body has ended or was dropped
(`drop_input`); a large upload not dropped can deliver `BODY` and `END` first. The lost
event's wait goes back as at a return: its timer, for another exchange to wait with,
and `later_reply`'s address, which a late reply then finds `STALE`. The exchange's own
address goes `STALE` too, until the next `later`, and a `wait_on` at the following
`MORE` finds no wait to renew: a handler starts a fresh `later` or `later_reply` there.
A response that waits for the rest of its
body after a file can close short, or hang until a deadline closes it. `http::serve`
keeps the event. A fix that held the event until the file had gone was reverted
(2026-12-21): it wrote the handler's tail after a closing connection's shutdown, missed
bytes queued before the file, and a held `WAKE` let the loop drop a `REPLY` that came
after it. Until a fix, a handler that waits after a file waits from the `MORE` that
comes once the file has gone, not in the call that handed it over
([API](api.md#files)).

### A dropped upload's client must stop sending

After `drop_input`, an HTTP/1.x connection reads and throws away up to
`Config.max_drain` bytes, then stops reading. A client that writes its whole upload
before it reads its response, as curl and Python's `http.client` do, stalls once the
socket buffers fill, and `Config.write_ms` closes it. After the response, the linger
reads for up to `Config.linger_ms`, another 64 KiB and what's left of `max_drain`,
counted on the wire, TLS records with their overhead; each count is checked after a
read, so a read can pass it. The whole response is promised only to a client that stops
sending within those. One still sending when the response ends, or past them, can lose
the tail of it, whether or not it reads meanwhile: the connection closes with its bytes
unread, the kernel answers them with a reset, and the client's TCP discards what of the
response it hasn't read yet. A client
that reads while it keeps sending got 1.5 MB of a 3 MB response, and of 40 such
uploads at once, 0 got the whole response on `serve_epoll` and 2 on `serve`
(2026-12-21). A proxy in front, which takes the response before it forwards the rest
of the upload, isn't affected. On h2, a dropped
stream's DATA is thrown away as the connection's window lets it come, and a client
that keeps the stream's response window shut keeps the stream as long as it keeps any
stalled stream.

### A direct file outlives write_ms while its exchange waits

On `http::serve_epoll`, a client that stops taking a file handed to the loop
(`send_file`) while its exchange waits with `later` keeps the connection and the file
until the wait's limit, not `Config.write_ms`: the sweep leaves a waiting exchange
with nothing in its output to its own limit, and the file isn't counted there.

## WSL2 on Windows

### wrk's clock in WSL2

wrk 4.1.0 times requests with the wall clock, `gettimeofday`, and WSL2 steps its wall
clock back by about a millisecond every 30 s or so. wrk then counts each request in
flight across the step as a timeout, one per connection (64 for `-c 64`), with no slow
response behind them. `scripts/test-http.sh` ignores wrk's timeouts for that reason, and
`bench/run.sh` preloads `wrk-monotonic.so` to give wrk a monotonic clock.

### Kernel and toolchain

- Windows Update can stop WSL distributions and change the kernel. Check each run's
  `env.txt`; don't compare across a kernel change as if only the server changed.
  If Docker Desktop loses its WSL engine, restore WSL integration before running
  HttpArena.
- Run cargo and Zig dependency builds from a Linux filesystem cache. Cargo under
  `/mnt/c` can inherit Windows configuration; Zig package renames there can fail
  with `AccessDenied`. `bench/build.sh` uses its Linux cache.
- perf uses the WSL kernel and needs elevated access to hardware counters. A warning
  about `/proc/schedstat` doesn't by itself mean the recording failed.
- perf 6.18 in WSL2 resolved no symbols of the server, even built with `-g`, and
  `goose build` keeps none (2026-10-19). To profile, compile the generated C
  (`~/.goose/build/prog/server-*/server.c`, the newest with the change: a build in
  another checkout writes its own there) with the shims `http.build` lists, `-I` the
  Goose checkout's `src/runtime`, `-O2 -g -fno-omit-frame-pointer -no-pie`, and
  `-lm -pthread`, then resolve `perf script`'s addresses with `addr2line -f -i`.
- A Unix socket can't listen on `/mnt/c`: `listen` fails with `Operation not
  supported`. `test/run_tests.py` gives each test program a `TMPDIR` of its own in the
  system's temporary directory, and a test that listens on a Unix socket puts it there,
  as `test/outbound/outbound_loop.goose` does; one that put it in its working
  directory under `build/test/` failed from a checkout under `/mnt/c` (2026-10-19).
- Docker Desktop's host network is the Docker VM's, not WSL's loopback. HttpArena's
  readiness probes and cgroup reads use helper containers; published ports reach WSL.
  A container on the host network reaches a server in WSL at WSL's own address
  (`hostname -I`), not `127.0.0.1`, so `scripts/test-h3.sh` aims its client there
  (2026-10-24).
- The distribution's and Docker Desktop's virtual disks (`ext4.vhdx`,
  `docker_data.vhdx`) live on the Windows drive and only grow: what's deleted inside
  them frees nothing on Windows. Builds feed both. Each HttpArena run rebuilds entry
  images into Docker's build cache, and Goose keeps every program it builds under
  `~/.goose/build/prog`. On 2026-10-24 the drive filled: Docker's storage turned
  read-only during a build, and at the next start Docker Desktop took its
  still-attached data disk for an empty one and tried to format it. Prune after a
  benchmark session (`docker builder prune -af`, and `~/.goose/build/prog` folders
  older than a few days). After a large cleanup, quit Docker Desktop, run
  `wsl --shutdown`, and compact each disk with `diskpart`'s `compact vdisk`, as
  administrator. diskpart can't compact a sparse disk, and a sparse one
  (`wsl --manage --set-sparse`) makes Windows allocate as the guest writes, which
  costs writes during a run. If Docker's storage turns read-only, free space on the
  drive and run `wsl --shutdown` before starting Docker Desktop again.
- A file in WSL edited from Windows through `\\wsl.localhost` loses its execute bit,
  because the editor replaces the file. `git diff` shows the mode change; restore it
  with `chmod +x` (2026-10-24).

### WSL from a Windows shell

Name the WSL distribution explicitly: `wsl.exe -d Ubuntu`. Docker Desktop can change
the default to a distribution with no bash. For commands containing shell variables,
put them in a script and run `wsl.exe -d Ubuntu -- bash /mnt/c/.../script.sh`; the
intermediate shell can otherwise expand variables before bash sees them.

- The name `Ubuntu` isn't always 26.04: a machine can have an older distribution under
  it and 26.04 as `Ubuntu-26.04`. Check with `cat /etc/os-release` before a test run
  (2026-10-22). `wsl.exe --install -d Ubuntu-26.04` names it `Ubuntu-26.04`, and the
  commands here then take that name (2026-12-10).
- A distribution can vanish: on 2026-12-10 the desktop's `Ubuntu` was no longer
  registered (`wsl -l -v` listed only `docker-desktop`, and its package folder had no
  `ext4.vhdx`), and WSL had been updated to 3.0.5 with kernel 6.18.58.1; what removed
  it wasn't established. Its toolchain, clones, and caches went with it. Reinstall as
  [development](development.md#wsl2-on-windows) says, and keep nothing in WSL that
  isn't also elsewhere.
- Git in WSL can't use a worktree that Windows git made: its `.git` file names a
  Windows path, and every git command there fails with "not a git repository". Test
  Linux from a clone on WSL's own filesystem instead
  ([development](development.md#wsl2-on-windows)), which also builds faster than
  `/mnt/c`.
- A fresh distribution may lack `libssl-dev`, and the TLS tests then fail at CMake's
  "Could NOT find OpenSSL". Install the Linux section's packages in it.

- Git Bash rewrites POSIX-looking arguments. Set `MSYS_NO_PATHCONV=1` for a WSL call;
  PowerShell doesn't rewrite paths.
- A non-login script doesn't read the WSL profile. Export the oha path, and `GOOSE` or
  `GOOSE_COMMIT` when not using the release, inside it.
- Run cargo with `cd ~` first, or use WSL's `--cd` option, to avoid inheriting
  configuration from parent directories on the Windows filesystem.
- Keep a long benchmark's foreground WSL call open. A detached run may end when the
  call returns; a background server may instead survive and retain its port.
- Use different `PORT` values for simultaneous Linux and Windows HTTP tests. WSL's
  localhost forwarding can make one suite's listener visible to the other's port
  probe, which reports the port taken (2026-10-14).
- Bash reads a script's later commands from the file as it runs, so editing a running
  script changes what it does. Editing a benchmark script during its builds caused an
  unexpected EOF before measurement began (2026-10-14). Prepare a separate script for
  an extension.
- `pkill -f` inside `bash -c` can match and kill that shell, and killing strace doesn't
  kill the server it started. Kill by PID.
- Windows and WSL git record different file stats. The first WSL diff after Windows
  git can reread the whole checkout, delaying benchmark startup.
- A WSL `git push` stalled after fetch had succeeded, while Git for Windows pushed
  the same commit successfully (2026-10-14). End the stalled push by PID before
  retrying from Windows; both Git installations share this checkout. The cause
  wasn't established.
- WSL's `/tmp` was empty again in a later call from Windows, after its VM restarted
  between calls (2026-10-19). Keep what a later call needs under the home directory.
- A pinned Goose commit built in WSL leaves its CMake cache in
  `build/goose-<commit>/build/`, and Git Bash's `scripts/goose.sh` then fails in the
  same tree: "The current CMakeCache.txt directory ... is different than the directory
  /mnt/c/... where CMakeCache.txt was created". A short hash in `GOOSE_COMMIT` can't be
  fetched. For Windows in the same tree, clone that checkout into another directory
  under `build/`, build it with CMake, and set `GOOSE` to its
  `build/Release/goose.exe` (2026-10-19).
- Git for Windows 2.45 writes absolute Windows paths in worktree `.git` files that
  WSL git can't follow. A relative `gitdir: ../goose-http/.git/worktrees/<name>`
  works for both.
- Windows Python defaults can write cp1252 and CRLF, and shell heredocs add another
  escaping layer ([line endings on Windows](#line-endings-on-windows)).

## Linux

### A killed io_uring server's listener outlives it

A server on io_uring that a signal kills, rather than stops, keeps its listener open
for a few milliseconds after the process has exited: the multishot accept holds a
reference to the socket, and the kernel tears the ring down on a workqueue after the
exit. A successor binds the same port beside it, since both set `SO_REUSEPORT`, and the
kernel can hand a new connection to the dying listener, which resets it as it closes.
A readiness probe that lands there passes before the successor listens, and the next
connect is refused. With `http::stop_on_signals`, `SIGTERM` stops the loop instead,
which cancels the accept and closes the listener before the process exits. The epoll
loop's listener closes with the process either way. `http::open_listeners` finds the
port taken in that time and returns `EADDRINUSE`, so a program restarted at once after a
kill can need a second try.

`scripts/test-drain.py` restarts `examples/drain.goose` on one port, from `LOOP=uring`
to `LOOP=epoll`. Before the example called `stop_on_signals`, the epoll half failed
with `ECONNRESET` or `ECONNREFUSED` in 11 of 40 runs in an arm64 Linux container with native
io_uring (kernel 7.0, Docker Desktop on macOS): `waitpid` returned with the uring
server's listener still in `/proc/net/tcp`, for 2 to 6 ms (2026-10-23).
`scripts/test-drain-turns.py` does the same with `scripts/fixtures/drain_turns.goose`,
whose epoll half failed with `ECONNRESET` once in WSL2 before the fixture called
`stop_on_signals` too (2026-10-25).

### Two test runs on one machine share the default ports

Every server the test scripts start sets `SO_REUSEPORT`, so a second checkout's test
run binds 29080 and 29443 beside the first one's server instead of failing, and the
kernel spreads the first run's connections over both. On 2026-12-12 in WSL2,
`scripts/test.sh` failed in `test-http.sh` with `absolute-form: 404` and then with a
slow `h2load`, while another checkout's `scripts/test-h3.sh` ran `examples/h3` on the
same ports. `ss -ltnp '( sport = :29080 )'` shows every process listening there. Run
one test suite at a time, or give one a network namespace of its own, which needs no
root: `unshare -rn sh -c 'ip link set lo up && exec scripts/test.sh'`. The namespace
has no internet, so run once outside it first, for what the scripts download, such as
h2spec. `PORT` moves most
scripts, but not `test-examples.sh`, which needs 8080. `scripts/test-h3.sh` can't run in
the namespace, since its client runs in Docker on the host's network, so give it `PORT`
and `TLS_PORT` instead.

### A ring torn down with a gathered send in flight keeps its blobs' references

`ur_destroy` (`shim/uring.c`) doesn't free the sends io_uring still has in flight: only a
completion says when the kernel is done with their bytes. A gathered send among them
(`send_shared` on io_uring) keeps its shared blobs' references, so those blobs are never
freed. The ring is torn down only as its loop ends, so a process that stops leaks
nothing that outlives it; a program that runs a loop again in the same process keeps
those blobs. The emulated ring sends synchronously and frees every queued send at
teardown (2026-10-28). IOCP's `ur_destroy` (`shim/iocp.c`) frees nothing, for the same
reason, so there every gathered send still queued at teardown, in flight or not, keeps
its references (2026-10-30).

### Parallel tests and a cold package cache

`test/run_tests.py` builds its tests in parallel, and on a cold `~/.goose/build` several
tests that import goose-tls configure and build its CMake directory at once. They fail
with "The C compiler identification is unknown" or ranlib's "'libgoose_tls.a': No such
file". Run the TLS tests once with `-j 1` to fill the cache; parallel runs pass after
that. Seen in a fresh Ubuntu 26.04 x86-64 container (2026-11-07).

### The ALPN refusal check on Ubuntu 24.04

`scripts/test-http.sh`'s TLS checks offer ALPN `spdy/3` and expect the
no_application_protocol alert. With Ubuntu 24.04's Python and OpenSSL 3.0.13, the client
reports the alert as `[SSL] unknown error`, so the check fails and `scripts/test.sh`
stops there. The same tree passes in Ubuntu 26.04, so test in a 26.04 image
(arm64 Docker on macOS, 2026-11-12).

### The examples' stage under a PORT override

`scripts/test.sh` exports `PORT`, and `examples/h3` takes its ports from it, while
`scripts/test-examples.sh` polls the fixed ports 8080 and 8443. With `PORT` set, the
suite's last stage fails with "h3 isn't listening after 10 s". Run
`scripts/test-examples.sh` on its own without `PORT` (2026-12-11).

## Benchmarks

- When V fails to compile the C it generated, it downloads a V release and retries with
  it, unpinned. A missing `liburing.h` did that once; a build whose output mentions
  `v1-fallback` didn't use the pinned V, so fix the cause and rebuild.
- wrk rounds connections down to a multiple of its thread count. Give it a thread
  count dividing each cell's connection count. wrk 4.1.0 also needs a space after
  the colon in `-H "Host: tfb-server"`.
- oha with `-z` aborts the requests in flight at the deadline and lists them as
  errors. A request count avoids them.
- Check status counts when benchmarking `/later` with a small `MAIL_SLOTS`: the
  benchmark backend drops replies on `FULL`, and the resulting wait timeouts can
  dominate a fixed-count run's rate. The
  [WAKE measurement](../bench/results/2026-10-14-mail-wake-method.md#results-and-limits)
  records this with 256 connections and 64 slots per worker (2026-10-14).
- HttpArena validation can leave its watchdog holding output open until
  `VALIDATE_TIMEOUT` expires. Read output as it arrives instead of piping it to
  `tail`.
- vanilla-epoll's JSON build with `-gc none` leaks enough memory to exhaust the VM.
  Leave those cells out of unattended matrices or isolate them in their own run.
- A distribution's firewall filters loopback too. On Bazzite 43, `nf_tables` and
  `nf_conntrack` took 10-16% of a one-worker server's CPU under h2load on 127.0.0.1
  (2026-10-20), as kernel time charged to the server. Say whether such rules were
  loaded when comparing kernel instructions between machines.
- Rootless podman on Bazzite 43 can't pin a container: systemd delegates only `cpu io
  memory pids` to the user's cgroup, so `--cpuset-cpus` fails with "controller `cpuset`
  is not available" (2026-10-21). HttpArena's harness pins its server and load
  generators that way. Delegating `cpuset` too, with a drop-in for `user@.service`
  (`[Service]` and `Delegate=cpu cpuset io memory pids`) and a new login, should let it
  run; this wasn't tried. `--ulimit nofile=1048576` and `--network host` work rootless.

## macOS

- A macOS CI job that GitHub cancels after 15 minutes, with no runner, no steps, and no
  log, never started. Its annotation reads "The job was not acquired by Runner of type
  hosted even after multiple attempts". GitHub tries for a runner at 0, 5, and 10
  minutes, then gives up. Between 2026-12-10 and 2026-12-18 this happened to one macOS
  job in nine, mostly between 09:00 and 21:00 UTC. Rerun it with
  `gh run rerun <run id> --failed`.
- macOS holds closed client ports in `TIME_WAIT` for 30 s. Wait between large client
  runs, or close with a reset (`SO_LINGER` of 0 s) once the answer has come, as
  `test-http.sh`'s `many` does for most of its 10,000. Count remaining sockets with
  `netstat -an -p tcp | grep -c TIME_WAIT`.
- Two checkouts' `scripts/test.sh` at once share the 16,384 ephemeral ports
  (49152-65535), and `test-http.sh`'s `many` holds 10,000 of them at once. A second run's
  `many` beside it then fails with `Can't assign requested address` or a connect timeout,
  on any loop (2026-10-19). Run one suite at a time; a distinct `PORT` doesn't help.
- `kern.ipc.somaxconn` defaults to 128 and caps every listen backlog, whatever the
  server asks for; `sudo sysctl kern.ipc.somaxconn=4096` raises it until reboot. A
  burst of connects past it fails while the server is short of CPU: `many` opening all
  10,000 at once failed on the 3-CPU CI runner with a connect timeout (2026-12-10),
  as macOS 26.7 there drops a SYN to a full backlog (`net.inet.tcp.syncookie` is 0),
  and locally under CPU load, one worker or four, with `Connection reset by peer`. So
  `many` keeps at most 100 clients waiting on the server, and still holds all 10,000
  open at the end.
- macOS 27.2 answers a SYN to a full listen backlog with a SYN cookie
  (`net.inet.tcp.syncookie` is 1), so the connect completes and the connection is then
  reset, where Linux drops the SYN and the connect times out (2026-12-10). The outbound
  tests' connect timeouts failed for it; the tests written on macOS 26.3 passed there.
  On macOS, `lo0` owns only 127.0.0.1 but routes all of 127/8, so a connect to
  127.0.0.2 gets no answer and times out, with no network. The outbound tests use it
  where 127.0.0.2 can't be bound.
- On macOS, a client on loopback can miss the reset of a connection that is closed with
  data in flight, and then sees it open until it sends (2026-12-31). A program without
  goose-http lost 101 of 623 under load, and none of 362,392 on Linux. A test that waits
  for a reset sends something while it waits, as `h2_upload_budget` does. A client that
  can't, since its buffers are full, looks for the server's end with `lsof`, as
  `test-http.sh`'s `slow` does: under load, 10 of 63 such clients that saw no reset after
  10 s had lost it (2027-01-02).
- On macOS, a socket whose program has stopped reading can go on taking bytes past its
  receive buffer, some 5 MiB a second: 35 MiB lay unread on one with a buffer of 1.2 MiB
  (`SO_NREAD`, 2026-12-31). What a client could send doesn't say what a server read.
- `lsof` resolves `/var` and `/tmp` through `/private`. Match resolved paths when
  checking open files.
- Apple's `nc -N` means keepalive probes, not OpenBSD's shutdown-after-input.
  The echo test checks nc's help and uses `-w 2` otherwise.
- Native loopback comparisons are kernel-limited; see
  [measurement limits](results.md#m1-pro-macos-native). Separate `SO_REUSEPORT`
  listeners can also leave a competing server using only one worker.
- `sample PID 5` profiles without sudo, but includes time blocked in `kevent`.
  `/usr/bin/time -l` reports retired instructions and elapsed cycles, including
  kernel work, after the process exits. It is less precise than fixed-count perf
  comparisons for changes of only a few instructions.

### Docker on macOS

- Passing an export's file list through xargs can produce several archives, and
  extraction stops after the first. Export as one archive
  ([development](development.md#docker-on-macos)).
- In a `linux/amd64` container under emulation on Apple silicon, `scripts/goose.sh`
  fails to extract the linux-x64 release: tar reports "Cannot open: Function not
  implemented" for each file. Run `GOOSE_ASSET=linux-x64 scripts/goose.sh` on the Mac
  to download and extract it into the tree, then set `GOOSE` to that build in the
  container (2026-11-07).
- Transparent huge pages can inflate RSS relative to WSL. Record their setting;
  disabling them with `prctl(PR_SET_THP_DISABLE)` gives measurements with 4 KB pages.
- The VM can hide the CPU part number. `bench/build.sh` selects Zig's `apple_m1`
  rather than a generic arm64 target for this host.
- Tina can require `--security-opt seccomp=unconfined` to map its shard memory.
  Keep its `[FATAL]` lines when inspecting logs.
- A container's connection to a server on the Mac through `host.docker.internal` can
  time out while the server answers the Mac itself at once: Autobahn's fuzzing client
  lost one in section 9, after several MB of messages, in about one full run in four,
  and stopped there (2026-10-19). `scripts/test-autobahn.sh` runs the cases a run didn't
  reach again. A file the container writes to a mounted directory can also reach the
  Mac stale, and one the Mac writes reach the container stale or not at all, so the
  script passes its configuration and results through the container's stdin and
  stdout.
- inotify doesn't see changes to a directory mounted from the Mac, so
  `test/http/file_watch` fails there with "the inotify watch is off". Run
  `scripts/test.sh` in a container on a copy in its own filesystem: mount the tree
  read-only and `cp -a` it before the run (2026-12-17).
- The REST server, `bench/rest/goose/rest.goose`, calls glibc's `mallopt`; on macOS its
  sidecar `rest.build` links a no-op stub, so it builds natively there, with no
  `mallopt` effect on its memory (2026-12-17).
- The VM's wall clock can step forward mid-run. `http_client.py` times with
  `time.time()`, and a step during `later` failed a 0.2 s reply as taking 1160 s
  (2026-10-19). Rerun the suite when a time check fails by minutes.
- Counting a request's instructions under valgrind 3.22 in an arm64 container
  ([development](development.md#docker-on-macos)) has limits by loop (2026-10-30).
  On epoll, valgrind runs out of address space after about 4,500 requests, so the two
  totals stay below that. The io_uring server doesn't exit on SIGINT or SIGTERM
  under valgrind, so cachegrind, which writes its counts at exit, gives none there;
  callgrind does, with `callgrind_control -d`, but only for some builds: d36d06c2's
  and d81c640c's servers ran out of address space at their first request, with
  137 GB mapped, and 4e7eaec3's ended at its first, while 474187c8's and bd6a7d2a's
  served 1,300 requests. Both servers run under
  `--tool=none` and natively, so the limit is callgrind's, and an io_uring
  comparison needs both builds to pass under it.
- Under callgrind 3.26 (2026-12-10), the epoll server built with Goose v2026.4 runs
  out of address space after about 2,100 requests on one keep-alive connection, with
  137 GB mapped, and the v2026.6 build serves 4,200. `bench/gate.sh` counts 1,000
  after 200, on a fresh server per scenario.
- Under callgrind 3.26 (2026-12-19), the epoll server of v0.8.9 (`970f61c8`, Goose
  v2026.6) didn't start in Docker Desktop on an M1 Pro: `goose runtime error: cannot
  reserve data stack address space`, before its first request, so `bench/gate.sh` got
  no count at base or head. On x86-64 (Docker Desktop on WSL2, kernel 6.18.58.1) the
  same happened at v0.8.9 and `6b97902b`, under `--tool=none` too, so it's valgrind's,
  not callgrind's (2026-12-20). On Linux, `bench/instructions.sh` and `bench/count.sh`
  under perf count instead.
- Under callgrind 3.26 (2026-12-10), the TLS build (`TLS=1`, Goose v2026.6) runs out
  of address space at its first TLS handshake, with 137 GB mapped, on epoll, uring,
  and uring-epoll alike, so `callgrind_control` gets no count over TLS. Cachegrind
  (`--cache-sim=no`) serves it, and that build exits on SIGINT on io_uring too: a TLS
  request's count is the difference between a server that served 200 requests and
  one that served 200 + N, over N. `perf stat` is no way around it there: Docker
  Desktop's VM (kernel 7.0.14-linuxkit) has no instruction counter.
- A count on one connection depends on the machine's load when the server and the
  client run on separate CPUs: whether the server's next read finds the request or
  waits for it changes the loop's work. Across runs beside other work, the same build
  counted from 2,840 to 3,130 instructions a request on `/plaintext`. Pinned together
  on one CPU, runs agree to 0.01% (2026-12-10).

## Windows

- With only Visual Studio 2022 17.6, MSBuild rejects Goose's C standard when building a
  checkout: `Element <LanguageStandard_C> has an invalid value of "stdclatest"`
  (2026-10-12). Install the Visual Studio 2026 Build Tools.
- The Windows Performance Toolkit of the Windows 10 SDK, 10.0.20348, can't read a trace
  that `wpr` records on Windows 11 10.0.26200: `xperf -a profile` stops with
  `ISession::ProcessEvents [0x80070032]` (2026-10-12). Read it with the current Windows
  Performance Analyzer, from the Microsoft Store.
- `wpr -start CPU` and `wpr -stop file.etl` need an elevated shell. `wpr -stop` takes a
  minute or more to write the trace; Ctrl+C in that time cancels it with `0x800704c7`
  and discards the recording, and the next `wpr -stop` finds no profile running.
- `Get-Process`'s CPU times print with the locale's decimal separator, a comma in some
  locales; `bench/oha.sh` formats them with the invariant culture.
- The default listener is 127.0.0.1. Explicit IPv4 and IPv6 addresses are supported;
  listening elsewhere can raise a Windows Defender Firewall prompt.
- A connection to a port nothing listens on is refused only after Windows retries for
  about 2 s, so a client with a shorter timeout sees a timeout, not a refusal.
- Python's `os.kill(pid, signal.SIGTERM)` ends a process at once, as `TerminateProcess`
  does. For a graceful stop, start the server with `CREATE_NEW_PROCESS_GROUP` and send
  `signal.CTRL_BREAK_EVENT` to its PID; a path for `subprocess` must be absolute
  (`cygpath -m "$PWD/build/server.exe"`).
- A send to a peer that has closed fails with `WSAECONNABORTED`, which the shim reports
  as `ECONNABORTED` (103), as libuv does; Linux gives `EPIPE` or `ECONNRESET`
  (2026-10-22). A check for a closed peer takes all three.
- On IOCP, `serve` refuses a TLS listener and a second listener with `ENOSYS`, where
  the other loops refuse a TLS listener without goose-tls with `EINVAL`
  (2026-10-22).
- A program that imports goose-tls builds it, whose CMake step stops at "Could NOT find
  OpenSSL" without OpenSSL 3 (2026-10-22). Install it as
  [development](development.md#windows) says.
- `net_udp_open` fails on Windows, so `test/h3/send_stall.goose` is left out there
  (2026-12-10).
- A file's modification time moves on the system clock's tick: 15.6 ms by default, but
  0.5 ms on a machine where a program has raised the timer resolution. Two writes
  within a tick leave the same time, so a test that rewrites a file in place at the same
  size waits a tick first; on a fine tick, a test that forgets passes locally and fails
  on the GitHub runner (`test/http/file_watch`, 2026-12-18).
- On a loaded GitHub Windows runner, the first TLS handshake of a process took over
  300 ms before its ClientHello was sent, and once more than a second
  (`test/client/deadline`, 2026-12-18). A test that times a handshake makes one first.
- h2spec v2.6.0 has a Windows release, `h2spec_windows_amd64.zip` (SHA-256
  `57b608578bd9c8c3b6b821c2ab64925a6caee16185b356fff611a7a86fe8e697`), but
  `scripts/test-h2spec.sh` fetches only the Linux and macOS ones, and the benchmark
  server serves h2c on a second listener, which IOCP doesn't take. A program that
  serves h2c on its only port (`Config.h2c`) passed all 146 tests on IOCP
  (2026-10-22).

### On Windows, a close can lose an answer that was sent

Windows takes a send of any size into its own buffers when they're empty, so the loop
takes the answer for sent while the client has read little of it. A close then can cut
the answer short. On the GitHub runner, a client that hadn't read its 32 MiB gave way to
another at `Config.max_conns`, and got less than all of it (`test/http/trusted_turns`,
2026-12-29). It isn't about `Config.max_trusted`: a quiet connection that gives way
without it is closed in the same way. On Linux and macOS the kernel still sends what it
took. Leave `max_conns` room for slow readers.

For the same reason a client that doesn't read isn't counted in `Config.memory_budget`
there: 32 MiB for each of three clients met no limit that two should have. The two tests
set `SO_SNDBUF` to 0 on Windows, which has a send wait for its client.
[Task 104](../tasks/104-close-after-send-on-windows.md) has what to do about the close.

### Line endings on Windows

With `core.autocrlf=true`, `.c`, `.goose`, and `.md` files are CRLF on disk and LF in
git, while `.gitattributes` keeps `.sh`, `.py`, and the golden files in `test/expected/`
LF. A scripted search and replace that
assumes LF finds nothing in a CRLF file, and one that writes `\n` turns a whole CRLF file
into a one-line-per-change diff. `\r`, `\n`, and `\` inside a heredoc pass through two
rounds of escaping and come out as raw control bytes or literal text. An editor that
keeps each file's endings needs no escaping.

### Git Bash

- Back-to-back runs of `scripts/test.sh` leave thousands of connections to port 29080
  in `TIME_WAIT`, which Windows keeps for 240 s. A run started before they drain fails
  at random with client connect timeouts (`TimeoutError`, `WinError 121`, or
  `WinError 52`), anywhere from `keepalive` to `many` (2026-10-12). Wait until
  `(Get-NetTCPConnection -State TimeWait | Measure-Object).Count` is low again. Windows
  has 16,384 ephemeral ports; changing the server's `PORT` doesn't replenish them.
  A drained stack isn't always enough: on 2026-10-19, `many` failed with `WinError 121`
  in two of three `scripts/test.sh` runs started with fewer than 200 connections in
  `TIME_WAIT`, while load tests ran in WSL2 on the same machine; four runs of
  `test-http.sh` alone, three under that load, with and without `nice -n 19`, passed.
  Rerun before suspecting the IOCP loop.
- A Linux build in the same tree leaves an ELF `build/server` beside `build/server.exe`,
  and Git Bash runs `build/server` first, which fails with "Exec format error". The test
  scripts name `build/server.exe` on Windows; do the same by hand.
- `ulimit -n` fails, and wouldn't reach a native program anyway.
- Git Bash's `kill` doesn't always end a native program. The test scripts end the server
  with `taskkill //F //PID` and the Windows process ID from `/proc/$pid/winpid`.
- `cd dir && build/server.exe ... &` puts the whole list in a background subshell, so
  `$!` and its `/proc/$!/winpid` name the subshell, and `taskkill` on that PID leaves the
  server running. Start the server alone with `&`, after the `cd`.
- MSYS rewrites arguments that look like paths, so `cmd /c` becomes `cmd C:/`. Run it
  with `MSYS2_ARG_CONV_EXCL='*'`. Writing `//c` with path conversion turned off
  (`MSYS_NO_PATHCONV=1`) passes `//c` through, and leaves `cmd` waiting for input.
- Git Bash's `tar` reads an archive path that starts with a drive letter, such as
  `C:\Users\...\tree.tar` from `$TEMP`, as a remote host, fails with "Cannot connect
  to C: resolve failed", and extracts nothing. Pass `--force-local`, or a `/c/...`
  path.
- Git Bash's mingw curl 8.7.1 has no HTTP/2: `--http2-prior-knowledge` fails with
  "the installed libcurl version doesn't support this" (2026-10-22).

### MinGW-w64

The [MinGW-w64 check](development.md#check-the-windows-shims-without-windows) warns
twice about code that MSVC builds as intended: MinGW has no `SOMAXCONN_HINT`
(`shim/net_win.c`), and a sign comparison in `shim/iocp.c` (2026-10-12, at `551ee19`).

## ARM under Docker

- Under Docker Desktop's file sharing, git in a container can see a mounted directory
  as another user's and refuse it ("detected dubious ownership"), which stopped the
  fetch of `examples/compress`'s package. `scripts/test-aarch64.sh` sets `safe.directory`
  through git's environment.
- `goose build --cc` takes the names `gcc`, `clang`, and `cc`, or a path, so a cross
  compiler goes by its path: `--cc /usr/bin/aarch64-linux-gnu-gcc`. A bare
  `aarch64-linux-gnu-gcc` fails with "unknown C compiler name".
- `kill %1` in a `sh -c` script does nothing, because a non-interactive `sh` has no job
  control, and a `wait` after it waits forever. Kill by `$!`.
