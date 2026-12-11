# 076: io_uring ring setup flags

Status: cancelled (2026-12-11): one item is already done by liburing, one has nothing
left to save, and the third can't save more than about 0.01% of a request.

The io_uring loop's ring, set up in `ur_ring_init` in `shim/uring.c`, uses
`SINGLE_ISSUER`, `DEFER_TASKRUN`, `SUBMIT_ALL`, and `CQSIZE`, with a provided-buffer
ring of 64 buffers of 4 KB. Three more setup items were weighed, each to be kept only
on a win beyond the spread:

1. Registering the ring's fd (`io_uring_register_ring_fd`), so that `io_uring_enter`
   finds the ring without the fd table.
2. `IORING_SETUP_NO_SQARRAY` (Linux 6.6), which drops the submission queue's index
   array.
3. `MAP_POPULATE`, or other prefaulting, on the ring's and the buffers' mappings.

## What was found

**2 is already done.** liburing 2.14, the version in Ubuntu 26.04 and in Plod's
HttpArena image, adds `IORING_SETUP_NO_SQARRAY` itself and sets up the ring again
without it where the kernel returns `EINVAL`. A small program that sets up a ring as
`ur_ring_init` does, under `strace`, showed it on WSL2 kernel 6.18.58.1:

```
io_uring_setup(256, {flags=IORING_SETUP_CQSIZE|IORING_SETUP_SUBMIT_ALL|IORING_SETUP_SINGLE_ISSUER|IORING_SETUP_DEFER_TASKRUN|IORING_SETUP_NO_SQARRAY, ..., sq_off={..., array=0, ...}, ...}) = 3
```

**3 has nothing left to save.** The same trace shows liburing maps the rings and the
SQEs with `MAP_POPULATE`:

```
mmap(NULL, 16448, PROT_READ|PROT_WRITE, MAP_SHARED|MAP_POPULATE, 3, 0)
mmap(NULL, 16384, PROT_READ|PROT_WRITE, MAP_SHARED|MAP_POPULATE, 3, 0x10000000)
```

The buffer ring is one page, which registering it pins. Only the provided buffers
fault, 256 KB per ring, each page once, at its first receive. Under load the server's
CPUs took almost no page faults: `perf stat -a -C 0-3` over 3 s counted 1 and 18 on
baseline (about 1.5 M requests each), and 267 and 1,665 on async (about 0.8 M). So
prefaulting would move a few dozen faults per worker to startup, and would cost
resident memory in every idle worker.

**1 is bounded by the enters it saves.** Sends and receives batch into one
`io_uring_enter` per pass, so under closed-loop load the server made about 0.03
syscalls a request on baseline and about 0.05 on async (task 075). The fd lookup
costs a few dozen cycles an enter, so skipping it saves about a cycle per request, of
about 31,000: about 0.01%, far below any run's spread. The change was one call after
`io_uring_queue_init_params` (`ab4b9024`, not on `main`).

One run each, before (`297dbf56`) and after (`ab4b9024`), with `perf stat -a -C 0-3`
for 3 s during the load. These are single runs (RUNS=1), not the best of three:

| | baseline before | baseline after | async before | async after |
|---|---|---|---|---|
| req/s | 516,536 | 524,686 | 246,124 | 273,619 |
| cycles per request | 31.9 K | 30.9 K | 56.5 K | 47.9 K |
| instructions per request | 25.3 K | 24.6 K | 26.5 K | 25.4 K |
| syscalls per second | 13.0 K | 14.3 K | 11.1 K | 13.2 K |

Async's counts are per SQE submitted, about one a request, as its rate varies within
the window. Its rate alone varies by 10% between runs of one build: task 075 measured
the same base at 261,203. The differences above are within that spread, and the bound
says they can't come from the change, so no RUNS=3 comparison was run.

## How it was measured

Tiamat (Ryzen 7 5800X3D, 16 logical CPUs), WSL2 kernel 6.18.58.1, Ubuntu 26.04,
liburing 2.14, 2026-12-11. HttpArena at `58f61745` through Plod's
`bench/httparena.sh`, with Plod's entry (Plod `ec905017`) importing goose-http at
the commit measured: the server on CPUs 0-3 with one worker per CPU on io_uring, the
load on CPUs 4-15 with 4 threads. `bench/gate.sh` wasn't run: it builds the epoll
loop, which doesn't use `shim/uring.c`.

## Acceptance criteria

- [x] The setup flags in use, and what liburing adds.
- [x] Each item kept only on a win beyond the spread: none kept, as above.
