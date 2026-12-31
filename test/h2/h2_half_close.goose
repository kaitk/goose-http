// An h2c client that shuts its side after its request, and reads slowly, gets
// the whole response on every loop, though the socket holds only part of it,
// whether the rest is past max_queued or not.
// Windows lacks serve_epoll.
import std;
import http from "../../";
import check from "../";
import http.hpack;
import http.h2frame;

let SIZE = 12000000;
let QUEUED: i64[2] = [262144, 16000000];

fn handle(ev: http::Event, out: http::Reply) {
    guard ev.kind == http::REQUEST else { return; }
    var body: u8[>..] = [];
    body.resize(SIZE, 'h');
    http::respond(out, 200, "text/plain", body);
}

thread_fn worker(cfg: http::Config, kind: i64) {
    var own = cfg;
    own.emulate_ring = kind == 2;
    let e = if kind == 0 { http::serve_epoll(own, false) { ev, st, out => handle(ev, out); } }
            else { http::serve(own, false) { ev, st, out => handle(ev, out); } };
    http::exit_on_error(e);
}

// The bytes of DATA in the server's frames, and whether the stream ended.
fn data_of(all: const u8[:]) -> i64, bool {
    var at = 0;
    var data = 0;
    var ended = false;
    while at + 9 <= all.len {
        let n = (all[at] as i64) << 16 | (all[at + 1] as i64) << 8 | all[at + 2];
        guard at + 9 + n <= all.len else { break; }
        if all[at + 3] == http::H2_DATA {
            data += n;
            if all[at + 4] & http::H2_END_STREAM != 0 { ended = true; }
        }
        at += 9 + n;
    }
    return data, ended;
}

fn main() {
    let names = ["serve_epoll", "serve", "serve, emulated"];
    let kinds = check::loops();
    let port = check::ports(2 * kinds.len as i32);
    for kind, k in kinds {
        for queued, q in QUEUED {
            thread_spawn(worker, http::Config { address: "127.0.0.1", port: port + 2 * k as i32 + q as i32, workers: 1, h2c: true, max_queued: queued, .. }, kind);
        }
    }
    sleep_ms(300);
    for kind, k in kinds {
        for queued, q in QUEUED {
            let s, e = http::connect("127.0.0.1", port + 2 * k as i32 + q as i32, 1000);
            assert(e.code == 0);
            var out: u8[>..] = [];
            out.append(http::H2_PREFACE);
            http::h2_write_settings(out, http::H2Settings { initial_window_size: http::H2_MAX_WINDOW, .. });
            http::h2_write_window_update(out, 0, http::H2_MAX_WINDOW - http::H2_INITIAL_WINDOW);
            var enc = http::hpack_table();
            var fb: u8[>..] = [];
            http::hpack_encode(enc, fb, ":method", "GET");
            http::hpack_encode(enc, fb, ":scheme", "http");
            http::hpack_encode(enc, fb, ":path", "/");
            http::hpack_encode(enc, fb, ":authority", "x");
            http::h2_write_headers(out, 1, fb, true);
            assert(http::send_all(s, out, 1000).code == 0);
            sleep_ms(200);
            http::net_shutdown(s.fd, http::SHUT_WR);
            var all: u8[>..]   = [];
            var buf: u8[65536] = [0; 65536];
            loop {
                let n = http::recv(s, buf, 3000);
                guard n > 0 else { break; }
                all.append(buf[..n]);
                sleep_ms(2);
            }
            http::hangup(s);
            let data, ended = data_of(all);
            print(names[kind], ", max_queued ", queued, ": ", data, " bytes of ", SIZE, ", ended ", ended);
        }
    }
    exit(0);
}
