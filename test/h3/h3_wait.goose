// An HTTP/3 exchange waits as an h2 stream does, on serve, on its emulated
// ring, and on serve_epoll, with a client of its own QUIC (h3client): later,
// woken by another thread's mail, by http::wake at WORKER, or by its limit,
// and again after a WAKE; later_reply beside a wake, with wait_on; a wait
// that answers nothing, 500; Server-Sent Events, with trailers; a body that
// comes meanwhile, held or taken (take_input, hold_input); and wait_socket.
// The answer goes out as the wait ends, not at the loop's next timer. An
// address is STALE once its exchange has answered, been cancelled by its
// client, or lost its connection, also where another exchange waits in the
// stream's slot, and CLOSED comes once. Past Config.max_waiting, and with no
// box, later finds no room. A stop gives a waiting exchange grace_ms.
import std;
import http from "../../";
import check from "../";
import check.h3client;
import tls from "github.com/kaitk/goose-tls@bf2d6f471fd79b9391834226e51a39e3b308cf2d";
import http.tls;
import http.h3;

struct St {
    path: u8[..24]       = "",
    got:  i64            = 0,
    n:    i64            = 0,
    s:    http::Socket   = http::Socket { .. },
    file: http::FileBody = http::FileBody { .. },
}

// What the worker tells main: an exchange that waits, with its address and
// later_reply's, or its own address; and the events its handler got.
struct Waits { to: http::MailAddress, reply: http::MailAddress }
struct Log { text: u8[] }

// WORKER's tags.
let WAKE_LAST = 1;
let SHOW = 2;

let LONG = 20000;
let FILE = "wait.txt";

var log:  u8[..4096] = [];
var last: http::MailAddress;

fn note(st: const St&, what: const u8[:]) { format(log, " ", st.path, " ", what, ";"); }

fn text(out: http::Reply, s: const u8[:]) { http::respond(out, 200, "text/plain", s); }

// Tells main that out's exchange waits, or answers that it can't.
fn tell(out: http::Reply, reply: http::MailAddress) {
    guard out.stream.waiting else {
        http::respond(out, 503, "text/plain", "no room");
        return;
    }
    last = out.stream.later;
    qput(Waits { to: last, reply: reply });
}

fn handle(ev: http::Event, st: St&, out: http::Reply, port: i32) {
    if ev.kind == http::STARTED {
        if http::worker_address().box.slot >= 0 { qput(Waits { to: http::worker_address(), reply: http::worker_address() }); }
        return;
    }
    if ev.kind == http::WORKER {
        if ev.tag == WAKE_LAST { http::wake(last, 9); }
        if ev.tag == SHOW {
            qput(Log { text: log });
            log.clear();
        }
        return;
    }
    if ev.kind == http::CLOSED {
        let to = http::later(out, 1000);
        note(st, str("CLOSED ", ev.status, if out.stream.waiting || to.box.slot >= 0 { ", and waits" } else { "" }));
        http::close_body(st.file);
        return;
    }
    let tag = if ev.tag == http::SOCKET_READY { 0 } else { ev.tag };
    if ev.kind == http::REQUEST { st.path.append(ev.req.target); }
    else if ev.kind == http::WAKE { note(st, str("WAKE ", tag, " '", ev.data, "'")); }
    else if ev.kind == http::REPLY { note(st, str("REPLY ", tag, " '", ev.data, "'")); }
    else if ev.kind == http::TIMEOUT { note(st, "TIMEOUT"); }
    else if ev.kind == http::END { note(st, "END"); }
    let began = ev.kind == http::REQUEST;
    let woken = ev.kind == http::WAKE;
    let p = st.path[..];
    if p == "/wait" {
        if began { tell(out, http::later(out, LONG)); }
        else { text(out, str("woken: ", ev.data)); }
    } else if p == "/short" {
        if began { http::later(out, 100); } else { text(out, "timeout"); }
    } else if p == "/late" {
        if began { tell(out, http::later(out, 400)); } else { text(out, "timeout"); }
    } else if p == "/twice" {
        st.n++;
        if st.n < 3 { tell(out, http::later(out, LONG)); } else { text(out, "woken twice"); }
    } else if p == "/reply" {
        if began { tell(out, http::later_reply(out, LONG)); }
        else if woken {
            http::wait_on(out);
            tell(out, out.stream.later);
        } else { text(out, str("reply: ", ev.data)); }
    } else if p == "/nothing" {
        if began { tell(out, http::later(out, LONG)); }
    } else if p == "/events" {
        // Three events, 20 ms apart, and trailers.
        if began { http::begin(out, 200, -1); }
        if ev.kind == http::MORE { return; }
        http::send(out, str("event ", st.n, "\n"));
        st.n++;
        if st.n < 3 { http::later(out, 20); } else { http::end(out, "X-End: yes\r\n"); }
    } else if p == "/begun" {
        // An open response at rest, until a wake ends it.
        if began {
            http::begin(out, 200, -1);
            http::send(out, "begun, ");
        }
        if woken {
            http::send(out, "ended");
            http::end(out);
        } else { tell(out, http::later(out, LONG)); }
    } else if p == "/hold" || p == "/take" || p == "/pause" || p == "/open" {
        // A body, held for the wait, taken during it, taken up to its first
        // piece, or taken once the response has begun.
        if began {
            if p == "/open" { http::begin(out, 200, -1); }
            http::later(out, LONG);
            if p != "/hold" { http::take_input(out); }
            if p == "/hold" || p == "/open" { tell(out, out.stream.later); }
        }
        if ev.kind == http::BODY {
            st.got += ev.data.len;
            if out.stream.waiting { st.n++; }
            if p == "/pause" && st.n == 1 && out.stream.waiting {
                http::hold_input(out);
                tell(out, out.stream.later);
            }
        }
        if ev.kind == http::END {
            if out.stream.waiting { tell(out, out.stream.later); }
            else { text(out, str("got ", st.got, ", ", st.n, " pieces while it waited")); }
        }
        if woken && p == "/take" { text(out, str("got ", st.got, ", pieces while it waited ", st.n > 0)); }
    } else if p == "/file" {
        if began { tell(out, http::later(out, LONG)); }
        if woken {
            let f, status = http::open_file(FILE);
            assert(status == 200);
            let req = http::Request { method: "GET", target: "/file", minor: 1, .. };
            http::serve_file(req, out, f, "text/plain", st.file);
        }
        if ev.kind == http::MORE && !http::send_file(out, st.file) { http::end(out); }
    } else if p == "/socket" {
        // Connects to the worker's own TCP port.
        if began {
            let s, e = http::connect_start("127.0.0.1", port);
            assert(e.code == 0);
            st.s = s;
            assert(http::wait_socket(out, s, http::WRITABLE, 5000).code == 0);
        } else {
            http::hangup(st.s);
            text(out, str("ready: ", woken && ev.tag == http::SOCKET_READY));
        }
    }
}

