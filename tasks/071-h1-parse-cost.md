# 071: HTTP/1.1's cost per request

Status: in-progress (asked for 2026-12-10). The memo is on `main` (2026-12-11), with
HttpArena's before and after runs pending. Widened 2026-12-13 to the whole HTTP/1.1
request on io_uring, one worker; the desktop's one-core check then found no gap (see
"A core's rate, 2026-12-13").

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
- [x] One worker on one core of the desktop, F `/id`, 64 and 256 connections, four
  alternated rounds against the fastest other server of `docs/benchmarks.md`'s
  comparison: is a core's rate behind? No, within the runs' spread (2026-12-13)
- [x] If it is, a profile of one request on io_uring split into parse, the response
  writer, the ring's enters, and the kernel's send, and the largest share cut, or why
  it stays recorded here: not needed, since a core's rate isn't behind (2026-12-13)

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

On the desktop, 2026-12-13, the gap didn't hold. Tiamat (AMD Ryzen 7 5800X3D, WSL2
kernel 6.18.58.1, Ubuntu-26.04), Plod's `main` `4dc78e4a` with goose-http at its pin
`v0.6.5`, built by Plod's `bench/rest.sh build`:
one worker (`TIER=f JSON=serialize WORKERS=1 LOOP=uring`) under `taskset -c 2`, CPU 2's
SMT sibling idle, and `wrk -t4` on CPUs 4-11 with `wrk-monotonic.so`, `GET /id/7`, a
fresh server per run, 2 s of warm-up and then 6 s measured, four rounds alternating
Plod, the other server, and goose-http's bare server (`BARE=1`). Each server used the
whole core. CPU per request is the server's user and system time over the measured 6 s,
divided by its requests:

| Connections | Plod, K req/s | Plod, µs CPU/request | Bare, K req/s | Bare, µs CPU/request |
|---:|---|---|---|---|
| 64 | 161.7, 162.3, 161.7, 155.1 | 6.23-6.51 | 164.4, 157.5, 162.6, 162.7 | 6.16-6.42 |
| 256 | 160.3, 161.4, 162.3, 159.6 | 6.15-6.24 | 160.3, 164.2, 161.2, 159.1 | 6.10-6.29 |

Mean latency was 389-408 µs at 64 connections and 1.55-1.61 ms at 256, with no socket
errors. Plod's router again costs nothing over the bare server. The other server was
within the runs' spread of Plod: behind at 64 connections, a little ahead at 256 in
three rounds, and far behind in the fourth, so it still swings between runs. A core's
rate on this path isn't behind, so the profile the criteria ask for has no gap to close.

## The field block memo (2026-12-10)

`parse` keeps the last field block of up to 256 bytes it accepted, per worker, with its
minor version and what it found ([decision](../docs/decision-history.md#a-worker-remembers-the-last-field-block-it-accepted)).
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
