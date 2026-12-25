// Messages of very different sizes in one box, whose slots are far larger than
// most: each comes whole, with its own length, an empty one and one as long as
// a slot too, in one take or in several, and one sent while a take runs.
import std;
import mail from "../../";

let SLOT: i32 = 1 << 20;

fn filled(n: i64, with: u8) -> u8[>..] {
    var b: u8[>..] = [];
    b.resize(n, with);
    return b;
}

fn main() {
    let b, err = http::mail_open_code(8, SLOT);
    assert(err == 0);
    let to = http::address(b, 7);
    let sizes = [3, 0, 100000, 1, SLOT as i64, 5];
    for n, i in sizes { assert(http::mail_send(to, i as! i32, filled(n, 'a' + i as! u8)) == http::SENT); }
    assert(http::mail_send(to, 0, filled(SLOT as i64 + 1, 'x')) == http::TOO_LONG);
    var seen = 0;
    let took = http::mail_take(b) { key, tag, bytes =>
        if seen < sizes.len {
            assert(key == 7 && tag == seen && bytes.len == sizes[seen]);
            for c in bytes { assert(c == 'a' + seen as! u8); }
            // Longer than any before it but one, and taken by the same call.
            if seen == 0 { assert(http::mail_send(to, 99, filled(200000, 'z')) == http::SENT); }
        } else {
            assert(tag == 99 && bytes.len == 200000 && bytes[199999] == 'z');
        }
        seen++;
    };
    print("took ", took, " of ", sizes.len + 1);
    assert(http::mail_take(b) { key, tag, bytes => assert(false); } == 0);
    assert(http::mail_send(to, 1, "later") == http::SENT);
    http::mail_take(b) { key, tag, bytes => print("then ", bytes); };
    http::mail_close(b);
}
