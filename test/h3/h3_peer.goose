// http::peer and http::client over HTTP/3, on serve and serve_epoll. Two
// clients at once, from two ports, each name their own port in every path,
// and the handler checks peer against it in every call it gets: REQUEST,
// BODY, END, MORE, WAKE, REPLY, TIMEOUT, and CLOSED, as their requests
// interleave, wait, and end. A connection that takes a closed one's place
// has its own address, and the calls for no request have none. An IPv4
// client is IPv4-mapped on a listener on "0.0.0.0", on "::", and on every
// address, and an IPv6 one itself, on "::" and with ipv6_only. client takes
// a trusted peer's word, and no other's. Reply.fd stays below 0.
import std;
import http from "../../";
import check from "../";
import check.h3client;
import tls from "github.com/kaitk/goose-tls@b55ecfd414ff4fc7a75abab62f3ddce43b6ab232";
import http.tls;
import http.h3;

// The port the exchange's client named, and its path.
struct St { port: i32 = 0, path: u8[..16] = "" }

struct Waits { to: http::MailAddress, reply: http::MailAddress }
struct Seen { calls: i64, wrong: i64, kinds: u8[] }

let SHOW = 1;
let KINDS = ["REQUEST", "BODY", "END", "MORE", "WAKE", "REPLY", "TIMEOUT", "CLOSED"];

var calls: i64     = 0;
var wrong: i64     = 0;
var seen:  bool[8] = [false; 8];

fn note(kind, st: const St&, out: http::Reply) {
    let kinds = [http::REQUEST, http::BODY, http::END, http::MORE, http::WAKE, http::REPLY, http::TIMEOUT, http::CLOSED];
    for k, i in kinds { if k == kind { seen[i] = true; } }
    calls++;
    let want, _ = http::address("127.0.0.1");
    let a, known = http::peer(out);
    if !known || a.port != st.port || a.ip != want.ip || out.fd >= 0 { wrong++; }
}

fn text(out: http::Reply, s: const u8[:]) { http::respond(out, 200, "text/plain", s); }

fn handle(ev: http::Event, st: St&, out: http::Reply) {
    if ev.kind == http::STARTED || ev.kind == http::WORKER {
        let _, known = http::peer(out);
        assert(!known);
        if ev.kind == http::STARTED { qput(Waits { to: http::worker_address(), reply: http::worker_address() }); }
        if ev.kind == http::WORKER && ev.tag == SHOW {
            var kinds: u8[>..] = [];
            for s, i in seen { if s { format(kinds, " ", KINDS[i]); } }
            qput(Seen { calls: calls, wrong: wrong, kinds: kinds[..] });
        }
        return;
    }
    if ev.kind == http::REQUEST {
        // /path/port
        let slash = rfind(ev.req.target, "/");
        let n, ok = parse_int(ev.req.target[slash + 1..]);
        assert(ok);
        st.port = n as i32;
        st.path.append(ev.req.target[..slash]);
        if st.path == "/who" {
            let near, _ = http::network("127.0.0.0/8");
            let far, _ = http::network("10.0.0.0/8");
            let p, known = http::peer(out);
            let trusted, _ = http::client(ev.req, out, [near]);
            let other, _ = http::client(ev.req, out, [far]);
            var s: u8[>..] = [];
            http::format_address(s, p);
            format(s, ", known ", known, ", its port ", p.port == st.port, ", IPv4 ", http::is_ipv4(p), "; client of a trusted peer ");
            http::format_address(s, trusted);
            s.append(", of another ");
            http::format_address(s, other);
            text(out, s);
            return;
        }
    }
    note(ev.kind, st, out);
    if ev.kind == http::CLOSED { return; }
    if st.path == "/wait" {
        // Waits for main twice, for its wake and then for later_reply's.
        if ev.kind == http::REQUEST || ev.kind == http::WAKE {
            let reply = if ev.kind == http::REQUEST { http::later(out, 20000) } else { http::later_reply(out, 20000) };
            assert(out.stream.waiting);
            qput(Waits { to: out.stream.later, reply: reply });
        } else { text(out, "waited"); }
    } else if st.path == "/late" {
        if ev.kind == http::REQUEST { http::later(out, 50); } else { text(out, "late"); }
    } else if st.path == "/up" {
        // A body in pieces, and then a response in pieces, by MORE.
        if ev.kind == http::END { http::begin(out, 200, -1); }
        if ev.kind == http::MORE {
            http::send(out, "more");
            http::end(out);
        }
    }
}

thread_fn worker(cfg: http::Config, ctx: tls::Context, epoll: bool) {
    var server = http::tls_server(ctx);
    var h3 = http::h3_server(St { .. });
    let e = if epoll { http::serve_epoll(cfg, St { .. }, server, h3) { ev, st, out => handle(ev, st, out); } }
            else { http::serve(cfg, St { .. }, server, h3) { ev, st, out => handle(ev, st, out); } };
    http::release(server);
    http::exit_on_error(e);
}

fn path(c: const h3client::Client&, name: const u8[:]) -> u8[>..] {
    var p: u8[>..] = [];
    format(p, name, "/", http::net_port(c.fd));
    return p;
}

