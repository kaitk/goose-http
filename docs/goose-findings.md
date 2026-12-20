# Goose findings

Gaps, bugs, and surprises in the pinned Goose compiler and stdlib, found while building
this port. Each entry has a minimal program that shows it, the Goose commit it was found
on, the workaround used here, and whether it has been reported upstream.

An entry stays only while its fix would help this package significantly: make a target
run, stop a silent wrong result, save memory or speed a benchmark shows, or let real
code or tests go. A gap that's cheap to work around here, where the fix would be real
work in Goose, is worked around and not recorded (2026-10-14).

The entries come in two parts: [bugs](#bugs), where Goose does something wrong or other
than its spec says, then [feature requests](#feature-requests), for what it lacks. Each
part runs from the least work a fix is expected to take to the most, so the cheap fixes
come first. The order is an estimate from reading the compiler. Place a new entry where
its expected work puts it, and delete an entry once the pin has its fix: git keeps it.

Format:

```markdown
### Short title

Found on `<goose commit>`, task NNN. Status: open | reported

What happens and what was expected.

    minimal program

Workaround: ...
```

## Bugs

### A branch's C stays built from its old commit after `fetch --update`

Found on `052dc6f` (`v2026.6`), task 067. Status: open

A package imported at a branch, `import tls from "github.com/kaitk/goose-tls@seal-out";`,
has its C built under `~/.goose/build/pkg/<host>/<path>/<branch>/`, a directory named
for the ref, not the commit. `goose fetch --update program.goose` moves the sources in
`~/.goose/pkg` to the branch's new commit, but the next build links the library made
from the old one, without an error. Here the new commit changed an `extern` struct's
layout, so the program passed the new layout to the old C: the queue sealed nothing at
-O0 and crashed at -O2 (`test/h3/ack_records`, 2026-12-12). Expected: the build is keyed
by the commit the ref resolves to, or `fetch --update` drops it.

    git push origin <branch>          # a change to the package's C
    goose fetch --update app.goose    # the sources move to the new commit
    goose build app.goose             # links the C of the old commit

Workaround: delete the branch's directory under `~/.goose/build/pkg` after
`fetch --update`, or import at a commit.

### A block given a local struct writes to a copy of it

Found on `5c83a5a`, task 021. Status: open (unchanged on `052dc6f`, `v2026.6`)

A function that calls its block with a local struct variable, `F(c)`, gives the block a
copy, so whatever the block changes through it is lost, without an error. Called with a
reference parameter instead, the same block writes through to the caller's value. A
block's parameters can't be typed, so it can't ask for a reference either. The REST
server met this with `json::Reader`: a loader that read each file's records with
`json::each_element(r) { F(r); }` saw the cursor never move, and the parse failed at
byte 1. Expected: the compiler refuses the write to a copy. The block's parameter binds
the argument as an untyped function parameter does, which for a fixed-size value is a
copy from `f(x)` and a reference only from `f(&x)` (spec §3.8, §7.1).

    struct Cursor { pos: i64 }

    fn advance(c: Cursor&) { c.pos++; }

    fn each_twice<F>() {
        var c = Cursor { pos: 0 };
        F(c);
        F(c);
        print(c.pos);       // 0, and the block printed 1 twice
    }

    fn main() { each_twice() { it => advance(it); print(it.pos); }; }

Workaround: pass the block a struct that holds a reference, `struct Cursor { r:
json::Reader& }`, and bind it in the block with `let r .= c.r;`
(`bench/rest/goose/app.goose`, `load_each`). Or pass the local's reference, `F(&c)`,
which the block then binds (goose-rest, 2026-10-13).

The loops met it too: `serve(cfg, fresh) { ev, st, out => ... }` gave the block a copy
of the per-request state, so what a handler kept there at REQUEST was gone at WAKE.
Found by goose-rest's task 009 (2026-10-13); the loops pass `&x.state`. The same copy
happens when the struct is a field reached through a reference, `F(x.state)` with `x` a
`Conn&`, and there the compiler warns of the `&` that prevents it: "redundant &:
x.state is passed by reference without it (§4.1)". Without the `&`, the block's writes
are lost as above (checked at `46356c2`).

## Feature requests

### `json::format_string` scans a byte at a time

Found on `46356c2`, task 033. Status: open (not reported)

`json::plain`, which `format_string` and `format_key` call on every string, tests each
byte in a loop. In the REST server's tier C it takes about a third of the user cycles,
and the same instructions take up to 7% more of them when the binary's layout puts
the loop across a cache line, which any edit to the program can do. std's own
`find_any` runs a `ByteSet` over 16 bytes at a time:

    let ESCAPED = escaped_set();
    fn escaped_set() -> ByteSet {
        var m = [false; 256];
        for i in 256 { m[i] = i < 0x20 || i == '"' || i == '\\'; }
        return byte_set(m);
    }
    fn plain(s: u8[:]) -> bool { find_any(s, ESCAPED) < 0 }

In std it would be json's first computed global, so every thread that uses `json` would
carry its own copy of the 293-byte `ByteSet` (globals are copied per thread, next entry).
With that change, std's own `stdlib_json` test gives the same output, both compiled
and under the JIT.

Workaround: the package's `http::json_string` looks for a byte to escape with
`find_any`, and appends the runs between escapes whole. The REST server, the HttpArena
server, and the examples write their JSON strings with it. Checking with
`find_any` first served serialized B and C 11-23% faster
([measurement](results.md#2026-10-14-rest-strings-scanned-16-bytes-at-a-time)). Object
keys still go through `format_key`, and the REST dataset generator still calls
`format_string`.

### Eight bytes read into a `u64` stay eight loads

Found on `052dc6f` (`v2026.6`), task 080. Status: open (not reported)

A Goose program has no way to load eight bytes of a `u8` slice as one `u64`: the
expression below makes eight byte loads, shifts, and ORs, where C's compilers merge the
same expression into one `mov`, and std's `binary::read_u64le` composes its value the
same way (not measured). The generated C
puts each index in a temporary and each shift through `gs_shl_u64`, and gcc 15 at
`-O2` doesn't merge the loads through them:

    fn word_at(s: const u8[:], at: i64) -> u64 {
        return s[at] | s[at + 1] as u64 << 8 | s[at + 2] as u64 << 16 | s[at + 3] as u64 << 24 |
               s[at + 4] as u64 << 32 | s[at + 5] as u64 << 40 | s[at + 6] as u64 << 48 |
               s[at + 7] as u64 << 56;
    }

It compiles to 8 `movzbl`s, 7 shifts, and 7 ORs; a `for i in 8` loop over the bytes
stays a loop. That rules out testing a word at a time in Goose: a test of a JSON string
under 16 bytes for escapes, 8 bytes at a time, cost REST tier C 68K instructions a
request more than `find_any`'s byte loop, and 4% of its rate (2026-12-17, v0.8.2).
Expected: a constant shift emitted inline, as `<<` in C, so that gcc merges the loads;
or an unaligned load in std.

Workaround: none; `http::json_string` scans with `find_any`. Its tail under 16 bytes
is the runtime's to speed up (task 080).

### Each data stack a thread touches costs page tables of its own

Found on `052dc6f` (`v2026.6`). Status: open (not reported)

Every data stack is a reservation of `GS_STACK_RESERVE`, 2 GB by default, and the
reservations sit side by side. A page-table page maps 2 MB and a page directory 1 GB,
so no two stacks share either: the first page a thread touches in a stack costs a page
of each, 8 KiB, beside the page itself. A thread touches many stacks, so a program with
many workers pays it many times. Plod's HttpArena entry, 64 workers on io_uring
serving static-h2 over TLS (h2load, 256 connections, `-m 32`), has 6,005 data stacks,
2,376 of them touched under load, and 19.6 MiB of page tables, about half of its
kernel memory (the cgroup's `memory.stat`, and `/proc/<pid>/smaps` for the stacks
touched; Tiamat, WSL2 kernel 6.18, 2026-12-17). Built with `--stack-reserve 256M`,
which puts four stacks in a page directory, the same server's kernel memory falls from
40 to 34 MiB at the same rate. Expected: the stacks a thread touches packed so that they
share page-table pages, such as each thread's stacks reserved together with the first
pages of each near the others, which would leave the default reservation as it is.

    import std;
    import os;

    // A field of /proc/self/status, in kB.
    fn status_kb(field: const u8[:]) -> i64 {
        var text: u8[>..] = [];
        guard read_file("/proc/self/status", text) else { return -1; }
        var at = find(text, field);
        var n: i64 = 0;
        for c in text[at + field.len..] {
            if c >= '0' && c <= '9' { n = n * 10 + (c - '0'); }
            else if n > 0 { break; }
        }
        return n;
    }

    var grown: u8[>..];

    struct Ready { n: i64 }

    thread_fn worker(n: i64) {
        for i in 1000 { grown.push(1); }
        qput(Ready { n: n });
        qget<i64>();
    }

    fn main() {
        let before = status_kb("VmPTE:");
        var ids: i64[>..] = [];
        for i in 64 { ids.push(thread_spawn(worker, i)); }
        for i in 64 { qget<Ready>(); }
        print("64 workers: VmPTE ", status_kb("VmPTE:") - before, " kB more");
        for i in 64 { qput(0); }
        for id in ids { thread_wait(id); }
    }

Each worker here touches one stack (`goose build --stacks`). Built with `goose build
--cc gcc`, it prints 1,072 to 1,100 kB; with `--stack-reserve 64M`, 824 kB: about 4 KiB
a worker, the page directory its stack doesn't share.

Workaround: none. A smaller `--stack-reserve` is the program's choice, and caps how far
a stack can grow.

### A worker holds its globals twice, and its spawner keeps a third copy

Found on `0bdbd18`, task 025. Status: open (unchanged at `46356c2`)

`thread_spawn` copies the globals a worker uses through three buffers, and only the
worker's own stacks are needed once it starts:

- The spawning thread builds an image of the arguments and of each global on one of
  its data stacks (`thread_spawn` in `src/codegen_builtins.h`).
- `gs_thread_start` copies that image into a `malloc`ed packet, which
  `gs_thread_main` frees only when the worker returns (`src/runtime/runtime_threads.h`).
- The worker's entry thunk copies each global out of the packet into a data stack of
  its own.

No data stack gives its pages back while its thread runs: there is no `madvise` or
decommit, so a scope's end or a `clear()` lowers the stack's top and nothing else. So
each worker holds its globals twice, the packet and its stacks, and the spawning thread
keeps the image's pages committed, beside its own globals, for its life. That matches
task 025's idle VmRSS table: a tier C worker costs 21 MB serialized and 71 MB templated,
about twice the 11 and 37 MB its globals take (estimated from the record types). The
1-worker intercept, 58 and 156 MB, is about main's globals, the image, the 12 MB file
it parsed, and that worker. Expected: the packet freed once the thunk has unpacked
it, or the globals unpacked straight from the spawner's image.

    import std;
    import os;

    var big: u8[>..];

    // VmRSS, in MB.
    fn rss() -> i64 {
        var text: u8[>..] = [];
        guard read_file("/proc/self/status", text) else { return -1; }
        var at = find(text, "VmRSS:");
        var n: i64 = 0;
        for c in text[at + 6..] {
            if c >= '0' && c <= '9' { n = n * 10 + (c - '0'); }
            else if n > 0 { break; }
        }
        return n / 1024;
    }

    thread_fn worker(n: i64) {
        print("worker sees ", big.len / 1048576, " MB; process ", rss(), " MB");
        qget<i64>();
    }

    fn main() {
        for i in 100000000 { big.push(1); }
        print("main filled 95 MB; process ", rss(), " MB");
        let id = thread_spawn(worker, 0);
        qput(0);
        thread_wait(id);
        print("after the worker returned; process ", rss(), " MB");
    }

Measured on the desktop (WSL2 kernel 6.18.54.1, `goose build --cc gcc --standalone`,
2026-10-14): 97 MB after main fills `big`, 383 MB while the worker runs (`big`, the
image, the packet, and the worker's copy: four of 95 MB), and 192 MB after it returns
(`big` and the image, still in main).

Workaround: `rest.goose` loads the records on a loader thread, which spawns the workers
and returns, so the runtime unmaps its stacks, the image among them. It clears what
the workers don't read before it spawns them. Nothing here frees the packet. The
loops' large fixed globals, 495 KiB of the 569 KiB of globals a worker of Plod's
HttpArena entry holds, grow on first use instead (`h3.goose`, `file.goose`): that
entry's idle workers went from 2.8 to 1.7 MiB each (`v2026.6`, 2026-12-16).

### An optional passed as `null` at one call and a value at another specializes twice

Found on `0bdbd18`, task 027. Status: open (unchanged at `46356c2`)

A function that takes `const T?` and is called with the constant `null` at one site and
with a value at another is specialized once for each, and so is every function it
passes the optional on to. Task 027's p1 (`a9783c8`) passed the loops' wake that way
through `go`, `drive`, `advance`, `pump`, and `answer`, which grew `.text` from 267 to
424 KB and cost 39.5 user instructions per request on epoll and 45.0 on uring, and was
reverted. The idiom it would have replaced is a sentinel: the event as a struct with a
`u8` kind, a placeholder `NO_EVENT` passed as `const Event&`, and a flag beside it.

A program in four variants tells the two parts of p1 apart: the event as a struct with
a kind or as a fixed-mode enum matched by its tag, and the wake as `const Ev&` with a
flag or as `const Ev?` passed `null` from one site and a value from another. With the
optional, Goose makes 97 specializations where it makes 93 with the reference, struct
or enum alike; the enum makes none more. gcc then folds all four to the same machine
code: 10 user instructions per iteration (`perf stat -e instructions:u`, 10 and 110
million iterations, the difference, 3 runs each, Ryzen 7 5800X3D, WSL2 kernel
6.18.54.1, gcc 15.2.0, `goose build --cc gcc --standalone`) and the same 3,373 bytes of
`.text`. So matching on the tag costs nothing, and the second specialization costs
nothing where gcc can merge it. In the loops, whose `answer` holds the whole inlined
handler (about 17 KB), the two copies stay apart, and p1's instructions came with
them. The struct variant, alone:

    struct Req { a: i64, b: i64 }
    struct Ev { kind: u8, req: const Req&, data: const u8[:], tag: i32 = 0 }
    var sink: i64 = 0;

    fn handle(ev: Ev) { if ev.kind == 0 { sink += ev.req.a + ev.data.len; } else { sink += ev.tag; } }
    fn answer(r: const Req&, data: const u8[:], wake: const Ev?) {
        if wake { handle(wake); }
        handle(Ev { kind: 0, req: r, data: data });
    }
    fn drive(r: const Req&, data: const u8[:], wake: const Ev?) {
        for k in 4 { if k == 0 { answer(r, data[k..], wake); } else { answer(r, data[k..], null); } }
    }
    fn go(r: const Req&, data: const u8[:], wake: const Ev?) { drive(r, data, wake); }

    fn main() {
        let r = Req { a: 1, b: 2 };
        let w = Ev { kind: 6, req: r, data: "", tag: 3 };
        for i in 100000000 {
            if i % 1024 == 1023 { go(r, "GET /x HTTP/1.1", w); } else { go(r, "GET /x HTTP/1.1", null); }
        }
        print(sink);
    }

`goose --check` reports 10 specializations for it, and 6 with `wake: const Ev&`, a
`woke: bool` beside it, and a placeholder event where it passes `null`.

Workaround: the sentinel the loops kept: `Event` with a `u8` kind and `NO_EVENT`,
passed as `const Event&`. An enum `Event` would be free if Goose specialized a function
once for an optional argument, whatever its call sites pass.

### A function can't keep its block from returning past it

Found on `46356c2`, task 027. Status: open; narrowed on `052dc6f` (`v2026.6`)

A `return` in a block returns from the function the block is written in, through the
function that calls the block, whose frames unwind (spec §7.6). Since `v2026.4`, a
`defer` in the function that calls the block runs on such a return (spec §6.6), so a
loop can close its sockets, answer the request, and tell that the block left early.
What is left: nothing a function can declare refuses such a block, as Kotlin's
`crossinline` does, and the compiler says nothing. In `examples/`, three handlers
written as blocks returned early; each ended its worker's loop with the request
unanswered and the client waiting. Expected: a way for a function to refuse a block
that returns past it.

    fn serve<H>(n: i64) {
        print("open");
        for i in n { H(i); }
        print("closed");
    }

    fn worker() {
        serve(3) { i =>
            if i == 1 { return; }
            print("answered ", i);
        };
        print("serve returned");
    }

    fn main() { worker(); }

    $ goose blockret.goose
    open
    answered 0

Workaround: a handler that returns early is a function, passed by name or called from
the block (`docs/api.md`, "Handler").

### Data built at run time can't be shared read-only between threads

Found on `46356c2`, task 025. Status: open (not asked; contact waits on the maintainer
being allowed)

Threads share only static data (spec §11.2): string literals, `let` globals that lead
only to them, and `const` globals of fixed type with compile-time-evaluable
initializers. Every other global a worker uses is copied at `thread_spawn`. So records
that main loads at startup, and never writes again, cost one copy per worker: a REST
server with 4 workers holds tier C's records and prebuilt JSON four times, 17.4 MB
each, where hyper's threads share one (task 025). The copy is what grows with the
workers: on tier C serialized (2026-12-17, v0.8.2, Plod `v0.5.26`), the server's
resident memory a second after startup was 44, 84, and 165 MiB at 4, 8, and 16
workers, about 10 MiB a worker, 8.7 MB of it the records' strings (`text`). Templated,
whose JSON is in the store, it was 27, 35, and 52 MiB. Expected: a way to share data that
is read-only from the first spawn on, as static data is shared, for example a global
frozen before any thread starts.

A `const` whose initializer calls a function isn't static data either. It compiles,
and is copied to each worker like a `var`, with nothing to say so:

    struct Rec { id: i64, n: i32 }

    fn make() -> Rec[4] {
        var r: Rec[4] = [Rec { id: 0, n: 0 }; 4];
        for i in 4 { r[i] = Rec { id: i * 10, n: i as i32 }; }
        return r;
    }

    const RECS: Rec[4] = make();

    thread_fn worker(i: i64) { print(RECS[i].id); }

    fn main() { thread_wait(thread_spawn(worker, 2)); }

The generated C fills `GS_GL->RECS_g` at startup and copies it into the worker's
globals (`memcpy(&GS_GL->RECS_g, img, ...)`). Still so on v2026.6 (2026-12-17, macOS):
a 40 MB `const BIG: const u8[>..] = make();` read by 4 workers held 402 MB resident,
two copies a worker, the spawn's packet and its globals, and main's. v2026.6's §11.2
already reasons that no instance writes a `const` global once the globals are
initialized, before any worker exists; it applies that only to where its references
lead.

`embed_file(path)` is the one way to share bytes made outside the program: every worker
views the same static data. The bytes are compiled into the program (a 10 MB file
makes 47 MB of generated C), and a worker must read them in place, since parsing them
into its own arrays copies them again.

Workaround: none for the copy itself. Task 025 works on keeping it to one per worker,
without the second that `thread_spawn`'s packet keeps.
