#!/usr/bin/env python3
"""Runs the tests under test/<area>/, as Goose's own test/run_tests.py does.

Each test/<area>/<name>.goose is a program. The runner builds each with
`goose build` at -O0 and at -O2, which typechecks it and compiles the C the
package's sidecar (http.build), or a test's own, names for the platform, a
build per processor at once. Then it runs each as a process of its own, two
at once for each processor, as most of them wait on a clock or a
socket, and the longest first. A run passes when its stdout is
test/expected/<name>.out, every nonblank line of test/expected/<name>.stderr,
if there is one, occurs in its stderr, and it exits 0, or not 0 where
test/expected/<name>.aborts exists. Each test builds and runs in a directory
of its own, build/test/O<level>/<name>/, so files it writes meet no other's,
and each run gets a fresh TMPDIR of its own in the system's temporary
directory, for files such as Unix sockets that the checkout's filesystem may
not hold (WSL's /mnt/c).

A file with `// error: <message>` lines is a fixture that must not compile:
`goose --multi-test --check` must exit 1, with each message in its diagnostics.

Every failure is reported, with a count per area at the end. GOOSE or
GOOSE_COMMIT names the compiler (default: the pinned release,
scripts/goose.sh), and CC the C compiler, as for `goose build --cc`.

--part K/N runs the K-th of N parts of the tests, which CI gives a job each.
build/test/ran.txt names the tests of the last run, and --list prints those a
run would take, by which CI checks that its jobs' parts add up to every test.

    test/run_tests.py [-j N] [-O LEVEL] [--part K/N] [--list] [--bless] [-v] [AREA | NAME ...]
"""

import argparse
import concurrent.futures
import difflib
import os
import queue
import re
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
EXPECTED = HERE / "expected"
OUT = ROOT / "build" / "test"
WINDOWS = os.name == "nt"
EXE = ".exe" if WINDOWS else ""
LEVELS = (0, 2)
# The tests that run for more than about 5 s, the longest first. They start in
# this order, before the others: one started last would run on alone. A test
# missing here costs only time.
LONGEST = ("h2_unread_credit", "h3_simulated", "h2_blocked_output", "h3_drop", "budget_both",
           "readers", "listener_turns", "unread_rest", "contract", "trusted_turns",
           "closed_status", "trusted", "h3_stream_stall", "trusted_budget",
           "h2_stream_stall", "outbound_loop", "h2_stream_idle", "trusted_places",
           "h3_choose", "h3_source", "h2_paused_output", "h2_read_turn", "ring_arms")
# The tests that fill 20 to 140 MiB of socket buffers, by clients that don't read.
# One of their runs for three processors goes at once, as fills: with more, macOS runs out of buffers, and
# another test's connect or datagram can be lost (netstat -m, memory denied).
FILLERS = ("h2_unread_credit", "budget_both", "readers", "unread_rest", "contract")
# Long enough for the mail tests' threads on a loaded machine; a test that
# hangs fails rather than stopping the run.
TIMEOUT = 300

# What `goose --multi-test` ends each file's part of stdout and of stderr with,
# on a line of its own, followed by the file's exit code and name.
MULTIMARK = "==== goose --multi-test: exit"


def text(output):
    return (output or b"").decode("utf-8", errors="replace").replace("\r\n", "\n")


def run(argv, cwd=None, env=None):
    """(exit code, stdout, stderr) of argv, as text with LF line endings."""
    try:
        r = subprocess.run([str(a) for a in argv], cwd=cwd, env=env, capture_output=True,
                           timeout=TIMEOUT)
    except subprocess.TimeoutExpired as e:
        return None, text(e.stdout), text(e.stderr) + f"\ntimed out after {TIMEOUT} s"
    return r.returncode, text(r.stdout), text(r.stderr)


def denied():
    """How often macOS had no buffer for a socket since it started, or None."""
    if sys.platform != "darwin":
        return None
    found = re.search(r"(\d+) requests for memory denied", run(["netstat", "-m"])[1])
    return int(found[1]) if found else None


def joined(text):
    """Output as it is compared and blessed: no trailing blank lines."""
    return text.rstrip("\n")


