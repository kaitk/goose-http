# 086: An upgrade answered after a wait

Status: done (asked for 2026-12-19, Waddle's change B; done 2026-12-20).

A proxy answers a client's upgrade only once its upstream has answered 101, so it waits
at `REQUEST`, with `wait_socket` or `later`, and calls `http::upgrade` at the `WAKE`.
The 101 went out, but the client's bytes after it never came: `answer` in `http.goose`
switched the exchange's body reader to `Raw` only right after the `REQUEST` call, so an
upgrade in a later call left it at `None`, and the loop called `MORE` instead of reading.
Waddle reproduced it on macOS with `serve_epoll`; no proxied WebSocket worked.

## The change

After the call that a `WAKE` or `TIMEOUT` makes, and before `settle`, an exchange whose
stream is now raw and whose request's body has ended reads `Raw`. Only that path, which
only an exchange that waited takes, runs the check. An upgrade before the request's body
has ended doesn't switch, so the body keeps its framing and `Config.max_body`; Waddle
upgrades only requests without a body. An upgrade at `BODY` or `END` still doesn't
switch, and one at `MORE` would follow a response already begun: neither is needed, and
each would put a check on a path that requests without a wait take.

## Acceptance criteria

- [x] A unit test: an exchange that waits with `ping` held behind its request, then
      upgrades at `WAKE`, gets `ping` and then `pong` as `BODY`
      (`test/http/wait.goose`)
- [x] A tunnel through each loop: `/upgrade` in `test/outbound/outbound_loop.goose`
      sends its request with a payload behind it, upgrades at the backend's answer, and
      passes bytes both ways, on `serve_epoll`, `serve`'s own ring, and its emulation.
      Without the change it fails.
- [x] `test/run_tests.py` passes on macOS and in an arm64 Linux container (2026-12-19)
- [x] Instructions per request unchanged on epoll (`bench/gate.sh`, arm64 Linux in
      Docker) and on x86-64 Linux. On 2026-12-19 the gate couldn't count on an M1 Pro:
      under callgrind, v0.8.9's server, unchanged, failed to reserve its data stack at
      startup (`docs/known-issues.md`), and the pinned Goose has no option to reserve
      less. B's check runs only on the path of a wait's `WAKE` or `TIMEOUT`.
      `http::answer`, counted in-process instead (task 090's table): GET 1,391 to
      1,388, a wait's `WAKE` 1,738 to 1,740, 2026-12-20. On x86-64 (Ryzen 7 5800X3D,
      WSL2, kernel 6.18.58.1) the gate's server didn't start under valgrind either, at
      v0.8.9 or `6b97902b`, with `--tool=none` too; `bench/instructions.sh` under perf
      counted epoll at 1,778 and 1,775 instructions a request, 822 and 821 in user
      code, 2026-12-20 (task 089's table).
