// A second process that calls http::open_listeners on ports a first one holds
// is refused, by TCP and by UDP, though each worker's own sockets have
// SO_REUSEPORT, which lets a process of the same user share a port. The same
// before the first one's workers start and while they serve, with either loop.
// Windows lacks fork.
import std;
import http from "../../";
import check from "../";

extern fn test_fork() -> i64;
extern fn test_exit_of(pid: i64) -> i32;

thread_fn on_ring(cfg: http::Config) {
    http::exit_on_error(http::serve(cfg) { req, body, out => http::respond(out, 200, "text/plain", "one"); });
}

thread_fn on_epoll(cfg: http::Config) {
    http::exit_on_error(http::serve_epoll(cfg) { req, body, out => http::respond(out, 200, "text/plain", "one"); });
}

fn answered(port: i32) -> bool {
    let s, e = http::connect("127.0.0.1", port, 1000);
    guard e.code == 0 else { return false; }
    http::send_all(s, "GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", 5000);
    var buf: u8[4096] = [0; 4096];
    let n = http::recv(s, buf, 10000);
    http::hangup(s);
    return n > 0;
}

// What the second process saw, as its exit status: a bit for each refusal.
fn second(port: i32) -> i32 {
    fn refused(p: i32) -> bool {
        let e = http::open_listeners(http::Config { address: "127.0.0.1", port: p, workers: 2, .. });
        return e.call == "listen" && e.code == http::EADDRINUSE && e.port == p;
    }
    let a, ok = http::address("127.0.0.1");
    // Up once the first process's listeners are, which has no worker yet.
    for i in 1000 {
        let s, e = http::connect("127.0.0.1", port + 1, 1000);
        if e.code == 0 {
            http::hangup(s);
            break;
        }
        sleep_ms(5);
    }
    var seen: i32 = 0;
    if refused(port) { seen += 1; }
    let udp = http::net_prepare(a.ip, port, 1, http::REUSEPORT | http::UDP, 2);
    if udp == -http::EADDRINUSE { seen += 2; }
    for i in 1000 {
        if answered(port) && answered(port + 1) { break; }
        sleep_ms(5);
    }
    if refused(port) { seen += 4; }
    if refused(port + 1) { seen += 8; }
    return seen;
}

fn main() {
    let port = check::ports(2);
    let pid = test_fork();
    if pid == 0 { exit(second(port)); }
    assert(pid > 0);
    let a, ok = http::address("127.0.0.1");
    assert(http::net_prepare(a.ip, port, 1, http::REUSEPORT | http::UDP, 2) == 0);
    let ring = http::Config { address: "127.0.0.1", port: port, workers: 2, .. };
    let epoll = http::Config { address: "127.0.0.1", port: port + 1, workers: 2, .. };
    http::exit_on_error(http::open_listeners(ring));
    http::exit_on_error(http::open_listeners(epoll));
    // Time for the second process to find the ports before a worker does.
    sleep_ms(500);
    var ids: i64[>..] = [];
    for i in 2 { ids.push(thread_spawn(on_ring, ring)); }
    for i in 2 { ids.push(thread_spawn(on_epoll, epoll)); }
    let seen = test_exit_of(pid);
    print("before the workers: TCP refused ", seen & 1 != 0, ", UDP refused ", seen & 2 != 0);
    print("while they serve: serve's port refused ", seen & 4 != 0, ", serve_epoll's ", seen & 8 != 0);
    print("the first still answers: ", answered(port), " ", answered(port + 1));
    http::stop();
    for id in ids { thread_wait(id); }
    http::close_listeners();
}
