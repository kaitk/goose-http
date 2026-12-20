// A handler block can't return out of http::serve_epoll, which would end its worker.
// error: handler_must_not_return_out_of_serve
import http from "../../";

thread_fn worker(cfg: http::Config) {
    http::serve_epoll(cfg) { req, body, out =>
        if req.target == "/bad" { return; }
        http::respond(out, 200, "text/plain", "ok");
    };
}

fn main() { http::run(http::Config { .. }, worker); }
