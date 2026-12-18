// serve_cached after a change on the disk: a request in the loop's next pass
// after a file is edited in place, replaced by a rename, or deleted, and
// after its copy or its directory changes, answers as the disk is then. On
// Linux the worker's inotify watch, which the loop reads once a pass, in
// place of a stat a request, is what sees each change; the answers are the
// same everywhere. Writes files and a directory into the
// working directory, and deletes them. On Linux it fails where the watch
// turned itself off, as from a filesystem it doesn't watch such as WSL's
// /mnt/c: run it from a local one.
import std;
import http from "../../";
import check from "../";

// The worker's watch, in shim/net.c: -1 once it's off.
extern fn net_file_changes() -> i64;

// Prints the status and the body serve_cached answers GET name with, in a
// pass of its own: file_pass is what a loop calls after each wait.
fn get(label: const u8[:], name: const u8[:], fields: const u8[:]) {
    http::file_pass();
    var rb: u8[>..] = [];
    let req = check::request("GET", fields, rb);
    var out: u8[>..] = [];
    var keep = true;
    var st = http::Stream { .. };
    var body = http::FileBody { .. };
    let reply = http::Reply { buf: out, common: check::COMMON, keep_alive: keep, minor: 1, head: false, stream: st };
    let status = http::serve_cached(req, reply, name, "text/plain", 1 << 20, body);
    if status != 200 {
        print(label, ": ", status);
        return;
    }
    while http::send_file(reply, body) {}
    http::end(reply);
    let at = find(out, "\r\n\r\n");
    assert(at >= 0);
    print(label, ": '", out[at + 4..], "'");
}

fn main() {
    let a = "test_watch_a.tmp";
    let br = str(a, ".br");
    assert(write_file(a, "12345"));
    get("a", a, "");
    get("a, again", a, "");

    // The same length, in place: the same inode. Where nothing watches, a stat sees
    // it only once the modification time has moved on a clock tick.
    if !file_exists("/proc/version") { sleep_ms(50); }
    assert(write_file(a, "abcde"));
    get("a, edited in place", a, "");
    get("a, again", a, "");

    assert(write_file("test_watch.new", "fghij"));
    assert(rename_file("test_watch.new", a));
    get("a, replaced by a rename", a, "");

    assert(delete_file(a));
    get("a, deleted", a, "");
    assert(write_file(a, "klmno"));
    get("a, made again", a, "");

    // Its copy, edited, then deleted.
    assert(write_file(br, "b1"));
    assert(write_file("test_watch.new", "pqrst"));
    assert(rename_file("test_watch.new", a));
    get("a as br", a, "Accept-Encoding: br\r\n");
    get("a as br, again", a, "Accept-Encoding: br\r\n");
    // The same length in place again, so the same tick.
    if !file_exists("/proc/version") { sleep_ms(50); }
    assert(write_file(br, "b2"));
    get("a as br, the br edited", a, "Accept-Encoding: br\r\n");
    assert(delete_file(br));
    get("a as br, the br deleted", a, "Accept-Encoding: br\r\n");

    // A directory on the way, replaced by a rename.
    let d = "test_watch_dir";
    let old = "test_watch_old";
    let f = str(d, "/f.tmp");
    assert(make_dir(d));
    assert(write_file(f, "one"));
    get("d/f", f, "");
    get("d/f, again", f, "");
    assert(rename_file(d, old));
    get("d/f, its directory moved away", f, "");
    assert(make_dir(d));
    assert(write_file(f, "two"));
    get("d/f, in a new directory", f, "");

    for n in [a, f, str(old, "/f.tmp")] { assert(delete_file(n)); }
    for n in [d, old] { assert(delete_dir(n)); }

    // Last, since it reads the changes serve_cached would have.
    if file_exists("/proc/version") && net_file_changes() < 0 {
        abort("the inotify watch is off: run the tests from a local filesystem");
    }
}
