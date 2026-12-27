# A cap on a chunk's size line, against v0.8.13 (2026-12-21)

What `MAX_CHUNK_LINE`
([decision](../../docs/decision-history.md#a-chunks-size-line-holds-at-most-128-bytes)) costs,
and what it changes under the chunked-body attacks: `v0.8.13` (`7fe2ae30`) against
`v0.8.13` with the change, built the same way.

## Setup

Tiamat: AMD Ryzen 7 5800X3D, WSL2 kernel 6.18.58.1-microsoft-standard-WSL2, Ubuntu
26.04, gcc 15.2.0, Goose `v2026.6`. Each server from `scripts/build.sh` (the io_uring
loop) and `bench/rest.sh build`, the two builds alternating in every step.

## Instructions a request

`perf stat -e instructions:u` on the server's process, one worker on CPU 0, while a
Python client on CPUs 4-7 sends 5,000 identical POSTs to `/upload` (300 for `split`)
on one keep-alive connection, one at a time, after 50 to warm up. `/upload` counts the
body's bytes and sums them. Three runs each; every count repeated to within 0.5
instructions a request but `split`'s, which depends on how reads fall.

| Body | v0.8.13 | With the cap | Change |
|---|---:|---:|---:|
| Content-Length, 4 KiB, whole | 30,770 | 30,770 | 0 |
| chunked, one 4 KiB chunk, whole | 32,263 | 32,241 | -0.1% |
| 512 chunks of 1 byte, whole | 159,127 | 160,658 | +1.0% |
| 64 chunks of 32 bytes, 128-byte lines, whole | 525,420 | 490,373 | -6.7% |
| Content-Length, 64 KiB, streamed | 420,748 | 420,850 | +0.02% |
| 16 chunks of 4 KiB, streamed | 440,087 | 440,118 | +0.01% |
| 128 chunks of 512 bytes, 128-byte lines, streamed | 1,091,599 | 1,075,596 | -1.5% |
| `split`: 64 128-byte lines, each in two reads | 7.06-7.10 M | 6.52-6.55 M | -7.9% |

1-byte chunks pay about 3 instructions a chunk. Long lines got cheaper with the line read
in a view of at most 130 bytes, passed as a slice of its own; the cause in the
generated code wasn't examined. A whole
body still arriving is measured again from its start at each read, as before, so
`split` gains on each read. A first version, which read the line
from the whole buffer through a helper gcc didn't inline, cost 1-byte chunks 39
instructions a chunk (+12.6%).

`bench/count.sh` on `/plaintext`, 3 runs, as a control: 879.4 user instructions a
request for both builds in every run; 1.85-1.88 M and 1.89-1.90 M req/s.

## REST tiers

`SERVERS="goose-uring-base goose-uring-m" STEPS="1 2" RUNS=3 bench/rest.sh run`: 4
workers on CPUs 0-3, wrk on CPUs 4-15 with 8 threads, 15 s after 5 s of warm-up, the
builds alternating each round. Medians and ranges of 3 runs, req/s:

| Tier | JSON | v0.8.13 | With the cap | Change |
|---|---|---:|---:|---:|
| A | serialize | 569.9K (569.2-571.3K) | 566.9K (564.7-568.1K) | -0.5% |
| A | template | 580.2K (575.6-581.8K) | 576.0K (575.8-577.2K) | -0.7% |
| B | serialize | 312.4K (311.8-313.5K) | 311.3K (311.1-312.9K) | -0.4% |
| B | template | 383.6K (382.9-387.4K) | 392.9K (392.8-393.0K) | +2.4% |
| C | serialize | 59.2K (58.9-59.8K) | 59.9K (59.5-60.4K) | +1.2% |
| C | template | 153.8K (152.2-153.9K) | 153.7K (153.4-153.9K) | -0.1% |

CPU a request and peak RSS were the same in every cell but B template's, 10.4 and 10.2
µs. Tiers A to C send no chunked body; their changes in both directions come from Goose's
inliner: with two fewer `ascii::hex_value` call sites, it inlines `hex_value` into
`json_valid_escapes` and `json_decode_string` and drops an inlined copy of the latter,
and the REST binary's text shrinks from 1,156,257 to 1,110,209 bytes. With line numbers
and temporary names normalized, the generated C of `http_parse` and `http_answer` is
unchanged, so the Content-Length path is too. Tier D, whose uploads are chunked: 1.1K uploads/s alone for
both, at a peak RSS of 36.0 MB for both; beside the forms role, 7.1-7.2K and 6.9-7.3K
forms req/s, and peak RSS medians of 81.2 and 80.9 MB (76.4-88.6 MB with the cap).

## Chunked-body attacks

HttpArena's Go attack client (`scripts/resilience/attacker`), with `resilience.sh`'s
default flags for each attack, at 16,384 connections for 20 s on CPUs 2-15, against
`build/bench`'s server with 2 workers on CPUs 0-1, on `/echo`; not in a container. Peak
RSS is the server's `VmHWM`; peak TCP memory the most `/proc/net/sockstat` showed,
sampled every 0.5 s; liveness a GET of `/baseline11` each second. Two rounds each:

| Attack | Peak RSS MiB, v0.8.13 | With the cap | Peak TCP MiB, v0.8.13 | With the cap | Liveness |
|---|---:|---:|---:|---:|---|
| chunk-extension-flood | 220.2, 219.9 | 10.0, 10.0 | 86.7, 70.9 | 81.8, 60.0 | all |
| tiny-chunk-flood | 1,258.0, 1,268.5 | 1,202.9, 1,253.5 | 2,671, 2,535 | 2,763, 2,557 | all |
| huge-chunk | 9.9, 9.9 | 9.8, 9.9 | 74.8, 71.8 | 61.8, 71.8 | all |
| slow-body | 10.0, 10.0 | 10.0, 10.0 | 123.8, 123.8 | 124.8, 124.8 | all |

chunk-extension-flood's 4,096-byte extensions are now refused at the first line: every
connection got 400 and closed within 5 s, where v0.8.13 held all 16,384 for the whole
attack. tiny-chunk-flood's TCP memory follows what the client managed to send, 7.9 to
11.2 GB a run, which varies more between runs than between builds.
