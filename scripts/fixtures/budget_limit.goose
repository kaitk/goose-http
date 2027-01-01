// What Config.memory_budget comes to where the process runs, for
// scripts/test-budget-limit.sh: the cgroup's limit, whether a loop that asks for
// no budget has none, and a worker's share as its handler finds it.
import std;
import os;
import http from "../../";

fn main() {
    var given: u8[>..] = [];
    assert(env("PORT", given));
    let port, ok = parse_int(given);
    assert(ok);
    let cfg = http::Config { address: "127.0.0.1", port: port as i32, workers: 1, .. };
    var off = cfg;
    off.memory_budget = -1;
    print("limit ", http::budget_limit(cfg));
    print("without a budget ", http::budget_limit(off), " ", http::resolve_budget(off, 1));
    let w = thread_spawn(worker, cfg);
    for i in 500 {
        let s, e = http::connect("127.0.0.1", cfg.port, 1000);
        if e.code == 0 {
            assert(http::send_all(s, "GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", 1000).code == 0);
            var buf: u8[4096] = [0; 4096];
            let n = http::recv(s, buf, 5000);
            assert(n > 0);
            print("share ", buf[find(buf[..n], "\r\n\r\n") + 4..n]);
            http::hangup(s);
            break;
        }
        sleep_ms(10);
    }
    http::stop();
    thread_wait(w);
}

thread_fn worker(cfg: http::Config) {
    http::exit_on_error(http::serve_epoll(cfg) { req, body, out => http::respond(out, 200, "text/plain", str(http::blocked_share)); });
}
