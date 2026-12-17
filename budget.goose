// A worker's budget for blocked writers (Config.memory_budget). A connection
// whose client doesn't take what it was sent holds the kernel's send and
// receive buffers, which autotuning grows to megabytes, out of reach of any
// count the loop keeps. So while it waits on its client, a connection is
// charged a fixed reservation from its worker's share, and one whose charge
// doesn't fit is shed. Each worker's share and charges are globals, which
// Goose gives each thread its own copy of: nothing is shared.
namespace http;

import std;
import os;

// A blocked writer's charge: about the most one held when few shared the
// CPU, 2.5 MiB of send queue, its receive queue, and the worker's memory
// for it (task 081).
let BLOCKED_RESERVE: i64 = 3145728;

// The worker's share in bytes, or -1 for no budget, and what its blocked
// writers hold of it.
var blocked_share: i64 = -1;
var blocked_held: i64 = 0;

// Each of workers' share of budget, Config.memory_budget, given limit, the
// smallest cgroup memory.max on the process's path or -1 for none, and
// baseline, the bytes the process holds as it starts: three quarters of the
// budget, less baseline, over the workers. -1 for no budget. Fails for a
// budget below -1, or a share too small for one charge.
fn memory_share(budget: i64, limit: i64, baseline: i64, workers: i64) -> i64, Error {
    let ok = Error { call: "", code: 0 };
    guard budget >= -1 else { return -1, Error { call: "memory_budget", code: EINVAL }; }
    let total = if budget == -1 { -1 } else if budget == 0 { limit } else if limit >= 0 { min(budget, limit) } else { budget };
    guard total >= 0 else { return -1, ok; }
    let share = (total / 4 * 3 - baseline) / max(workers, 1);
    guard share >= BLOCKED_RESERVE else { return -1, Error { call: "memory_budget", code: EINVAL }; }
    return share, ok;
}

// The smallest finite cgroup v2 memory.max from the process's cgroup up to
// the root, or -1 where there's none, as outside Linux.
fn cgroup_limit() -> i64 {
    var text: u8[>..] = [];
    guard read_file("/proc/self/cgroup", text) else { return -1; }
    // cgroup v2's line is "0::/path"; v1's name their controllers.
    var dir: u8[>..] = [];
    dir.append("/sys/fs/cgroup");
    let root = dir.len;
    each_split(text, '\n') { if starts_with(it, "0::/") { dir.append(trim(it[3..])); } };
    while dir.len > root && dir[dir.len - 1] == '/' { dir.resize(dir.len - 1); }
    var least: i64 = -1;
    loop {
        var file: u8[>..] = [];
        file.append(dir);
        file.append("/memory.max");
        var value: u8[>..] = [];
        if read_file(file, value) {
            // "max" is no limit.
            let n, number = parse_int(trim(value));
            if number && (least < 0 || n < least) { least = n; }
        }
        guard dir.len > root else { break; }
        dir.resize(rfind(dir, "/"));
    }
    return least;
}

// The process's resident memory in bytes, or 0 where /proc has none.
fn resident() -> i64 {
    var text: u8[>..] = [];
    guard read_file("/proc/self/status", text) else { return 0; }
    var kb: i64 = 0;
    each_split(text, '\n') {
        if starts_with(it, "VmRSS:") {
            let w = words(it[6..]);
            if w.len > 0 {
                let n, number = parse_int(w[0]);
                if number { kb = n; }
            }
        }
    };
    return kb * 1024;
}

// Sets the worker's share for cfg, at its loop's start.
fn budget_blocked(cfg: Config) -> Error {
    blocked_held = 0;
    let limit = if cfg.memory_budget == -1 { -1 } else { cgroup_limit() };
    let share, e = memory_share(cfg.memory_budget, limit, resident(), worker_count(cfg));
    blocked_share = share;
    return e;
}

// Charges a connection that starts waiting on its client. False when the
// share can't take it, and the connection is to be shed.
fn charge_blocked() -> bool {
    guard blocked_share >= 0 else { return true; }
    guard blocked_held + BLOCKED_RESERVE <= blocked_share else { return false; }
    blocked_held += BLOCKED_RESERVE;
    return true;
}

// Gives back a charge, once its connection drains or closes.
fn release_blocked() {
    if blocked_share >= 0 { blocked_held -= BLOCKED_RESERVE; }
}
