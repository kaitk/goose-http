// The slots of the keys that messages go to (later_draw): those of
// connections, of the worker, of h2's streams, and of HTTP/3's never meet,
// for any max_conns, each HTTP/3 stream draws its own slot's numbers, and
// HTTP/3 takes none of h2's slots unless a listener serves it.
import std;
import http from "../../";
import tls from "github.com/kaitk/goose-tls@b55ecfd414ff4fc7a75abab62f3ddce43b6ab232";
import http.tls;
import http.h3;

// The number of key, below its slot.
fn number(key: u64) -> u64 { key & ~http::SLOT_BITS }

// The slots open_waiting gives each kind of key with max_conns, and what
// HTTP/3's first two and its last draw.
fn slots(max_conns: i64, h3: bool = true) {
    let cfg = http::Config { max_conns: max_conns, mail_slots: 2, max_waiting: 1, h3: h3, .. };
    let b, e = http::open_waiting(cfg, 0);
    assert(e.code == 0);
    print("max_conns ", max_conns, if h3 { " with HTTP/3" } else { "" }, ": h2 streams from ", http::h2_first, " on ",
          http::h2_live_keys(cfg), " slots, HTTP/3's from ", http::h3_first, " on ", http::h3_keys);
    assert(http::h2_first + http::h2_live_keys(cfg) <= http::h3_first && http::h3_first + (if h3 { http::h3_keys } else { 0 }) <= 1 << 20);
    if h3 {
        let first = http::later_draw(http::h3_first);
        let again = http::later_draw(http::h3_first);
        let other = http::later_draw(http::h3_first + 1);
        let last = http::later_draw(http::h3_first + http::h3_keys - 1);
        assert(http::h3_key_index(first) == 0 && number(again) == number(first) + 1 && http::h3_key_index(other) == 1);
        assert(http::h3_key_index(last) == http::h3_keys - 1 && http::h3_key_index(http::later_base(http::h3_first - 1)) == -1);
    }
    http::mail_close(b);
}

fn main() {
    for n in [4, 1024, 100000, (1 << 20) - 1000] { slots(n); }
    slots(1024, false);
}
