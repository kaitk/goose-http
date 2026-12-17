// serve_cached in two workers, which share one copy of each version of a
// file: one that still holds a version the other has replaced moves to the
// new one at its next request. On Linux the workers share one inotify
// instance, and the second to ask after a change finds the change that the
// first read from it. Writes a file into the working directory, and deletes
// it.
import std;
import http from "../../";
import check from "../";

let NAME = "test_cache_threads.tmp";

// A request for worker a or b to serve, or to return at 0; and its answer.
struct GoA { n: i64 }
struct GoB { n: i64 }
struct Served { n: i64 }

// Prints the body serve_cached answers GET NAME with, and whether it came
// from the disk.
fn get(worker: const u8[:]) {
    http::file_pass();
    var rb: u8[>..] = [];
    let req = check::request("GET", "", rb);
    var out: u8[>..] = [];
    var keep = true;
    var st = http::Stream { .. };
    var body = http::FileBody { .. };
    let reply = http::Reply { buf: out, common: check::COMMON, keep_alive: keep, minor: 1, head: false, stream: st };
    assert(http::serve_cached(req, reply, NAME, "text/plain", 1 << 20, body) == 200);
    let disk = body.fd >= 0;
    while http::send_file(reply, body) {}
    http::end(reply);
    let at = find(out, "\r\n\r\n");
    assert(at >= 0);
    print(worker, ": '", out[at + 4..], "', from the disk: ", disk);
}

thread_fn worker_a(n: i64) {
    while qget<GoA>().n > 0 {
        get("a");
        qput(Served { n: 1 });
    }
}

thread_fn worker_b(n: i64) {
    while qget<GoB>().n > 0 {
        get("b");
        qput(Served { n: 1 });
    }
}

fn a() {
    qput(GoA { n: 1 });
    qget<Served>();
}

fn b() {
    qput(GoB { n: 1 });
    qget<Served>();
}

// Replaces NAME, as a deploy does: the same length, a new inode.
fn replace(bytes: const u8[:]) {
    assert(write_file("test_cache_threads.new", bytes));
    assert(rename_file("test_cache_threads.new", NAME));
    print("replaced with '", bytes, "'");
}

fn main() {
    assert(write_file(NAME, "12345"));
    let ta = thread_spawn(worker_a, 0);
    let tb = thread_spawn(worker_b, 0);
    a();
    b();
    replace("abcde");
    b();
    a();
    a();
    replace("vwxyz");
    a();
    b();
    b();
    qput(GoA { n: 0 });
    qput(GoB { n: 0 });
    thread_wait(ta);
    thread_wait(tb);
    assert(delete_file(NAME));
}
