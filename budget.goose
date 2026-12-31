// A worker's budget for blocked writers (Config.memory_budget). A connection
// whose client doesn't take what it was sent holds the kernel's send and
// receive buffers, which autotuning grows to megabytes, out of reach of any
// count the loop keeps. So while it waits on its client, a connection is
// charged a fixed reservation from its worker's share. An h2 connection is
// charged besides for the DATA its streams hold, in bytes, since that's in the
// worker's own pool: of responses, for their client's windows, and of request
// bodies, while they're gathered or their handler waits. The oldest charge
// gives way first. run works out the share once, before it spawns the workers;
// each worker's charges are globals, which Goose gives each thread its own copy
// of.
namespace http;

import std;
import os;

// A blocked writer's charge: about the most one held when few shared the
// CPU, 2.5 MiB of send queue, its receive queue, and the worker's memory
// for it (task 081).
let BLOCKED_RESERVE: i64 = 3145728;

// What the process-wide share holds besides a share, or -1 for no budget:
// no share worked out, outside run, and a budget the loops refuse.
let BUDGET_UNSET:   i64 = -2;
let BUDGET_INVALID: i64 = -3;

// The share run worked out for its workers (shim/shared.c): set before it
// spawns them and read as each loop starts, or BUDGET_UNSET.
extern fn budget_share_set(share: i64);
extern fn budget_share_get() -> i64;

// The worker's share in bytes, or -1 for no budget, and what its
// connections are charged of it.
var blocked_share: i64 = -1;
var blocked_held:  i64 = 0;

// Circular FIFO indexed by connection slot: whether it's charged for its
// blocked socket, and the bytes its h2 streams hold. A slot keeps its place
// while it's charged for either, and leaves before reuse, so even a writer
// that drains and blocks again goes to the back.
struct Charge { prev: i64 = -1, next: i64 = -1, socket: bool = false, bytes: i64 = 0 }
var charges: Charge[>..] = [];
var oldest:  i64         = -1;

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
    guard share < BLOCKED_RESERVE else { return share, ok, false; }
    guard budget == 0 else { return -1, Error { call: "memory_budget", code: EINVAL }, false; }
    return -1, ok, true;
}

// The cgroup's limit, where cfg asks for it, or -1.
fn budget_limit(cfg: const Config&) -> i64 { if cfg.memory_budget >= 0 { cgroup_limit() } else { -1 } }

// memory_share for cfg's budget under limit, budget_limit's, with what the
// process holds now.
fn budget_shares(cfg: const Config&, limit: i64, workers: i64) -> i64, Error, bool {
    let total = budget_total(cfg.memory_budget, limit);
    let share, e, small = memory_share(cfg.memory_budget, total, if total >= 0 { resident() } else { 0 }, workers);
    return share, e, small;
}

