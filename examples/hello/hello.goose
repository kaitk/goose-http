// The smallest server: one route, one worker per core.
import http from "../../";

thread_fn worker(cfg: http::Config) {
    let e = http::serve(cfg) { req, body, out =>
        if http::path_of(req.target) == "/" {
            out.respond(200, "text/plain", "Hello, World!");
        } else {
            out.respond(404, "text/plain", "");
        }
    };
    http::report(e);
}

fn main() {
    let cfg = http::Config { port: 8080, .. };
    http::run(cfg, worker);
}
