// A request's body decoded by its Content-Encoding (decoded_body): as it is,
// or from gzip, within the limit on both lengths, and what is refused.
import std;
import http from "../../";
import compress from "github.com/kaitk/goose-compress@v0.1.8";
import http.compression;
import check from "../";

// decoded_body's status for a request with the field lines fields, its data
// checked against want when that is 200, and out's bytes from before kept.
fn decode(fields: const u8[:], body: const u8[:], limit: i64, want: const u8[:] = "") -> i32 {
    var b: u8[>..] = [];
    let r = check::request("POST", fields, b);
    var out: u8[>..] = [];
    out.append("kept");
    let data, status = http::decoded_body(r, body, out, limit);
    assert(data == (if status == 200 { want } else { "" }));
    assert(out[..4] == "kept" && (status == 200 || out.len == 4));
    return status;
}

fn main() {
    var text: u8[>..] = [];
    while text.len < 100000 { text.append("{\"id\":1,\"name\":\"Alpha Widget\"},"); }
    var gz: u8[>..] = [];
    compress::compress(text, gz);
    let gzip = "Content-Encoding: gzip\r\n";

    for f in ["", "Content-Encoding: identity\r\n"] {
        assert(decode(f, text, text.len, text) == 200);
        assert(decode(f, text, text.len - 1) == 413);
        assert(decode(f, "", 0) == 200);
    }
    print("no coding: the body itself, 413 past the limit");

    for f in [gzip, "content-encoding: GZIP\r\n", "Content-Encoding: x-gzip\r\n",
              "Content-Encoding: identity\r\nContent-Encoding: gzip\r\n"] {
        assert(decode(f, gz, text.len, text) == 200);
    }
    assert(decode(gzip, gz, text.len - 1) == 413);
    print("gzip: decoded, 413 when the content is a byte past the limit");

    // The compressed length counts too, though it decodes to nothing: a run of
    // empty members.
    var none: u8[>..] = [];
    for _ in 100 { compress::compress("", none); }
    assert(decode(gzip, none, none.len) == 200);
    assert(decode(gzip, none, none.len - 1) == 413);
    print("gzip: 413 when the body itself is past the limit");

    var bad: u8[>..] = [];
    bad.append(gz);
    bad[bad.len - 5] ^= 1;
    assert(decode(gzip, bad, text.len) == 400);
    for n in [0, 1, 10, gz.len / 2, gz.len - 1] { assert(decode(gzip, gz[..n], text.len) == 400); }
    assert(decode(gzip, text, text.len) == 400);
    print("damaged, cut short, or not gzip: 400");

    for f in ["Content-Encoding: br\r\n", "Content-Encoding: zstd\r\n", "Content-Encoding: deflate\r\n",
              "Content-Encoding: gzip, gzip\r\n", "Content-Encoding: gzip\r\nContent-Encoding: gzip\r\n",
              "Content-Encoding: gzip\r\nContent-Encoding: br\r\n", "Content-Encoding: \r\n"] {
        assert(decode(f, gz, text.len) == 415);
    }
    print("another coding, or two: 415");
}
