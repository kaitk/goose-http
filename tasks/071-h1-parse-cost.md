# 071: HTTP/1.1's cost per request

Status: in-progress (asked for 2026-12-10). The memo is on `main` (2026-12-11), with
HttpArena's before and after runs pending. Widened 2026-12-13 to the whole HTTP/1.1
request on io_uring, one worker: the next session's main effort (see "A core's rate,
2026-12-13").

Pending: HttpArena's baseline, pipelined, limited-conn, and json-tls profiles, before
and after the memo, on the desktop in a later run. A cost there reverts the memo on
`main` with an inverse commit.

Task 009 (archived) put 43% of `parse`'s cycles on wrk's request in `find_any`, which
costs more per call than the short names and values it scans. Cut what a request costs
in `parse`, in the order asked: reuse a repeated field block, then word-at-a-time
parsing where a miss still matters, then the response's status line joined with
`Server` and `Date`.

## Acceptance criteria

- [x] A repeated field block reuses its parse, with tests and the fuzz target
- [x] Word-at-a-time parsing tried, or why not recorded
- [ ] The joined status line tried, or why not recorded
- [ ] HttpArena's baseline, pipelined, limited-conn, and json-tls before and after
- [ ] One worker on one core of the desktop, F `/id`, 64 and 256 connections, four
  alternated rounds against the fastest other server of `docs/benchmarks.md`'s
  comparison: is a core's rate behind?
- [ ] If it is, a profile of one request on io_uring split into parse, the response
  writer, the ring's enters, and the kernel's send, and the largest share cut, or why
  it stays recorded here

## A core's rate, 2026-12-13

On Enkidu (Ryzen 7 PRO 6850U, WSL2 kernel 6.18.58.1), one worker on CPU 2 and wrk with
4 threads on CPUs 4-11, 2026-12-12: goose-http's bare REST server (`goose-uring-bare`,
no router) served F `/id` at 71.0-71.5 K requests a second, 13.7-13.9 µs mean latency,
and Plod on it the same, so Plod's router costs nothing there. Another server served
noticeably more per core in its best runs but swung widely between runs of one binary,
so the laptop can't say whether the gap is real. In October on the desktop with four
workers, the two were within about 10% (`docs/benchmarks.md`, "Against other
frameworks").

Ruled out on the laptop: extra CPU or threads (both servers ran wholly on CPU 2), ring
setup (both use `SINGLE_ISSUER` and `DEFER_TASKRUN`), and the ring's provided buffers
(1,024 instead of 64 served the same at 64 and 256 connections).

The desktop check above decides it. If the gap holds, it lies in goose-http's HTTP/1.1
path on io_uring, not in Plod; task 062's extra instructions on io_uring fold into the
same profile.

## The field block memo (2026-12-10)

`parse` keeps the last field block of up to 256 bytes it accepted, per worker, with its
minor version and what it found ([decision](../docs/decisions.md#a-worker-remembers-the-last-field-block-it-accepted)).
A block of the same bytes takes those results, re-checked against the caller's body and
field limits, with no field parsed. `test/http/parse.goose` (`test_memo`) checks a
repeat that hits, a block that misses by a byte, by its version, or by a field more,
blocks refused after an accepted one, the limits, and pipelined repeats in one read.
`fuzz_request` forgets the memo before each input, so an input repeats on its own, and
parses each accepted head twice, the second time from the memo, asserting the same
request. It ran 16.1 M inputs in 10 minutes from `fuzz/seeds/request` on Tiamat (below),
with clang's libFuzzer, and found nothing.

`bench/gate.sh f0de85d4 c8a5a777`, where `c8a5a777` is the memo's commit before its
rebase onto `348bea73` as `bbf70f2b`, with the same change: Tiamat, an AMD Ryzen 7 5800X3D, WSL2 kernel
6.18.58.1, Ubuntu-26.04, Docker 29.8.2, the gate's `ubuntu:26.04` container. User
instructions per request under callgrind, the median of 3 runs of 1,000 requests after
200, one worker, on epoll, the server and h2load sharing CPU 0:

| Scenario | Before | After | Change |
|---|---:|---:|---:|
| pipelined | 1,599.5 | 848.3 | -46.96% |
| keepalive | 2,756.8 | 1,984.5 | -28.01% |
| json | 2,641.9 | 2,104.7 | -20.33% |
| gzip | 267,884.4 | 267,152.4 | -0.27% |
| h2c | 4,116.1 | 4,116.9 | +0.02% |

json's requests carry no `Accept`, so their block is shorter and saves less. A
browser's block with cookies is longer than 256 bytes and isn't kept
(`bench/parse/chrome.goose`).

## Word-at-a-time parsing: not tried (2026-12-10)

Asked for only where the gate, after the memo, still shows parse time on a miss. Every
gate scenario sends one block per connection, so after the first request each one
hits, and the field loop, `eq_fold`, and the scans of names and values run on no
counted request. The request line still runs on every request; its version check
already compares words, through the runtime's `gs_memeq`.

## The joined status line: waits for a decision (2026-12-10)

`start` would append one copy of `HTTP/1.1 200 OK`, `Server`, and `Date`, rendered by
the loop when `Date` changes, where it appends the status line and then
`Reply.common`. But a handler may replace `out.common` (`test/http/reply.goose`), and
`status_fields` gets only the slice: telling the loop's fields from a handler's needs
a flag in `Reply`, which every response would carry, or a comparison of the bytes,
which costs what the append saves. Goose has no identity comparison for slices.