thread_fn worker(cfg: http::Config, ctx: tls::Context, epoll: bool) {
    var server = http::tls_server(ctx);
    var h3 = http::h3_server(St { .. });
    let e = if epoll {
        http::serve_epoll(cfg, St { .. }, server, h3) { ev, st, out => handle(ev, st, out, cfg.port); }
    } else {
        http::serve(cfg, St { .. }, server, h3) { ev, st, out => handle(ev, st, out, cfg.port); }
    };
    http::release(server);
    http::exit_on_error(e);
    if cfg.mail_slots > 0 { qput(Log { text: log }); }
}

fn code(r: i32) -> const u8[:] { if r == http::SENT { "SENT" } else if r == http::STALE { "STALE" } else { "other" } }

// The events the handler got since the last call.
fn events(w: http::MailAddress) -> u8[>..] {
    assert(http::mail_send(w, SHOW, "") == http::SENT);
    let l = qget<Log>();
    var out: u8[>..] = [];
    out.append(l.text);
    return out;
}

// Waits until to takes no more mail.
fn stale(to: http::MailAddress) -> bool {
    for i in 500 {
        if !http::mail_live(to) { return true; }
        sleep_ms(10);
    }
    return false;
}

// Stream id's answer, once it ends.
fn answered(c: h3client::Client&, id: i64) -> u8[>..] {
    h3client::until(c, 5000) { h3client::over(h3client::stream(it, id)) };
    return h3client::answer(c, id);
}

