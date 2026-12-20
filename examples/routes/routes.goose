// Routes with parameters, a JSON response, a request body, and a graceful
// stop on Ctrl+C. The router answers 404, or 405 with Allow, for the rest.
//
//   curl localhost:8080/users/42
//   curl -d 'hi' localhost:8080/echo
import std;
import json;
import http from "../../";

thread_fn worker(cfg: http::Config) {
    let e = http::serve(cfg) { req, body, out =>
        var r = http::router(req);
        if r.on("GET", "/") {
            out.respond(200, "text/plain", "Hello, World!");
        } else if r.on("GET", "/users/:id") {
            let id = r.param("id");
            out.respond_json(200) { b =>
                b.push('{');
                json::format_key(b, "id");
                http::json_string(b, id);
                b.push('}');
            };
        } else if r.on("POST", "/echo") {
            // A body that fits in the read buffer with its head comes whole;
            // a longer one is empty here (http::serve with state reads it in
            // pieces).
            out.respond(200, "application/octet-stream", body);
        } else {
            r.otherwise(out);
        }
    };
    guard e.code != 0 else { return; }
    http::report(e);
    exit(1);
}

fn main() {
    http::exit_on_error(http::stop_on_signals());
    let cfg = http::Config { port: 8080, .. };
    print("listening on port ", cfg.port);
    http::run(cfg, worker);
}
