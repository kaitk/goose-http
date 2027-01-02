# 105: A test suite that takes much less time

Status: in-progress

On GitHub, the run for `v0.10.0` on 2026-12-29 took 11 minutes on Windows, 21 on macOS, 25 on
Linux, and 16 more for the fuzzer, which waits for Linux. Every release of this package waits for it, and
the packages that import it wait for the release. Plod has the same question in its
task 074.

`test/run_tests.py` already runs its tests in parallel. The rest of `scripts/test.sh` goes
one at a time: the typechecks, each loop's build and `scripts/test-http.sh`,
`scripts/test-h2spec.sh`, and the examples. On macOS, `drain` also waits up to 60 seconds
between them, until closed connections have let go of their ports.

Measure first: the time of each step on each system, and how much of it is waiting. Then
to look at:

- Run what doesn't measure load at the same time, each on ports of its own.
- Keep load runs alone, and ask how long each must be to find what it looks for.
- Avoid the wait on macOS, for example with the client on several loopback addresses.
- On GitHub, a job for each loop, and the fuzzer beside the tests.

Then ask of each test whether it is needed at all. Say what fault it finds that no other
does, and:

- Drop one that finds nothing of its own, or that tests what can no longer break.
- Merge those that build almost the same program to look at one thing each.
- Rewrite one that is slow for what it finds, such as one that waits on the clock or
  serves a program for what a small test could show.

List each that is dropped, merged, or rewritten, with the reason. A test that came with a
fix stays, or its fault is caught elsewhere, shown by putting the fault back.

Five limits have no test yet (**no test** in [the matrix](../docs/protections.md)). Write
theirs last, once it's settled which tests stay and what they share:

- `budget_limit`: the cgroup's limit is the budget by default. It needs a process in a
  cgroup with a limit, on Linux.
- `h2_pass` on `serve_epoll`: what a connection's new streams add before the socket takes
  some.
- `TIMERS_A_PASS`: the ring ends 64 waits a pass. `timer_table` covers the function, not
  the ring's use of it.
- `h3_ready`: 8 batches of 32 datagrams a turn.
- `h3_flush`: 256 datagrams a connection a turn.

Tests that run at once change what a test on the clock sees. Two failed on macOS for the
system's sake, not the server's ([known issues](../docs/known-issues.md)): a client can miss a
reset, and a socket can take far more than its buffer. Measure on the server's side, or in
simulated time as the `h3_update` test does, rather than by what a client could send.

Have a second reviewer, Codex for one, read the plan and that list before anything changes.

## What changed

