// Config.memory_budget (budget.goose): each worker's share of the budget, of
// the cgroup's limit, or of the smaller, and a loop that fails at its start
// for a share too small for one blocked writer, before it opens a listener.
import std;
import http from "../../";

let MIB: i64 = 1048576;

fn show(budget: i64, limit: i64, baseline: i64, workers: i64) {
    let share, e = http::memory_share(budget, limit, baseline, workers);
    if e.code != 0 {
        print("budget ", budget, ", limit ", limit, ": ", e.call, " ", if e.code == http::EINVAL { "EINVAL" } else { "?" });
    } else if share < 0 {
        print("budget ", budget, ", limit ", limit, ": no budget");
    } else {
        print("budget ", budget, ", limit ", limit, ", baseline ", baseline, ", ", workers, " workers: ", share, " each");
    }
}

fn main() {
    show(-1, 4096 * MIB, 0, 4);
    show(0, -1, 0, 4);
    show(0, 4096 * MIB, 16 * MIB, 4);
    show(8192 * MIB, 4096 * MIB, 16 * MIB, 4);
    show(1024 * MIB, 4096 * MIB, 0, 2);
    show(1024 * MIB, -1, 0, 2);
    show(-2, -1, 0, 2);
    show(0, 64 * MIB, 16 * MIB, 16);
    show(16 * MIB, -1, 16 * MIB, 1);
    // A positive budget applies wherever the process runs; 2 MiB leaves a
    // worker less than one charge even where there's no baseline to measure.
    let cfg = http::Config { address: "127.0.0.1", port: 1, workers: 1, memory_budget: 2 * MIB, .. };
    let e = http::serve(cfg) { req, body, out => http::respond(out, 200, "text/plain", "x"); };
    print("serve: ", e.call, " ", e.code == http::EINVAL);
    let f = http::serve_epoll(cfg) { req, body, out => http::respond(out, 200, "text/plain", "x"); };
    print("serve_epoll: ", f.call, " ", f.code == http::EINVAL);
}
