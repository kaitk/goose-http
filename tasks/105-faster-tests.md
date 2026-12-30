# 105: A test suite that takes much less time

Status: todo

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

Have a second reviewer, Codex for one, read the plan before it is built.

## Acceptance criteria

- [ ] The time of each step is recorded, with the machine and how it was measured.
- [ ] The local suite, and GitHub's run from start to end, take at most half as long.
- [ ] Every test that ran before runs, on every loop and system it ran on. A fault put into
      one test of each step still fails the run, and the output names it.
- [ ] Ten runs in a row pass on each system. `write_progress`, which fails now and then on
      Linux, is counted apart.