fn waits(ctx: tls::Context, port: i32, w: http::MailAddress) -> h3client::Client {
    var c = h3client::connected(ctx, port, h3client::Hello { .. });
    var id = 0;
    fn ask(path: const u8[:]) -> http::MailAddress {
        id += 4;
        h3client::request(c, id - 4, "GET", path);
        return qget<Waits>().to;
    }

    let a = ask("/wait");
    // Nothing else moves the loop meanwhile but the client's ACKs.
    h3client::take(c, 60);
    let t0 = http::net_clock_ms();
    print("  mail: ", code(http::mail_send(a, 7, "hello")), ", ", answered(c, id - 4), ", at once ",
          http::net_clock_ms() - t0 < 500, ", then ", code(http::mail_send(a, 7, "late")));
    ask("/wait");
    http::mail_send(w, WAKE_LAST, "");
    print("  http::wake: ", answered(c, id - 4));
    let t1 = http::net_clock_ms();
    print("  the limit: ", h3client::get(c, id, "/short"), ", on time ", http::net_clock_ms() - t1 < 600);
    id += 4;
    print("   ", events(w));

    let b = ask("/twice");
    http::mail_send(b, 1, "");
    let b2 = qget<Waits>().to;
    print("  a second wait: the same address ", b2.key == b.key, ", ", code(http::mail_send(b2, 2, "")), ", ", answered(c, id - 4));
    id += 4;
    h3client::request(c, id - 4, "GET", "/reply");
    let r = qget<Waits>();
    http::mail_send(r.to, 3, "wake");
    qget<Waits>();
    print("  later_reply: ", code(http::mail_send(r.reply, 4, "job")), ", ", answered(c, id - 4), ", then ",
          code(http::mail_send(r.reply, 4, "late")));
    http::mail_send(ask("/nothing"), 5, "");
    print("  a WAKE that answers nothing: ", answered(c, id - 4));
    print("   ", events(w));

    print("  events: ", h3client::get(c, id, "/events"));
    id += 4;
    let o = ask("/begun");
    h3client::until(c, 5000) { h3client::stream(it, id - 4).bytes.len > 20 };
    print("  an open response: ", h3client::answer(c, id - 4));
    http::mail_send(o, 6, "");
    print("    ", answered(c, id - 4));
    http::mail_send(ask("/file"), 6, "");
    print("  a file: ", answered(c, id - 4));
    print("  a socket: ", h3client::get(c, id, "/socket"));
    id += 4;
    events(w);

    // 30,000 bytes, past what's gathered before REQUEST.
    for path in ["/hold", "/take", "/pause"] {
        h3client::request(c, id, "POST", path, false);
        h3client::body(c, id, 'b', 20000, false);
        // /take tells its address at END, the others once they wait.
        var to = http::MailAddress { .. };
        if path != "/take" { to = qget<Waits>().to; }
        h3client::body(c, id, 'b', 10000, true);
        if path == "/take" { to = qget<Waits>().to; }
        h3client::take(c, 100);
        http::mail_send(to, 8, "");
        print("  ", path, ": ", answered(c, id), ";", events(w));
        id += 4;
    }
    h3client::request(c, id, "POST", "/take", false);
    h3client::body(c, id, 'b', 45000, false);
    print("  /take past max_body: ", answered(c, id), ";", events(w));
    id += 4;
    h3client::request(c, id, "POST", "/open", false);
    h3client::body(c, id, 'b', 45000, false);
    qget<Waits>();
    print("  /open past max_body: ", answered(c, id), ";", events(w));
    id += 4;

    let old = ask("/wait");
    h3client::cancel(c, id - 4);
    print("  cancelled: STALE ", stale(old), ", ", code(http::mail_send(old, 1, "old")), ";", events(w));
    answered(c, id - 4);
    // The stream closes in the worker's turn on the client's ACK, before the
    // next request only if that comes in a later one.
    h3client::until(c, 100) { false };
    let new = ask("/wait");
    print("  the next in its slot ", http::later_slot(old.key) == http::later_slot(new.key), ": the old address ",
          code(http::mail_send(old, 1, "old")), ", its own ", code(http::mail_send(new, 1, "new")), ", ", answered(c, id - 4));
    events(w);

    var d = h3client::connected(ctx, port, h3client::Hello { .. });
    h3client::request(d, 0, "GET", "/wait");
    let gone = qget<Waits>().to;
    h3client::leave(d);
    print("  a client that closes: STALE ", stale(gone), ";", events(w));
    h3client::close(d);

    let room = [ask("/wait"), ask("/wait"), ask("/wait")];
    print("  past max_waiting: ", h3client::get(c, id, "/wait"));
    for to, i in room {
        http::mail_send(to, 1, str(i));
        print("    ", answered(c, id - 12 + 4 * i));
    }
    events(w);
    return c;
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
    let ctx, made = tls::server(chain, key, ["h3", "http/1.1"]);
    assert(made);
    var lines: u8[>..] = [];
    for i in 500 { lines.append("a line\n"); }
    assert(write_file(FILE, lines));

    let port = check::ports(4);
    let names = ["serve", "serve, emulated", "serve_epoll", "serve_epoll, with no box"];
    var threads: i64[>..]              = [];
    var cs:      h3client::Client[>..] = [];
    for name, i in names {
        let boxed = i < 3;
        let cfg = http::Config { address: "127.0.0.1", port: port + i as i32, workers: 1, tls: true, h3: true, max_body: 40000,
                                 mail_slots: if boxed { 16 } else { 0 }, max_waiting: 3, grace_ms: 1500, emulate_ring: i == 1, .. };
        http::exit_on_error(http::open_listeners(cfg));
        threads.push(thread_spawn(worker, cfg, ctx, i >= 2));
        print(name);
        if boxed {
            cs.push(waits(ctx, cfg.port, qget<Waits>().to));
        } else {
            var c = h3client::connected(ctx, cfg.port, h3client::Hello { .. });
            print("  ", h3client::get(c, 0, "/wait"));
            cs.push(c);
        }
    }

    print("a stop, with a wait of 400 ms and a long one");
    for i in 3 {
        h3client::request(cs[i], 400, "GET", "/wait");
        qget<Waits>();
        h3client::request(cs[i], 404, "GET", "/late");
        qget<Waits>();
    }
    http::stop();
    for i in 3 {
        print("  ", answered(cs[i], 404), ", then open ", !cs[i].closed);
    }
    for i in 3 {
        h3client::until(cs[i], 5000) { it.closed };
        print("  closed by the application ", cs[i].closed_app, " with ", cs[i].code, ", the long one", h3client::answer(cs[i], 400));
    }
    for t in threads { thread_wait(t); }
    for i in 3 { print("  the handler:", qget<Log>().text); }
    for &c in cs { h3client::close(c); }
    tls::free(ctx);
}