fn answered(c: h3client::Client&, id: i64) -> u8[>..] {
    h3client::until(c, 5000) { h3client::over(h3client::stream(it, id)) };
    return h3client::answer(c, id);
}

// Two clients at once, on a worker at w, each request of one beside the
// other's.
fn pair(ctx: tls::Context, port: i32, w: http::MailAddress) {
    var a = h3client::connected(ctx, port, h3client::Hello { .. });
    var b = h3client::connected(ctx, port, h3client::Hello { .. });
    let pa = path(a, "");
    let pb = path(b, "");
    assert(pa != pb);
    for round in 6 {
        let id = 16 * round;
        for i in 2 {
            // Which client goes first changes, and nothing is read between.
            if (i + round) % 2 == 0 {
                h3client::request(a, id, "GET", path(a, "/wait"));
                h3client::request(a, id + 4, "POST", path(a, "/up"), false);
            } else {
                h3client::request(b, id, "GET", path(b, "/wait"));
                h3client::request(b, id + 4, "POST", path(b, "/up"), false);
            }
        }
        let first = qget<Waits>().to;
        let second = qget<Waits>().to;
        for part in 3 {
            h3client::body(a, id + 4, 'a', 9000, part == 2);
            h3client::body(b, id + 4, 'b', 9000, part == 2);
        }
        h3client::request(b, id + 8, "GET", path(b, "/late"));
        h3client::request(a, id + 8, "GET", path(a, "/late"));
        http::mail_send(second, 1, "");
        http::mail_send(first, 1, "");
        let reply = [qget<Waits>().reply, qget<Waits>().reply];
        // One that its client gives up: CLOSED.
        h3client::request(a, id + 12, "GET", path(a, "/wait"));
        h3client::request(b, id + 12, "GET", path(b, "/wait"));
        let left = [qget<Waits>().to, qget<Waits>().to];
        h3client::cancel(a, id + 12);
        h3client::cancel(b, id + 12);
        for r in reply { http::mail_send(r, 1, ""); }
        for i in 3 {
            let want = ["200 waited", "200 more", "200 late"][i];
            assert(answered(a, id + 4 * i) == want && answered(b, id + 4 * i) == want);
        }
        for l in left { while http::mail_live(l) { sleep_ms(1); } }
    }
    // b's connection goes with an exchange waiting, and c takes its place.
    h3client::request(b, 96, "GET", path(b, "/wait"));
    let gone = qget<Waits>().to;
    h3client::leave(b);
    while http::mail_live(gone) { sleep_ms(1); }
    sleep_ms(500);
    var c = h3client::connected(ctx, port, h3client::Hello { .. });
    h3client::request(c, 0, "GET", path(c, "/late"));
    h3client::request(a, 96, "GET", path(a, "/late"));
    assert(answered(c, 0) == "200 late" && answered(a, 96) == "200 late");
    http::mail_send(w, SHOW, "");
    let s = qget<Seen>();
    print("  calls over 100 ", s.calls > 100, ", with a wrong peer ", s.wrong, ", in", s.kinds);
    h3client::leave(a);
    h3client::leave(c);
    h3client::close(a);
    h3client::close(b);
    h3client::close(c);
}

fn who(ctx: tls::Context, port: i32, v6: bool) {
    var c = h3client::connected(ctx, port, h3client::Hello { v6: v6, .. });
    h3client::request(c, 0, "GET", path(c, "/who"), true, "203.0.113.9");
    print("  ", if v6 { "::1" } else { "127.0.0.1" }, ": ", answered(c, 0));
    h3client::leave(c);
    h3client::close(c);
}

fn main() {
    var chain: u8[>..] = [];
    var key:   u8[>..] = [];
    let failed = tls::run() {
        let k = tls::key_generate(tls::P256);
        chain = tls::self_signed(k, ["localhost"], 1);
        key = tls::key_pem(k);
        tls::free(k);
    };
    assert(failed.len == 0);
    let ctx, made = tls::server(chain, key, ["h3"]);
    assert(made);
    let port = check::ports(8);
    let addresses = ["0.0.0.0", "", "::", "::"];
    var threads: i64[>..] = [];
    for i in 8 {
        let at = i % 4;
        let cfg = http::Config { address: addresses[at], ipv6_only: at == 3, port: port + i as i32, workers: 1, tls: true, h3: true,
                                 mail_slots: 16, max_waiting: 16, .. };
        http::exit_on_error(http::open_listeners(cfg));
        threads.push(thread_spawn(worker, cfg, ctx, i >= 4));
        let w = qget<Waits>().to;
        print(if i < 4 { "serve" } else { "serve_epoll" }, " on '", addresses[at], "'", if at == 3 { ", IPv6 only" } else { "" });
        if at == 0 { pair(ctx, cfg.port, w); }
        if at < 3 { who(ctx, cfg.port, false); }
        if at > 0 { who(ctx, cfg.port, true); }
    }
    http::stop();
    for t in threads { thread_wait(t); }
    tls::free(ctx);
}