The tests in `test/` stay; none was dropped. The steps are in
[development](../docs/development.md#run-every-test).

- The runner builds every test first, a build per processor, and then runs them, most of
  which wait, two at once for each processor. It was 12 more than there are processors,
  with which `budget_shed` and `later_waits` failed on GitHub's macOS. It no longer typechecks what it
  builds anyway.
- Of the five tests that fill socket buffers, one run goes at once for three processors,
  so three on the Mac. With all ten, macOS
  denied 28,000 to 47,000 requests for buffers in each pass, and in one full run of ten
  `client/deadline`'s connect took over 300 ms. With three it denied 0 to 3,900, and the
  tests take 30 s to run rather than 23. The runner prints the
  count: on GitHub's macOS, 62,000 to 67,000 in the worse
  part with three at once, and 37,000 to 41,000 with one.
- `scripts/test.sh` builds everything else at once, and runs the loops' HTTP tests, h2spec,
  the echo servers, the examples and the drain fixtures side by side. What measures CPU
  time, memory or load runs alone after them.
- Most of the 10,000 connections of `many` close with a reset, and the echo test opens
  600 rather than 12,000, so no run waits for ports on macOS.
- GitHub runs the tests in parts, a job each, and the fuzzer beside them. `every-test`
  fails if the parts leave one out.

### Times

Mac: M1 Pro, macOS 27.3.1, on AC power, kept awake, no other suite or benchmark running,
from a clean clone. Before is one run of `24cdb216`; after is ten in a row of `644372ee`
on 2027-01-02, with steps from the last.

| Step | Before | After |
|---|---:|---:|
| Typechecks of the server and the examples | 32 s | |
| `test/run_tests.py` | 301 s | 198 s: 168 to build, 30 to run |
| HTTP tests and h2spec of both loops | 265 s | 77 s, beside the three below |
| Drain fixtures | 84 s | 15 s, and some alone |
| Examples, with their builds | 80 s | 1 s |
| Echo servers | 9 s | 4 s |
| The server's build; after, every build but the tests', and what runs alone | 18 s | about 54 s |
| The whole suite | 787 s | 326 to 335 s, 42% |

Linux: a fresh `ubuntu:26.04` arm64 container on the same Mac, 10 processors and 7.7 GB,
with all four loops and no h2spec, which has no arm64 build: 443 to 454 s. It wasn't
timed before. GitHub's run of `24cdb216` took 58 minutes from start to end: Linux 42,
macOS 29, Windows 15, and the fuzzer 16 after Linux.

### Dropped, merged, and rewritten

Each fault was put into a scratch copy of the library, and the run failed and named the
test, or the part (`in h3_stops`). Where one test covers several limits, there's a fault
for each.

| Test | Change and reason | Fault put back |
|---|---|---|
| `test-http.sh`'s wrk run of `/json` | Dropped: h2load's finds the same. h2load now fails a connection that gets nothing for 10 s | One send in 15,000 reported but not made |
| `test-http.sh`'s pipelined wrk run | 1 s, from 3: it checks responses, not speed | |
| `many`, `test-echo.sh` | Fewer closes that hold a port | Accepts past 2,000 closed; `SIGPIPE` on a send |
| `max_queued`, `memory_budget`, `no_tls`, `require_ring` | Merged, `startup`: each only calls a loop that refuses to start | Each one's refusal left out or given another error |
| `h3_update`, `h3_limits`, `h3_lost_reset`, `h3_resets`, `h3_stops`, `h3_floods`, `h3_wait_idle` | Merged, `h3_simulated`: the same program in simulated time | A key update before the last is acknowledged; 100 times the forged packets; a lost reset not sent again; a reset stream's rest not skipped; no `STOP_SENDING` at a resumed answer; 1,000 times the resets; no PING while a handler waits |
| `h3_retry`, `h3_give_way`, `h3_gaps` | Merged, `h3_admission` | A token without the address; the place given before the packet is read; a gap past the limit closing the connection |
| `field_sections`, `request_trailers`, `response_trailers`, `unknown_length`, `gather_budget` | Merged, `h3_requests` | A content-length that isn't digits; DATA after trailers; trailers left out; BODY after an early answer; no `STOP_SENDING` after one |
| `later_waits`, `later_waits_epoll` | Merged: the same checks on each loop. It asks whether the long wait has begun rather than sleeping 100 ms, and ten wakes in a wait are enough: a busy machine failed both | A wait with no room for its timer; timeouts never called; a `wait_on` that starts the limit again |
| `h2_stream_idle`, `h2_continuation_cap`, `h2_negative_window`, and each one's `_epoll` | Merged, both loops at once: the same checks | A deadline moved at every turn, on each loop; 100 times the CONTINUATIONs, and a count that isn't reset; a negative length |
| `slow_readers`, `paused_readers` | Merged, `readers`, at once: both wait out the same `write_ms` | A part sent that isn't progress; a paused response's wait that restarts, on each loop |
| `tls_config`, `acme_close` | Merged, `tls_start` | Another error; the ACME connection going on |
| `listener_turns` | 8 clients rather than 40, every one's place checked, and a second server with the sides swapped, since the first alone could pass by luck | Always starting from the first listener |
| `h3_choose`, `h3_head_first`, `h3_source` | The client leaves, rather than the stop waiting `grace_ms` for it | Any ALPN taken; a head not handed over first; a wrong source address |
| `unread_rest` | Each nap meets a request, and too few requests is told apart from too much read | No `max_read` |
| `file_wait_lost` | Checks in the handler: `main` read its own copy of the global, so the check could not fail | A dropped body handed on |
| `test-http.sh slow`, `tls-slow` | No sleep after the last request; both stalled handshakes at once. The client that doesn't read had sent half requests, which the server refused, so on macOS it mostly passed without the timeout; it now sends whole ones, and counts the time from when bytes last moved | Progress that doesn't restart the clock; a handshake given 3 times as long; a server whose `write_ms` is 60 s |
| `contract` | A client that leaves mid-response waits for its status, which it failed without, under load. The client whose head trickles in sends its first byte as it connects: when opening the others took over a second, it was closed with no 408, as on GitHub's first run | A trickle that restarts the clock; no 408 |
| `h2_blocked_output` | Looks at what the worker holds over three of its turns, rather than half a second | No limit on a blocked connection's output, on each loop |
| `h2_unread_credit` | One wait for all clients' sockets to fill | Time behind blocked output counted, on both loops and on `serve_epoll` alone |
| `trusted_turns`, `trusted_places`, `trusted`, `closed_status`, `outbound_loop` | Each loop's clients at once, with a worker, ports and backend of their own | An answered guest not first, a slow reader not noted; a refused one kept; a mark that can't be taken off, no limit of marks, a marked one giving way; no status at `CLOSED`; input not held during a wait |
| `budget_both` | Two groups of steps at once. All five at once ran macOS out of socket buffers | HTTP/3 not making room |
| `test-http.sh max-conns` | The busy connections watched at once | Two TLS connections giving way for one client; a busy h2c one giving way |

Found on the way, for tasks of their own: once in the container, `write_progress`
failed in a case that task 095 doesn't have: on `serve`, at `-O2`, the client below the
floor was closed after 10.8 s, and the test allows 8. On macOS, `serve_epoll` uses a whole core while
clients wait at `max_conns`, since its workers share a listener that stays ready. And
`tls/key_updates` shows its fault only with `GOOSE_TLS_SERVER=openssl`, which nothing sets.

### The five limits

| Limit | Test | Fault put back |
|---|---|---|
| `budget_limit` | `scripts/test-budget-limit.sh`, in a cgroup with a limit | No limit read; a limit for a budget of -1; the whole limit shared out |
| `h2_pass` on `serve_epoll` | `h2_new_streams` | No hold on new streams |
| `TIMERS_A_PASS` | `due_at_once` | 65 a pass; 64 on `serve_epoll`, which ends all |
| `h3_ready`, `h3_flush` | `h3_turn`, in simulated time | 100 batches; 100,000 datagrams |

## Acceptance criteria

- [x] The time of each step is recorded, with the machine and how it was measured.
- [x] The local suite, and GitHub's run from start to end, take at most half as long.
      The local suite does (42%), and GitHub's runs took 9 to 22 minutes from
      58, as long as macOS machines were free.
- [x] Every test was looked at, also for whether each loop and system needs it, and the list
      of those dropped, merged, and rewritten has a reason for each. What the suite caught
      before, it still catches: a fault put back for each of them fails the run, and the
      output names it.
- [x] Each of the five limits above has a test that fails without it, or a reason it has none.
- [ ] Ten runs in a row pass on each system. `write_progress`, which fails now and then on
      Linux, is counted apart. The Mac has passed ten. In the container 11 of 13 passed, and
      `write_progress` failed the other two. On GitHub the last six
      passed, four of them of `7a5a074d`, once two jobs that got no macOS machine ran again;
      ten of one commit are still to run.
