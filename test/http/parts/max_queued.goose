// Config.max_queued below 1 would leave a connection of serve blocked with
// nothing queued, and so stopped after its first answer: serve refuses it
// before it opens a listener. serve_epoll doesn't use it.
namespace max_queued;

import std;
import http from "../../../";

thread_fn run() {
    for most in [-1, 0] {
        let cfg = http::Config { address: "127.0.0.1", port: 1, workers: 1, max_queued: most, .. };
        let e = http::serve(cfg) { req, body, out => http::respond(out, 200, "text/plain", "x"); };
        print("serve, ", most, ": ", e.call, " ", e.code == http::EINVAL);
    }
}
