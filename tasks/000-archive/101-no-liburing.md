# 101: io_uring without liburing

Status: done (2026-12-26), released in `v0.8.31`

Every Linux program linked liburing, also one that serves only with epoll. `shim/uring.c`
now makes the system calls itself, so Linux programs build without `liburing-dev` and run
without `liburing.so.2`
([decision](../../docs/decision-history.md#the-shim-calls-io_uring-itself-without-liburing)).

## Acceptance criteria

- [x] `http.build` names no library on Linux, and no use of liburing is left but what V's
      vanilla needs in `bench/`, and `bench/gate.sh`'s image, for a BASE up to v0.8.30
- [x] `scripts/test.sh`'s stages pass, with `LOOP=uring`, `uring-epoll`, and
      `uring-direct`
- [x] An example builds and serves in a clean `ubuntu:24.04` container with no liburing
      package
- [x] `scripts/test-aarch64.sh` passes, on the emulated ring only
- [x] No new error from ASan, UBSan, or Valgrind, and rings created and destroyed leak no
      descriptor and no mapping
- [x] Setup without `IORING_SETUP_NO_SQARRAY`, by refusing the flag in a test
- [x] Each shared load and store checked against the kernel's contract, below
- [x] No regression in instructions, system calls, or throughput on x86-64, below
- [x] The real ring on real arm64 cores: the io_uring tests and a load run
      ([below](#on-real-arm64))

## Memory ordering

Checked on 2026-12-26 against the comment at the top of the kernel's
`io_uring/io_uring.c` (v6.1 and v6.18), and liburing 2.14's
`src/include/liburing/barrier.h`, `queue.c`, and `liburing.h`. Our rings have no
submission thread, so the kernel reads the submission queue only inside the owning
thread's own `io_uring_enter`. Completions, flags, and provided buffers it handles on
other CPUs too.

| Shared word | Where | Ours | Why |
|---|---|---|---|
| Submission tail, store | `io_uring_flush` | release | The entries' stores come before it; pairs with the kernel's acquire load of the tail. liburing stores it plainly without a submission thread, since the enter orders it; release is what the contract asks for. |
| Submission tail, load | none | | Only we write it, and `sq_tail` keeps our copy. |
| Submission head, load before an entry is written | `io_uring_get_sqe` | acquire | Pairs with the kernel's release store, so an entry is reused only once the kernel has read it. liburing loads it plainly without a submission thread. |
| Submission head, load to count | `io_uring_flush` | relaxed | Only a count for the enter that follows; no entry is written on the strength of it. As liburing. |
| Submission flags, load | `io_uring_sq_flags` | relaxed | `TASKRUN` and `CQ_OVERFLOW` only decide whether to enter, and no other data is read on the strength of them. One seen late is seen at the next wait, which enters with `GETEVENTS` unless completions are ready. The full barrier the contract asks for is for `NEED_WAKEUP`, with a submission thread. As liburing. |
| Submission index array, store | setup | plain | Written once, before the first tail store. |
| Completion tail, load | `io_uring_cq_ready` | acquire | Pairs with the kernel's write barrier before its tail store, so the entries, and the received bytes they name, are read after it. |
| Completion head, load | `io_uring_cq_ready`, `io_uring_cq_advance`, `ur_reap` | plain | Only we write it, on this thread. |
| Completion head, store | `io_uring_cq_advance` | release | The entries' loads come before it, so the kernel can't overwrite one still being read; pairs with the kernel's control dependency on the head. |
| Buffer ring's tail, load | `io_uring_buf_ring_add`, `io_uring_buf_ring_advance` | plain | Only we write it, on this thread. |
| Buffer ring's tail, store | `io_uring_buf_ring_advance` | release | The entries' stores, and `ur_take`'s loads of a buffer given back, come before it; pairs with the kernel's acquire load of the tail (`io_uring/kbuf.c`). |

`aarch64-linux-gnu-gcc` 15.2 at `-O2` compiles each acquire to `ldar` and each release to
`stlr` or `stlrh`, and `arm-linux-gnueabihf-gcc` to `dmb ish` beside the access. This is a
review and a look at the instructions, not a run.

## What was tested

Tiamat (Ryzen 7 5800X3D, 16 logical CPUs), WSL2 kernel 6.18.58.1, Ubuntu 26.04, gcc
15.2.0, Goose `v2026.6`, 2026-12-26. The baseline is `8da93b11` with liburing 2.14.

- **The suite**, as `scripts/test.sh`'s stages in five lanes at once, each in a network
  namespace of its own: every stage passes, before and after. An earlier run of the
  baseline's `test/run_tests.py`, beside other load, failed `http/write_progress`'s
  `serve_epoll` half, which is timed and doesn't use this code.
- **`scripts/fixtures/uring_sys.c`**, new, in `scripts/test-drain.sh`: setup with
  `NO_SQARRAY` refused, 200 sends through a queue of 8, submits cut to 3 entries,
  timeouts, a setup that fails at each mapping and registration, and 300 rings created
  and destroyed. With gcc and clang, and under ASan and UBSan with both.
- **Sanitizers and Valgrind** (in `ubuntu:26.04`, the ring allowed): UBSan reports
  `memcpy` and `memmove` with a null pointer and no length in `ur_wait`, code this didn't
  change. Valgrind reports a received byte as uninitialised, as it doesn't see the kernel
  fill provided buffers, and does so with liburing too.
- **`ubuntu:24.04`**, with only gcc, `libc6-dev`, curl, and git: `examples/routes` and the
  server build and serve, `ldd` shows no liburing, and the ring falls back to the
  emulation, since Docker's seccomp blocks io_uring.
- **`ubuntu:22.04`**, gcc 11.4: neither the baseline, with the distribution's liburing
  2.1, nor the branch builds as is. With two headers from the distribution's 6.8 kernel
  package ([how](../../docs/development.md#linux)) the branch builds, and the server answers
  on the ring, on its emulation, and with epoll. Containers run the host's kernel, so
  22.04's own 5.15 wasn't tried.
- **Kernel headers**: 6.1's, 6.6's, and 6.8's compile, 5.19's and 6.0's don't.
- **`scripts/test-aarch64.sh`**, which failed on `examples/h3` for want of CMake before
  this change too, now leaves it out, as it does `examples/tls`.

## Numbers

Baseline and branch took turns, and turns to go first, with no other benchmark or fuzzer
running. The server's `/plaintext` on `LOOP=uring`, h2load on CPUs 4 to 15.

Per request, one worker on CPU 0, `perf stat`, 3 runs each, whose user counts agree
within 0.1:

| Connections × pipelined | User instructions, before | After | Kernel instructions, before | After | `io_uring_enter`, both |
|---|---|---|---|---|---|
| 256 × 16 | 777.7 | 776.1 | 990 | 990 | 0.0016 |
| 256 × 1 | 1,792.4 | 1,767.5 | 14,764 | 14,765 | 0.0251 |
| 1 × 1 | 3,071.1 | 2,832.1 | 23,893 | 23,985 | 2.000 |

Requests per second, 4 workers on CPUs 0 to 3, 512 connections, 5 seconds after a
second's warm-up, median of 6 runs with the lowest and highest:

| Pipelined | Before | After |
|---|---|---|
| 1 | 360,600 (354,200 to 373,400) | 375,600 (358,300 to 417,200) |
| 16 | 5,703,000 (5,667,000 to 6,188,000) | 5,682,000 (5,647,000 to 6,123,000) |

The ranges overlap, so throughput shows no difference either way. No request failed.

`strace -c`, `io_uring_enter` calls in one run each: 324 before and 323 after for 200,000
requests at 256 × 16, and 2,512 and 2,511 for 100,000 at 256 × 1. Setup makes 2
`io_uring_setup` and 4 `io_uring_register` calls in both.

A first set was thrown away: another benchmark's server had taken part of its connections
on the same port.

## Not tested

- Linux 6.1 to 6.5, whose kernels refuse `NO_SQARRAY`: the refusal was forced on 6.18.
- `IORING_FEAT_SINGLE_MMAP` missing, which no kernel the ring runs on lacks.
- 32-bit ARM, beyond compiling `shim/uring.c` without a warning.

## On real arm64

Run on 2026-12-26 on an Apple M1 Pro, in Docker Desktop's arm64 VM (Linux
7.0.14-linuxkit, 10 CPUs, 8 GB), in `ubuntu:26.04` with seccomp unconfined, so on the
real ring, with Goose `v2026.6` built from source.

- **The branch as measured above**, `d207bdb6`: `scripts/test-drain.sh` passes, and 10 of
  10 more times; `scripts/test-http.sh` passes with `LOOP=uring` and `uring-direct`; and
  h2load ran 60 s at 256 connections, 4 workers: 44,540,081 requests with one in flight
  and 318,299,104 with 16 pipelined, every one 2xx, with none failed, errored, or timed
  out.
- **Rebased onto v0.8.30**, `793aae66`, whose fix changes `shim/uring.c` too: the same
  drain, HTTP, and 60 s load runs pass, and so does `scripts/test.sh`, with no liburing
  package installed. CI's `scripts/test.sh` passes on x86-64 Linux, macOS, and Windows.
- **Throughput**, v0.8.30, `d207bdb6`, and `793aae66` in turns, 6 s each: 713,000 to
  744,000 requests per second with one in flight and 5,287,000 to 5,346,000 with 16, with
  no difference between them. The load client shared the CPUs, so these compare only with
  each other.

Clean runs make an ordering bug unlikely on this core; they don't prove there is none.