def find_goose():
    goose = os.environ.get("GOOSE")
    if not goose:
        code, out, err = run(["sh", ROOT / "scripts" / "goose.sh"])
        if code != 0:
            sys.exit(f"scripts/goose.sh failed:\n{err}")
        goose = out.strip()
    # Git Bash's shell gives its own form of a path, /c/..., which Windows
    # programs don't read.
    if WINDOWS and goose.startswith("/"):
        goose = run(["cygpath", "-w", goose])[1].strip()
    return goose


def split_multi(text, files):
    """{file: (exit code, what it printed)} for each of `files` that a
    `goose --multi-test` stream has the mark of."""
    parts, pos = {}, 0
    for f in files:
        m = re.compile(rf"\n{re.escape(MULTIMARK)} (-?\d+) {re.escape(str(f))}\n").search(text, pos)
        if not m:
            break
        parts[f] = (int(m[1]), text[pos:m.start()])
        pos = m.end()
    return parts


def multi_test(goose, args, files):
    """{file: (exit code, stdout, stderr)} for each of `files`, as a run of
    `goose *args file` of its own would give it, from one `goose --multi-test`
    run. A file that run didn't get through, because the compiler crashed on
    it or before it, runs alone."""
    code, out, err = run([goose, "--multi-test", *args, *files], cwd=ROOT)
    outs, errs = split_multi(out, files), split_multi(err, files)
    done = {}
    for f in files:
        if f in outs and f in errs:
            done[f] = (outs[f][0], outs[f][1], errs[f][1])
        else:
            done[f] = run([goose, *args, f], cwd=ROOT)
    return done


