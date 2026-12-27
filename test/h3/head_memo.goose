// h3_head_block's memo of the heads it encoded lately: heads taken in turn
// each take their own section, as many as the memo holds, until a head
// past them pushes out the oldest, which is then encoded again; a head
// too long to keep is always encoded, and one not yet whole gets nothing.
import std;
import http from "../../";
import tls from "github.com/kaitk/goose-tls@b55ecfd414ff4fc7a75abab62f3ddce43b6ab232";
import http.qpack;
import http.tls;
import http.h3;
import check from "../";

// Each head's first section, end to end, and where each ends: heads are
// first encoded in order.
var firsts: u8[>..]  = [];
var ends:   i64[>..] = [];

fn head(i: i64) -> u8[>..] {
    var t: u8[>..] = [];
    format(t, "HTTP/1.1 200 OK\r\n", check::COMMON, "Content-Type: text/plain\r\nContent-Length: ", i,
           "\r\nETag: \"", i * 7919, "\"\r\n\r\nbody");
    return t;
}

// Encodes head i, checks that its section is its first, and returns
// whether it took a kept one.
fn step(i: i64) -> bool {
    var t = head(i);
    var fb: u8[>..] = [];
    let size = http::h3_head_block(fb, t);
    assert(size == t.len - 4);
    var scratch: u8[>..] = [];
    var length:  u8[>..] = [];
    assert(http::qpack_decode(fb, scratch) { n, v =>
        if n == "content-length" { length.append(v); }
    });
    var want: u8[>..] = [];
    format(want, i);
    check::same(length, want);
    if i == ends.len {
        firsts.append(fb);
        ends.push(firsts.len);
    }
    let from = if i > 0 { ends[i - 1] } else { 0 };
    check::same(fb, firsts[from..ends[i]]);
    // h3_head_block lowercases the names in a head it encodes.
    return t == head(i);
}

fn turn(label: const u8[:], from: i64, to: i64) {
    var kept = 0;
    var encoded = 0;
    for i in from..to {
        if step(i) { kept++; } else { encoded++; }
    }
    print(label, ": ", kept, " kept, ", encoded, " encoded");
}

fn main() {
    turn("20 heads, first", 0, 20);
    turn("the 20 again", 0, 20);
    turn("the 20 again", 0, 20);
    turn("12 more, filling the memo", 20, 32);
    turn("the 32 again", 0, 32);
    turn("one more, past the memo", 32, 33);
    turn("the first, pushed out by it", 0, 1);
    turn("the second, pushed out by the first", 1, 2);
    turn("the fourth, still kept", 3, 4);
    var long: u8[>..] = [];
    long.append("HTTP/1.1 200 OK\r\nX-Long: ");
    for i in 600 { long.push('a' + (i % 26) as u8); }
    long.append("\r\n\r\n");
    for i in 2 {
        var t: u8[>..] = [];
        t.append(long);
        var fb: u8[>..] = [];
        assert(http::h3_head_block(fb, t) == long.len);
        print("a head too long to keep: ", if t == long { "kept" } else { "encoded" });
    }
    var fb: u8[>..] = [];
    var part = head(5);
    print("a head not yet whole: ", http::h3_head_block(fb, part[..40]), ", ", fb.len, " bytes");
    turn("the fourth again", 3, 4);
}
