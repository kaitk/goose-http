// serve_cached: a file read once into the worker's cache and sent from it,
// read again when it's replaced, a copy chosen by Accept-Encoding, and files
// served from the disk past the budget, past FILE_CACHED_MAX, or past
// FILE_PIECE where the loop sends files itself. Writes files into the
// working directory, and deletes them.
import std;
import http from "../../";
import check from "../";

// Prints the body serve_cached answers GET name with, with fields and a
// cache of budget bytes, and whether it came from the disk. With direct, a
// loop that sends files itself, it prints only that. Each in a pass of its
// own: file_pass is what a loop calls after each wait.
fn get(label: const u8[:], name: const u8[:], fields: const u8[:], budget: i64, direct: bool = false) {
    http::file_pass();
    var rb: u8[>..] = [];
    let req = check::request("GET", fields, rb);
    var out: u8[>..] = [];
    var keep = true;
    var st = http::Stream { direct: direct, .. };
    var body = http::FileBody { .. };
    let reply = http::Reply { buf: out, common: check::COMMON, keep_alive: keep, minor: 1, head: false, stream: st };
    assert(http::serve_cached(req, reply, name, "text/plain", budget, body) == 200);
    let disk = body.fd >= 0;
    if direct {
        print(label, ": from the disk: ", disk);
        http::close_body(body);
        return;
    }
    while http::send_file(reply, body) {}
    http::end(reply);
    let at = find(out, "\r\n\r\n");
    assert(at >= 0);
    let rest = out[at + 4..];
    if rest.len > 16 { print(label, ": ", rest.len, " bytes, from the disk: ", disk); }
    else { print(label, ": '", rest, "', from the disk: ", disk); }
}

fn main() {
    let a = "test_cache_a.tmp";
    let b = "test_cache_b.tmp";
    let c = "test_cache_c.tmp";
    for n in [a, b, c] { assert(write_file(n, "12345")); }

    // A budget of a's and b's paths and bytes: c doesn't fit.
    let budget = a.len + 5 + b.len + 5;
    get("a, read in", a, "", budget);
    get("b, read in", b, "", budget);
    get("c, past the budget", c, "", budget);
    get("a, from the cache", a, "", budget);
    get("a's bytes 1 to 2", a, "Range: bytes=1-2\r\n", budget);

    // Replaced, as a deploy replaces a file: the same length, a new inode.
    assert(write_file("test_cache.new", "abcde"));
    assert(rename_file("test_cache.new", a));
    get("a, replaced", a, "", budget);
    get("a, again", a, "", budget);

    // A copy as open_precompressed picks it, cached as a file of its own.
    assert(write_file(str(b, ".br"), "br"));
    get("b as br", b, "Accept-Encoding: br\r\n", 1 << 20);
    get("b as br, cached", b, "Accept-Encoding: br\r\n", 1 << 20);
    get("b without", b, "", 1 << 20);

    // One byte past FILE_PIECE, then past FILE_CACHED_MAX.
    var big: u8[>..] = [];
    for i in 65537 { big.push('x'); }
    assert(write_file(c, big));
    get("c, past FILE_PIECE", c, "", 1 << 20);
    get("c, past FILE_PIECE, the loop sending files", c, "", 1 << 20, true);
    for i in 65536 { big.push('x'); }
    assert(write_file(c, big));
    get("c, past FILE_CACHED_MAX", c, "", 1 << 20);

    // A copy found missing isn't looked for again until its original changes.
    get("a, no br beside it", a, "Accept-Encoding: br\r\n", 1 << 20);
    assert(write_file(str(a, ".br"), "br"));
    get("a, its br made later", a, "Accept-Encoding: br\r\n", 1 << 20);
    assert(write_file("test_cache.new", "fghij"));
    assert(rename_file("test_cache.new", a));
    assert(write_file(str(a, ".br"), "br"));
    get("a replaced, with its br", a, "Accept-Encoding: br\r\n", 1 << 20);

    for n in [a, b, c, str(b, ".br"), str(a, ".br")] { assert(delete_file(n)); }
}
