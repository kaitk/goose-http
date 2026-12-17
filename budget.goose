// A worker's budget for blocked writers (Config.memory_budget). A connection
// whose client doesn't take what it was sent holds the kernel's send and
// receive buffers, which autotuning grows to megabytes, out of reach of any
// count the loop keeps. So while it waits on its client, a connection is
// charged a fixed reservation from its worker's share, and one whose charge
// doesn't fit is shed. run works out the share once, before it spawns the
// workers; each worker's charges are globals, which Goose gives each thread
// its own copy of.
namespace http;

import std;
import os;

// A blocked writer's charge: about the most one held when few shared the
// CPU, 2.5 MiB of send queue, its receive queue, and the worker's memory
// for it (task 081).
let BLOCKED_RESERVE: i64 = 3145728;

// What the process-wide share holds besides a share, or -1 for no budget:
// no share worked out, outside run, and a budget the loops refuse.
let BUDGET_UNSET: i64 = -2;
let BUDGET_INVALID: i64 = -3;

// The share run worked out for its workers (shim/shared.c): set before it
// spawns them and read as each loop starts, or BUDGET_UNSET.
extern fn budget_share_set(share: i64);
extern fn budget_share_get() -> i64;

// The worker's share in bytes, or -1 for no budget, and what its blocked
// writers hold of it.
var blocked_share: i64 = -1;
var blocked_held: i64 = 0;

// Lab only: the charge, from GH_RESERVE in bytes, and what the worker's
// diagnostic line reports to stderr each second while anything moves.
var blocked_reserve: i64 = BLOCKED_RESERVE;
var blocked_charges: i64 = 0;
var blocked_releases: i64 = 0;
var blocked_sheds: i64 = 0;
var blocked_high: i64 = 0;
var blocked_reported: i64 = -1;

fn read_reserve() {
    var text: u8[>..] = [];
    if env("GH_RESERVE", text) {
        let n, number = parse_int(trim(text));
        if number && n > 0 { blocked_reserve = n; }
    }
}

// Lab only: one line for the worker id, the first time, and after anything
// moved since the last, or while charges are held.
fn blocked_report(id: i64) {
    let moved = blocked_charges + blocked_releases + blocked_sheds;
    guard blocked_reported < 0 || moved != blocked_reported || blocked_held > 0 else { return; }
    blocked_reported = moved;
    var line: u8[>..] = [];
    format(line, "budget w=", id, " share=", blocked_share, " reserve=", blocked_reserve, " held=", blocked_held,
           " high=", blocked_high, " charges=", blocked_charges, " releases=", blocked_releases,
           " sheds=", blocked_sheds, "\n");
    write_stderr(line);
}

// The bytes budget, Config.memory_budget, comes to, given limit, the
// smallest cgroup memory.max on the process's path or -1 for none: -1 for
// no budget.
fn budget_total(budget: i64, limit: i64) -> i64 {
    return if budget == 0 { limit } else if budget > 0 && limit >= 0 { min(budget, limit) } else if budget > 0 { budget } else { -1 };
}

// Each of workers' share of total, budget_total's for budget: three
// quarters of it, less baseline, the bytes the process holds as it starts,
// over the workers; -1 for no budget. A budget below -1, or a positive one
// whose share is too small for one charge, fails. Where an implicit budget,
// 0's cgroup limit, leaves too little, there's no budget, and the last
// result is true.
fn memory_share(budget: i64, total: i64, baseline: i64, workers: i64) -> i64, Error, bool {
    let ok = Error { call: "", code: 0 };
    guard budget >= -1 else { return -1, Error { call: "memory_budget", code: EINVAL }, false; }
    guard total >= 0 else { return -1, ok, false; }
    let share = (total / 4 * 3 - baseline) / max(workers, 1);
    guard share < blocked_reserve else { return share, ok, false; }
    guard budget == 0 else { return -1, Error { call: "memory_budget", code: EINVAL }, false; }
    return -1, ok, true;
}

// The share for each of workers loops cfg runs: a share, -1 for no budget,
// or BUDGET_INVALID. Says on stderr why where a cgroup's limit is too small
// to budget.
fn resolve_budget(cfg: const Config&, workers: i64) -> i64 {
    read_reserve();
    let limit = if cfg.memory_budget >= 0 { cgroup_limit() } else { -1 };
    let total = budget_total(cfg.memory_budget, limit);
    let baseline = if total >= 0 { resident() } else { 0 };
    let share, e, small = memory_share(cfg.memory_budget, total, baseline, workers);
    write_stderr(str("budget: memory_budget=", cfg.memory_budget, " limit=", limit, " baseline=", baseline,
                     " workers=", workers, " reserve=", blocked_reserve, " share=", share, "\n"));
    if small {
        write_stderr(str("memory_budget: the cgroup's memory.max of ", limit, " bytes leaves each of ", workers,
                         " workers less than one charge of ", blocked_reserve,
                         " bytes, so there's no budget; set Config.workers lower, or Config.memory_budget\n"));
    }
    return if e.code != 0 { BUDGET_INVALID } else { share };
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

// Takes the worker's share as its loop starts: run's, or for a loop the
// program started itself, one worked out here for max(cfg.workers, 1)
// loops.
fn budget_blocked(cfg: Config) -> Error {
    blocked_held = 0;
    blocked_charges = 0;
    blocked_releases = 0;
    blocked_sheds = 0;
    blocked_high = 0;
    blocked_reported = -1;
    read_reserve();
    var share = budget_share_get();
    if share == BUDGET_UNSET { share = resolve_budget(cfg, max(cfg.workers, 1)); }
    blocked_share = if share == BUDGET_INVALID { -1 } else { share };
    guard share != BUDGET_INVALID else { return Error { call: "memory_budget", code: EINVAL }; }
    return Error { call: "", code: 0 };
}

// Charges a connection that starts waiting on its client, even past the
// share, so that every blocked writer holds a charge until it drains or
// closes. False when the charge didn't fit, and the connection is to be
// shed.
fn charge_blocked() -> bool {
    guard blocked_share >= 0 else { return true; }
    blocked_held += blocked_reserve;
    blocked_charges++;
    blocked_high = max(blocked_high, blocked_held);
    let fits = blocked_held <= blocked_share;
    if !fits { blocked_sheds++; }
    return fits;
}

// Gives back a charge, once its connection drains or closes.
fn release_blocked() {
    guard blocked_share >= 0 else { return; }
    blocked_held -= blocked_reserve;
    blocked_releases++;
}
