# 077: Replay an h2 response's trailers block

Status: done (2026-12-12)

A gRPC response ends with the same trailers each time, `grpc-status: 0`, and
`h2_write_trailers` parsed and HPACK-encoded them for every response: 5.8% of the
server's cycles on HttpArena's unary-grpc after the v0.6.3 router change. Heads already
skip that through `h2_head`'s kept blocks. Now trailers go through `h2_head` too and
share its kept blocks: trailers of the same bytes as ones kept take the kept block
while the HPACK table is as the blocks left it. No head starts as trailers do, unless
trailers start with `HTTP/`, which are encoded without the kept blocks. No new field,
no setting. `test/h2/driver.goose` checks that the same trailers are kept beside the
head and decode the same, and that trailers starting with `HTTP/` aren't kept.

## How it was measured

Tiamat (Ryzen 7 5800X3D, 16 logical CPUs), WSL2 kernel 6.18.58.1, Ubuntu 26.04, Docker
Desktop, 2026-12-12. HttpArena's fork commit `98399a03` through Plod's
`bench/httparena.sh` at Plod `ccbf4b5d`, with Plod's entry (Plod `v0.5.18`) importing
goose-http `v0.6.3` (before) or `4a0a3f0f`, `v0.6.3` with this change (after). The
server on CPUs 0-3, one worker per CPU on io_uring, the load on CPUs 4-15 with the
harness's 4 h2load threads, 5 s runs, the VM's port range `1024 65535`. One run a
session (RUNS=1, cooldowns 3 s), the variants alternated, 5 rounds on the gRPC
profiles and 3 on the control. Rates are each run's 2xx over h2load's elapsed time.
`perf stat -a -C 0-3` counted 2 s of the 256-connection run, 2 s after the load began;
windows that missed the load are left out (before: 4 of 5, after: 3 and 2 of 5).

| Profile | Connections | Before | After | Change |
|---|---:|---|---|---:|
| unary-grpc | 256 | 2.372-2.414 M | 2.494-2.530 M | +5.0% |
| unary-grpc | 1,024 | 2.325-2.348 M | 2.411-2.449 M | +3.8% |
| unary-grpc-tls | 256 | 2.254-2.312 M | 2.403-2.408 M | +5.1% |
| unary-grpc-tls | 1,024 | 2.120-2.140 M | 2.202-2.240 M | +4.4% |
| baseline-h2c (control) | 256 | 5.226-5.253 M | 5.223-5.278 M | +0.1% |
| baseline-h2c (control) | 1,024 | 5.145-5.196 M | 5.127-5.188 M | -0.2% |
| baseline-h2c (control) | 4,096 | 4.929-5.018 M | 4.939-5.013 M | +0.3% |

Per request at 256 connections, user and kernel together:

| Profile | Cycles before | Cycles after | Instructions before | Instructions after |
|---|---:|---:|---:|---:|
| unary-grpc | 6,971 | 6,628 (-4.9%) | 12,150 | 11,514 (-5.2%) |
| unary-grpc-tls | 7,294 | 6,927 (-5.0%) | 12,458 | 11,914 (-4.4%) |
| baseline-h2c (control) | 3,143 | 3,134 | 4,688 | 4,678 |

The gRPC ranges don't overlap and the control didn't move, so the change is kept.

## Acceptance criteria

- [x] Trailers of the same bytes replay their kept block while the table holds
- [x] A test checks the replayed trailers decode the same
- [x] Measured on unary-grpc and unary-grpc-tls, with baseline-h2c as a control
