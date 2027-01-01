// Config.memory_budget (budget.goose): the bytes a budget comes to, each
// worker's share of them, an implicit budget too small to share, which means
// none, and an explicit one, which a loop refuses at its start, before it
// opens a listener, on its own and under run.
namespace memory_budget;

import std;
import http from "../../../";

let MIB: i64 = 1048576;

fn show(budget: i64, limit: i64, baseline: i64, workers: i64) {
    let total = http::budget_total(budget, limit);
    let share, e, small = http::memory_share(budget, total, baseline, workers);
    var line: u8[>..] = [];
    format(line, "budget ", budget, ", limit ", limit, ", baseline ", baseline, ", ", workers, " workers: ");
    if e.code != 0 { format(line, e.call, " ", if e.code == http::EINVAL { "EINVAL" } else { "?" }); }
    else if small { line.append("too small to share: no budget"); }
    else if share < 0 { line.append("no budget"); }
    else { format(line, share, " each"); }
    print(line);
}

fn handle(req: http::Request, body: const u8[:], out: http::Reply) {
    http::respond(out, 200, "text/plain", "x");
}

thread_fn worker(cfg: http::Config) {
    let e = http::serve(cfg) { req, body, out => handle(req, body, out); };
    print("serve under run: ", e.call, " ", e.code == http::EINVAL);
}

thread_fn run() {
    show(-1, 4096 * MIB, 0, 4);
    show(0, -1, 0, 4);
    show(0, 4096 * MIB, 16 * MIB, 4);
    show(8192 * MIB, 4096 * MIB, 16 * MIB, 4);
    show(1024 * MIB, 4096 * MIB, 0, 2);
    show(1024 * MIB, -1, 0, 2);
    show(-2, -1, 0, 2);
    show(0, 64 * MIB, 16 * MIB, 16);
    show(16 * MIB, -1, 16 * MIB, 1);
    show(16 * MIB, 64 * MIB, 16 * MIB, 1);
    // A positive budget applies wherever the process runs; 2 MiB leaves a
    // worker less than one charge even where there's no baseline to measure.
    let cfg = http::Config { address: "127.0.0.1", port: 1, workers: 1, memory_budget: 2 * MIB, .. };
    let e = http::serve(cfg) { req, body, out => handle(req, body, out); };
    print("serve: ", e.call, " ", e.code == http::EINVAL);
    let f = http::serve_epoll(cfg) { req, body, out => handle(req, body, out); };
    print("serve_epoll: ", f.call, " ", f.code == http::EINVAL);
    http::run(cfg, worker);
}