// The share for each of workers loops cfg runs: a share, -1 for no budget,
// or BUDGET_INVALID. Says on stderr why where a cgroup's limit is too small
// to budget.
fn resolve_budget(cfg: const Config&, workers: i64) -> i64 {
    let limit = budget_limit(cfg);
    let share, e, small = budget_shares(cfg, limit, workers);
    if small {
        write_stderr(str("memory_budget: the cgroup's memory.max of ", limit, " bytes leaves each of ", workers,
                         " workers less than one charge of ", BLOCKED_RESERVE,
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
    oldest = -1;
    // A loop that ran before on this thread may have failed with some.
    for &c in charges { c = Charge { .. }; }
    var share = budget_share_get();
    if share == BUDGET_UNSET { share = resolve_budget(cfg, max(cfg.workers, 1)); }
    blocked_share = if share == BUDGET_INVALID { -1 } else { share };
    guard share != BUDGET_INVALID else { return Error { call: "memory_budget", code: EINVAL }; }
    return Error { call: "", code: 0 };
}

// Adds n bytes to slot i's charge, which goes to the back if it had none.
fn charge(i: i64, n: i64) {
    while charges.len <= i { charges.push(Charge { .. }); }
    blocked_held += n;
    guard charges[i].next < 0 else { return; }
    if oldest < 0 {
        oldest = i;
        charges[i].prev = i;
        charges[i].next = i;
    } else {
        let last = charges[oldest].prev;
        charges[i].prev = last;
        charges[i].next = oldest;
        charges[last].next = i;
        charges[oldest].prev = i;
    }
}

// Takes n bytes from slot i's charge, which leaves with the last of it.
fn uncharge(i: i64, n: i64) {
    blocked_held -= n;
    let link = charges[i];
    guard !link.socket && link.bytes == 0 else { return; }
    charges[link.prev].next = link.next;
    charges[link.next].prev = link.prev;
    if oldest == i { oldest = if link.next == i { -1 } else { link.next }; }
    charges[i] = Charge { .. };
}

// Charges slot i for its blocked socket, once. Returns the slot to shed, or
// -1. Its caller sheds it, and charge_over's after it, until that's -1. Where
// i alone would be more than the share, it's i, not charged, and no other
// goes for it.
fn charge_blocked(i: i64) -> i64 {
    guard blocked_share >= 0 else { return -1; }
    if i < charges.len {
        if charges[i].socket { return -1; }
        if charges[i].bytes + BLOCKED_RESERVE > blocked_share { return i; }
    }
    charge(i, BLOCKED_RESERVE);
    charges[i].socket = true;
    return charge_over();
}

// The slot to shed for the charges to fit the share, or -1 once they do.
fn charge_over() -> i64 { if blocked_held <= blocked_share { -1 } else { charge_first() } }

// Charges slot i for n bytes more that its h2 streams are to hold, before
// they're allocated: SHED(slot) closes the connections whose charges go
// first, which frees what they hold at once, until the share has the room.
// False, with the n not charged, where slot i is the one to go: its charge
// comes first, or alone is more than the share, for which no other goes.
fn charge_held<SHED>(i: i64, n: i64) -> bool {
    guard blocked_share >= 0 else { return true; }
    let own = if i >= charges.len { 0 } else { charges[i].bytes + (if charges[i].socket { BLOCKED_RESERVE } else { 0 }) };
    guard own + n <= blocked_share else { return false; }
    charge(i, n);
    charges[i].bytes += n;
    loop {
        let victim = charge_over();
        guard victim >= 0 else { return true; }
        if victim == i { break; }
        SHED(victim);
    }
    release_held(i, n);
    return false;
}

// Ends connections until HTTP/3's and those charged fit the share together
// (h3_make_room): SHED(slot) closes one of conns, a loop's. False where it's
// driven, the one the loop drives, or -1, that is to go. That one has just
// moved.
fn fit_h3<H, SHED>(tls, conns, driven: i64, now: i64, cfg: const Config&) -> bool {
    while h3_over(tls) {
        let i, at, marked = charge_stillest() {
            if it == driven { now } else { conns[it].deadline - (if conns[it].h2 >= 0 { cfg.idle_ms } else { cfg.write_ms }) }
        };
        guard h3_make_room(tls, at, now, marked, H) else { break; }
        if i == driven { return false; }
        SHED(i);
    }
    return true;
}

// Slot i's h2 streams freed n of the bytes charge_held charged.
fn release_held(i: i64, n: i64) {
    guard blocked_share >= 0 else { return; }
    charges[i].bytes -= n;
    uncharge(i, n);
}

// Slot i's socket isn't blocked any more. What its h2 streams hold stays
// charged, in its place.
fn release_blocked(i: i64) {
    guard i < charges.len && charges[i].socket else { return; }
    charges[i].socket = false;
    uncharge(i, BLOCKED_RESERVE);
}

// The slot whose charge goes first: the oldest that the handler hasn't marked
// (trust), or the oldest where it marked them all.
fn charge_first() -> i64 {
    guard trusted_n > 0 else { return oldest; }
    var i = oldest;
    while guest_marked(i) {
        i = charges[i].next;
        if i == oldest { break; }
    }
    return i;
}

// Of the charged connections, the slot of the one that moved longest ago, and
// when, which AT gives for a slot; or -1 and -1. One the handler marked
// (trust), which the last result says, only where it marked them all. For room
// that HTTP/3 needs (h3_make_room): among themselves the oldest charge goes.
fn charge_stillest<AT>() -> i64, i64, bool {
    var found: i64 = -1;
    var since: i64 = -1;
    var marked = false;
    var i = oldest;
    while i >= 0 {
        let at = AT(i);
        let m = guest_marked(i);
        if found < 0 || (if m == marked { at < since } else { marked }) {
            found = i;
            since = at;
            marked = m;
        }
        i = charges[i].next;
        if i == oldest { break; }
    }
    return found, since, marked;
}