def batches(files, jobs):
    size = max(1, -(-len(files) // jobs))
    return [files[i:i + size] for i in range(0, len(files), size)]


def arg(test):
    """A test's path as the compiler is given it, and prints it back."""
    return test.relative_to(ROOT).as_posix()


def serve_alone(text):
    """A golden text without what Windows lacks: each line that names
    serve_epoll or the emulated ring, and the indented lines under it."""
    kept, skips = [], False
    for line in text.splitlines():
        if not line.startswith(" "):
            skips = line in ("serve_epoll", "serve, emulated")
        if not skips:
            kept.append(line)
    return "\n".join(kept)


class Tests:
    def __init__(self, goose, cc, jobs, runs, levels, bless, verbose):
        self.goose, self.cc, self.levels = goose, cc, levels
        self.bless, self.verbose = bless, verbose
        self.pool = concurrent.futures.ThreadPoolExecutor(jobs)
        self.jobs, self.runs = jobs, runs
        # The ports for the tests' servers, 20000 to 28999, in a part for each
        # test that runs at once (test/check.goose, ports).
        each = 9000 // runs
        self.ports = queue.SimpleQueue()
        for i in range(runs):
            self.ports.put(f"{20000 + i * each} {each}")
        self.failed = set()

    def report(self, test, label, problem=None, detail=""):
        name = f"{test.parent.name}/{test.stem}"
        if problem is None:
            if self.verbose:
                print(f"ok   {name} {label}")
            return
        self.failed.add(test)
        print(f"FAIL {name} {label}: {problem}")
        if detail.strip():
            print("    " + joined(detail).replace("\n", "\n    "))

    def typecheck(self, tests):
        """{test: (exit code, stdout, stderr)} of `goose --check` on each."""
        futures = [self.pool.submit(multi_test, self.goose, ["--check"], [arg(t) for t in b])
                   for b in batches(tests, self.jobs)]
        results = {}
        for future in futures:
            results.update(future.result())
        return {t: results[arg(t)] for t in tests}

    def check_errors(self, fixtures, checked):
        """Each fixture must fail to compile with each of its `// error:`
        messages in a diagnostic, a line `file:line: error: message`, rather
        than in the source the compiler echoes."""
        for f in fixtures:
            code, out, err = checked[f]
            markers = re.findall(r"^// error: (.+)$", f.read_text(encoding="utf-8"), re.MULTILINE)
            diagnostics = "\n".join(re.findall(r"^\S.*:\d+(?::\d+)?: error: (.*)$",
                                               err, re.MULTILINE))
            missing = [m for m in markers if m not in diagnostics]
            if code != 1:
                self.report(f, "--check", f"compiler exit {code}, expected 1", out + err)
            elif missing:
                self.report(f, "--check", f"no diagnostic {missing}", err)
            else:
                self.report(f, "--check")

    def build(self, test):
        """{level: the build's failure, or None}. The levels build one after
        another: goose build writes a program's C to the same file under
        ~/.goose/build/prog/ at each."""
        failures = {}
        for level in self.levels:
            exe = self.exe(test, level)
            exe.parent.mkdir(parents=True, exist_ok=True)
            cc = ["--cc", self.cc] if self.cc else []
            code, out, err = run([self.goose, "build", f"-O{level}", *cc, "-o", exe,
                                  test.as_posix()], cwd=exe.parent)
            failures[level] = None if code == 0 else out + err
        return failures

    def exe(self, test, level):
        return OUT / f"O{level}" / test.stem / test.stem

    def run_test(self, test, level):
        """(exit code, stdout, stderr) of one built test."""
        exe = self.exe(test, level)
        ports = self.ports.get()
        tmp = tempfile.mkdtemp(prefix=f"goose-http-{test.stem}-")
        try:
            return run([exe.with_name(test.stem + EXE)], cwd=exe.parent,
                       env={**os.environ, "TMPDIR": tmp, "TEST_PORTS": ports})
        finally:
            self.ports.put(ports)
            shutil.rmtree(tmp, ignore_errors=True)

    def check_programs(self, programs):
        # The largest first, so none of them is left to build alone.
        began = time.monotonic()
        builds = {f: self.pool.submit(self.build, f)
                  for f in sorted(programs, key=lambda f: -size(f))}
        failures = {f: b.result() for f, b in builds.items()}
        print(f"== built in {time.monotonic() - began:.0f} s", flush=True)

        began, before = time.monotonic(), denied()
        fills = min(max(1, self.runs // 6), self.runs - 1)
        with (concurrent.futures.ThreadPoolExecutor(self.runs - fills) as pool,
              concurrent.futures.ThreadPoolExecutor(max(fills, 1)) as filling):
            runs = {(f, level): (filling if f.stem in FILLERS and fills else pool).submit(
                        self.run_test, f, level)
                    for f in sorted(programs, key=turn)
                    for level in self.levels if failures[f][level] is None}
        for f in programs:
            for level in self.levels:
                if failures[f][level] is not None:
                    self.report(f, f"-O{level}", "goose build failed", failures[f][level])
                else:
                    self.check_run(f, level, *runs[f, level].result())
        print(f"== ran in {time.monotonic() - began:.0f} s", flush=True)
        # A connect or a datagram may have been lost for it: see FILLERS.
        short = (denied() or 0) - (before or 0)
        if short > 0:
            print(f"== macOS had no buffer for a socket {short} times", flush=True)

    def check_run(self, test, level, code, out, err):
        """One run against what the test expects. A failure in a program of
        several parts names the part, which prints its name as it starts."""
        label = f"-O{level}"
        names = {f.stem for f in parts(test)}

        def within(lines):
            began = [l for l in lines if l in names]
            return f", in {began[-1]}" if began else ""
        expected = EXPECTED / f"{test.stem}.out"
        aborts = (EXPECTED / f"{test.stem}.aborts").exists()
        if aborts and code == 0:
            return self.report(test, label, "exit 0, expected an abort", out + err)
        if not aborts and code != 0:
            return self.report(test, label, f"exit {code}" + within(out.splitlines()), out + err)
        stderr_file = EXPECTED / f"{test.stem}.stderr"
        if stderr_file.exists():
            lines = [l.strip() for l in stderr_file.read_text(encoding="utf-8").splitlines()]
            missing = [l for l in lines if l and l not in err]
            if missing:
                return self.report(test, label, f"stderr lacks {missing}", err)
        if self.bless and level == self.levels[0]:
            if not expected.exists() or joined(expected.read_text(encoding="utf-8")) != joined(out):
                EXPECTED.mkdir(exist_ok=True)
                with open(expected, "w", encoding="utf-8", newline="\n") as f:
                    f.write(joined(out) + "\n")
                print(f"blessed {expected.relative_to(ROOT).as_posix()}")
        if not expected.exists():
            return self.report(test, label, f"no {expected.relative_to(ROOT).as_posix()}")
        want = joined(expected.read_text(encoding="utf-8").replace("\r\n", "\n"))
        if WINDOWS:
            want = serve_alone(want)
        got = joined(out)
        if got != want:
            a, b = want.splitlines(), got.splitlines()
            diff = difflib.unified_diff(a, b, "expected", "got", lineterm="")
            same = next((i for i, (x, y) in enumerate(zip(a, b)) if x != y), min(len(a), len(b)))
            return self.report(test, label, "stdout differs" + within(a[:same + 1]), "\n".join(diff))
        self.report(test, label)


def parts(test):
    """The files of the parts of a program that was several, test/<area>/parts/."""
    names = re.findall(r"^import parts\.(\w+);", test.read_text(encoding="utf-8"), re.MULTILINE)
    return [test.parent / "parts" / f"{n}.goose" for n in names]


def size(test):
    """What a test's build takes is about as its source is long."""
    return sum(f.stat().st_size for f in [test, *parts(test)])


def find_tests(names):
    """test/<area>/*.goose, or those of them whose area, name or part is in `names`."""
    tests = sorted(p for p in HERE.glob("*/*.goose") if p.parent != EXPECTED)
    # Windows lacks serve_epoll, and these listen on Unix sockets and serve on
    # it: outbound_loop, proxy_loop, client/client, client/ws_client, and tls/choose, whose TLS listener IOCP doesn't take
    # either. tls/tls_start's golden output is the other loops': IOCP has no TLS
    # and one listener.
    # h3/send_stall's net_udp_open fails on Windows. h2/prior_knowledge and
    # h2/h2_new_streams serve on serve_epoll, and http/budget_shed,
    # http/file_wait_lost, http/readers, h2/malformed_heads,
    # h2/h2_paused_output, h2/h2_stream_stall, h2/h2_held_budget, h2/h2_blocked_output,
    # h2/h2_unread_credit, h2/h2_upload_budget, h2/h2_read_turn, h2/h2_half_close,
    # server/slow_handler, server/stop_closes, http/unread_rest,
    # tls/notify_waiting, tls/key_updates, and
    # http/write_progress and http/closed_status on both loops; tls/cut_notify
    # serves TLS on both.
    # timers/never_early serves on both loops on Unix sockets, and
    # IOCP's clock, which advances every 15.6 ms, can end a wait early.
    # outbound/ring_arms and waits_closed arm sockets, which IOCP can't.
    # http/pipelined's runs are io_uring's, its emulation's, and direct
    # descriptors', and its golden output names them; tls/pipelined_notify
    # serves TLS on both loops. http/stop_first, server/open_listeners,
    # server/second_process, which forks, and h3/open_udp
    # run both loops too, and server/contract every loop and protocol.
    # The rest of h3/ from budget_both on opens UDP sockets, as send_stall.
    # server/listener_turns is about serve_epoll's listeners.
    if WINDOWS:
        skip = {"outbound_loop", "proxy_loop", "client",
                "ws_client", "choose", "tls_start", "send_stall",
                "prior_knowledge", "h2_new_streams", "never_early",
                "budget_shed", "file_wait_lost",
                "readers", "malformed_heads",
                "h2_paused_output", "h2_stream_stall", "h2_held_budget",
                "h2_blocked_output", "h2_unread_credit",
                "h2_upload_budget", "h2_read_turn", "h2_half_close", "slow_handler", "stop_closes",
                "unread_rest",
                "notify_waiting", "key_updates", "ring_arms", "waits_closed",
                "write_progress", "closed_status", "cut_notify", "pipelined", "pipelined_notify",
                "contract", "stop_first", "open_listeners", "second_process", "open_udp",
                "budget_both", "h3_budget", "h3_choose", "h3_drop", "h3_simulated", "h3_admission",
                "h3_peer", "h3_pieces", "h3_source",
                "h3_stream_stall", "h3_wait", "serve_again",
                "h3_head_first", "h3_turn", "listener_turns"}
        tests = [t for t in tests if t.stem not in skip]
    # Only Linux samples a socket's unacknowledged bytes (net_unacked), which
    # write_progress tests, and has the listener's options unsent_mark tests.
    if not sys.platform.startswith("linux"):
        tests = [t for t in tests if t.stem not in {"write_progress", "unsent_mark"}]
    stems = {}
    for t in tests:
        if t.stem in stems:
            sys.exit(f"two tests named {t.stem}: {stems[t.stem]} and {t}; "
                     "test/expected/ needs each name once")
        stems[t.stem] = t
    if names:
        wanted = [Path(n).stem for n in names]
        tests = [t for t in tests if t.stem in wanted or t.parent.name in wanted
                 or any(f.stem in wanted for f in parts(t))]
        if not tests:
            sys.exit(f"no test or area named {', '.join(names)}")
    return tests


def turn(test):
    """What a test sorts by to run: those of LONGEST in its order, then the others."""
    return LONGEST.index(test.stem) if test.stem in LONGEST else len(LONGEST)


def part_of(tests, part):
    """The tests of part "K/N". Each takes every N-th of them, in the order they
    run, the larger builds first, so each has its share of both."""
    m = re.fullmatch(r"(\d+)/(\d+)", part)
    if not m or not 1 <= int(m[1]) <= int(m[2]):
        sys.exit(f"--part takes K/N, such as 1/3, not {part}")
    order = sorted(tests, key=lambda t: (turn(t), -size(t), t.stem))
    return sorted(order[int(m[1]) - 1::int(m[2])])


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("names", nargs="*", metavar="AREA | NAME",
                    help="run only these areas (http) or tests (parse)")
    ap.add_argument("-j", "--jobs", type=int,
                    help="how many things to do at once (default: a build per processor, "
                         "and twice as many tests)")
    ap.add_argument("-O", dest="level", type=int, choices=LEVELS,
                    help="build at this level only (default: -O0 and -O2)")
    ap.add_argument("--part", metavar="K/N", help="run only this part of them, such as 1/3")
    ap.add_argument("--list", action="store_true", help="print the tests, and run none")
    ap.add_argument("--bless", action="store_true",
                    help="write each run's stdout to its test/expected/<name>.out")
    ap.add_argument("-v", "--verbose", action="store_true", help="print the passes too")
    args = ap.parse_args()

    tests = find_tests(args.names)
    if args.part:
        tests = part_of(tests, args.part)
    names = "".join(f"{t.parent.name}/{t.stem}\n" for t in tests)
    if args.list:
        print(names, end="")
        return
    errors = [t for t in tests if re.search(r"^// error: ", t.read_text(encoding="utf-8"),
                                            re.MULTILINE)]
    programs = [t for t in tests if t not in errors]
    goose = find_goose()
    levels = (args.level,) if args.level is not None else LEVELS
    cpus = min(32, os.cpu_count() or 1)
    suite = Tests(goose, os.environ.get("CC"), args.jobs or cpus, args.jobs or 2 * cpus,
                  levels, args.bless, args.verbose)
    if errors:
        suite.check_errors(errors, suite.typecheck(errors))
    if programs:
        suite.check_programs(programs)
    suite.pool.shutdown()
    OUT.mkdir(parents=True, exist_ok=True)
    with open(OUT / "ran.txt", "w", encoding="utf-8", newline="\n") as f:
        f.write(names)

    for area in sorted({t.parent.name for t in tests}):
        n = sum(1 for t in tests if t.parent.name == area)
        bad = sum(1 for t in suite.failed if t.parent.name == area)
        print(f"== {area}: {n - bad} passed" + (f", {bad} failed" if bad else ""))
    print(f"== {len(tests)} tests at " + ", ".join(f"-O{l}" for l in levels) + ": "
          + (f"{len(suite.failed)} failed" if suite.failed else "all passed"))
    sys.exit(1 if suite.failed else 0)


if __name__ == "__main__":
    main()
