// h2_head's reuse of a response head's block: each head goes through a
// connection's h2_head and, beside it, through h2_head_block on an encoder
// table of its own, and the two blocks must be the same bytes, before and
// after the table changes: a new entry, the peer's smaller table, a head too
// long to keep, a head not yet whole, and heads taken in turn, more than
// are kept.
import std;
import http from "../../";
import http.hpack;
import check from "../";

var cfg = http::Config { .. };
var h = http::h2_conn(cfg, 0);
reusable[] var spill: u8[>..] = [];
var fresh = http::hpack_table();
var dec = http::hpack_table();

var A: u8[>..] = [];
var B: u8[>..] = [];

fn step(label: const u8[:], head: const u8[:]) {
    var a: u8[>..] = [];
    a.append(head);
    var b: u8[>..] = [];
    b.append(head);
    var got:  u8[>..] = [];
    var want: u8[>..] = [];
    let size = http::h2_head(h, spill, got, a);
    let fsize = http::h2_head_block(fresh, want, b);
    check::same(got, want);
    assert(size == fsize);
    var line: u8[>..] = [];
    format(line, label, ": ");
    if size < 0 {
        line.append("not whole");
    } else {
        // h2_head_block lowercases the names in the head it encodes, so a
        // head left as it was took the kept block.
        line.append(if a[..size] == head[..size] { "reused" } else { "encoded" });
        format(line, ", ", got.len, " bytes,");
        var scratch: u8[>..] = [];
        assert(http::hpack_decode(dec, got, scratch) { n, v =>
            if v.len > 40 { format(line, " ", n, "=(", v.len, " bytes)"); }
            else if n != "date" && n != "server" { format(line, " ", n, "=", v); }
        });
    }
    print(line);
}

fn main() {
    format(A, "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 13\r\n", check::COMMON,
           "\r\nHello, World!");
    format(B, "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 2\r\n", check::COMMON, "\r\nhi");
    step("A, first", A);
    step("A, all indexed", A);
    step("A again", A);
    step("A again", A);
    step("B, another length, unindexed", B);
    step("A, after B", A);
    step("A again", A);
    step("A not yet whole", A[..30]);
    step("A again", A);
    http::hpack_limit(h.enc, 100);
    http::hpack_limit(fresh, 100);
    step("A, the peer's table now 100 bytes", A);
    step("A again", A);
    step("A again", A);
    var long: u8[>..] = [];
    long.append("HTTP/1.1 200 OK\r\nX-Long: ");
    for i in 300 { long.push('a' + (i % 26) as u8); }
    long.append("\r\n\r\n");
    http::hpack_limit(h.enc, 4096);
    http::hpack_limit(fresh, 4096);
    step("A long head", long);
    step("A long head again", long);
    step("A long head again", long);
    step("A again", A);
    step("A again", A);
    step("A again", A);
    // Heads that differ in their length alone, taken in turn: each is kept
    // until one more than are kept pushes out the oldest, and a new entry in
    // the table drops them all.
    let kept = http::H2_KEPT_OLDER + 1;
    for round in 2 {
        for i in kept { step("C, in turn", C(i)); }
    }
    step("C, one more", C(kept));
    step("C, the first, pushed out", C(0));
    step("C, the second, pushed out by the first", C(1));
    step("C, the fourth", C(3));
    var X: u8[>..] = [];
    format(X, "HTTP/1.1 200 OK\r\nX-New: 1\r\nContent-Length: 0\r\n", check::COMMON, "\r\n");
    step("X, a new entry", X);
    step("C, the fourth", C(3));
    step("C, the fourth again", C(3));

    // A new connection whose table changes between the heads it keeps, as
    // Date's value does once a second: each change drops the kept heads, and
    // the next starts the run again, which stays the size of what is kept.
    spill.free_slice(h.older);
    http::hpack_free(h.enc);
    http::hpack_free(h.dec);
    http::hpack_free(fresh);
    http::hpack_free(dec);
    h = http::h2_conn(cfg, 0);
    fresh = http::hpack_table();
    dec = http::hpack_table();
    for round in 6 {
        var Y: u8[>..] = [];
        format(Y, "HTTP/1.1 200 OK\r\nX-New: ", round + 2, "\r\nContent-Length: 0\r\n", check::COMMON, "\r\n");
        step("Y, a new entry", Y);
        for i in 3 { step("C, in turn", C(i)); }
    }
    print("older heads: ", h.older_count, " kept, a run of ", h.older.len / http::H2_OLDER_HEAD_SLOT, " slots");
}

// A head of a body of 100 + i bytes.
fn C(i: i64) -> u8[>..] {
    var t: u8[>..] = [];
    format(t, "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: ", 100 + i, "\r\n", check::COMMON,
           "\r\nbody");
    return t;
}
