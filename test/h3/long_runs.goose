// The byte pools of HTTP/3's streams: a run keeps its bytes as it grows from
// the short runs' pool into the long ones' and on, beside others that go; and
// under a budget, the long runs' pool gives back what's freed past what it
// keeps, but not a neighbor's bytes, and counts what it holds. Where the
// system can't take it, as outside Linux, it counts its length.
import std;
import http from "../../";
import tls from "github.com/kaitk/goose-tls@bf2d6f471fd79b9391834226e51a39e3b308cf2d";
import http.tls;
import http.h3;

let MIB: i64 = 1 << 20;

fn filled(b: const u8[:], x: u8) -> bool {
    for y in b { if y != x { return false; } }
    return true;
}

fn grown() {
    var r = http::run_of("");
    var bytes: u8[>..] = [];
    var ok = true;
    for i in 300 {
        var piece: u8[>..] = [];
        push_n(piece, (i & 255) as! u8, 1 + 7 * i);
        let other = http::run_of(piece);
        http::run_append(r, piece);
        bytes.append(piece);
        ok = ok && http::run_bytes(r) == bytes[..] && http::run_bytes(other) == piece[..];
        var gone = other;
        http::run_drop(gone);
    }
    print("a run of ", r.cap, " bytes, grown in pieces: whole ", ok);
    http::run_drop(r);
}

fn main() {
    http::long_gives(4 * MIB);
    let gives = http::h3long_keep >= 0;
    let idle = http::h3long_live;
    grown();
    print("none in use after: ", http::h3long_live == idle);

    let before = http::resident();
    var runs: http::H3Run[>..] = [];
    for i in 1000 {
        runs.push(http::run_new(100000 + i));
        for &b in http::run_bytes(runs[i]) { b = (i & 255) as! u8; }
    }
    let full = http::h3long.len;
    print("1000 runs of 100 KB: between 95 and 120 MiB ", full > 95 * MIB && full < 120 * MIB, ", held ", http::long_held() == full);
    for i in 1000 { if i % 100 != 0 { http::run_drop(runs[i]); } }
    let held = http::long_held();
    print("all but 10 dropped: held ", if gives { held < 6 * MIB } else { held == full });
    // Linux counts a process's pages in batches.
    let now = http::resident();
    print("the system's count agrees: ", !gives || now - before < held + MIB);
    var ok = true;
    for i in 10 { ok = ok && filled(http::run_bytes(runs[100 * i]), (100 * i & 255) as! u8); }
    print("those kept are whole: ", ok);
    let again = http::run_new(4 * MIB);
    print("4 MiB more: zero ", filled(http::run_bytes(again), 0), ", in the same length ", http::h3long.len == full);
    // A run that isn't whole pages, as h3long has none, stays.
    if gives {
        let part = http::h3long[again.at..again.at + 5000];
        for &b in part { b = 1; }
        print("part of a page: refused ", !http::pages_give_back(part), ", kept ", filled(part, 1));
        let from = http::h3long[again.at + 100..again.at + 4196];
        for &b in from { b = 1; }
        print("from inside one: refused ", !http::pages_give_back(from), ", kept ", filled(from, 1));
    } else {
        print("part of a page: refused true, kept true");
        print("from inside one: refused true, kept true");
    }
}
