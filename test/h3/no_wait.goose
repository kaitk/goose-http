// An HTTP/3 exchange can't wait yet: later and later_reply refuse in the
// call, with the exchange not waiting and an address that takes no message,
// and no TIMEOUT follows. A handler that answers nothing then gets 500, as
// over HTTP/1.1 and h2, with CLOSED first, as any refusal of an h3 stream.
import std;
import http from "../../";
import tls from "github.com/kaitk/goose-tls@b55ecfd414ff4fc7a75abab62f3ddce43b6ab232";
import http.qpack;
import http.tls;
import http.h3;

var q = http::H3ServerOf<bool> { ctx: tls::Context { .. }, .. };

fn main() {
    let ci = http::h3conns.alloc_index(http::H3Conn { live: true, .. });
    let cfg = http::Config { .. };
    let fresh = false;
    var got: u8[>..] = [];
    fn on(ev: http::Event, out: http::Reply) {
        format(got, "\n  kind ", ev.kind);
        guard ev.kind == http::REQUEST else { return; }
        let to = http::later(out, 1000);
        format(got, ": later waits ", out.stream.waiting, ", a send to it STALE ", http::mail_send(to, 0, "") == http::STALE);
        let reply = http::later_reply(out, 1000);
        format(got, "; later_reply waits ", out.stream.waiting, ", a send to it STALE ",
               http::mail_send(reply, 0, "") == http::STALE);
    }
    var fb: u8[>..] = [];
    http::qpack_begin(fb);
    for f in [[":method", "GET"], [":scheme", "https"], [":path", "/"], [":authority", "x"]] {
        http::qpack_encode(fb, f[0], f[1]);
    }
    var bytes: u8[>..] = [];
    http::qv_put(bytes, 0x01);
    http::qv_put(bytes, fb.len);
    bytes.append(fb);
    var f: u8[>..] = [];
    http::qv_put(f, 0x0f);
    http::qv_put(f, 0);
    http::qv_put(f, 0);
    http::qv_put(f, bytes.len);
    f.append(bytes);
    http::h3_frames(ci, 2, f, 0);
    http::h3_serve_conn(q, ci, cfg, fresh, "", 0) { ev, st, out => on(ev, out); };
    let k = http::strm_find(http::h3conns[ci], 0);
    assert(k == 0 && q.ex[k].x.answered && http::h3conns[ci].state == http::H3_OPEN);
    print("a GET whose handler waits:", got, "\n  answered: ", q.ex[k].x.answered);
    http::h3_kill(q, ci) { ev, st, out => on(ev, out); };
}
