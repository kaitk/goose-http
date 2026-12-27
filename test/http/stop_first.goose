// A stop is final: serve and serve_epoll started after one return at once
// with the Error a stop gives, code 0. They call no handler, STARTED's
// included, and never listen: the port they're given is taken, which would
// fail the listen. http::run then returns too.
import std;
import http from "../../";
import check from "../";

fn handle(ev: http::Event, out: http::Reply) {
    print("called for ", ev.kind);
    http::respond(out, 200, "text/plain", "");
}

fn told(name: const u8[:], e: http::Error, since: i64) {
    print(name, ": code ", e.code, ", at once: ", http::net_clock_ms() - since < 500);
}

thread_fn on_ring(cfg: http::Config) {
    let t = http::net_clock_ms();
    told("serve", http::serve(cfg, false) { ev, st, out => handle(ev, out); }, t);
}

thread_fn on_epoll(cfg: http::Config) {
    let t = http::net_clock_ms();
    told("serve_epoll", http::serve_epoll(cfg, false) { ev, st, out => handle(ev, out); }, t);
}

fn main() {
    let a, ok = http::address("127.0.0.1");
    assert(ok);
    let port = check::ports(1);
    let fd = http::net_listen(a.ip, port, 1, 0);
    assert(fd >= 0);
    let cfg = http::Config { address: "127.0.0.1", port: port, workers: 1, mail_slots: 2, max_waiting: 1, .. };
    http::stop();
    http::run(cfg, on_ring);
    http::run(cfg, on_epoll);
    http::net_close(fd);
}
