// http::ResponseReader on bytes alone: each response read whole, then cut at
// every byte into two pieces, and in pieces of 1, 3, and 64 bytes, which must
// all find the same parts: each framing, interim heads and 101, the
// refusals, when the connection may be reused, a close, and the limits.
import std;
import http from "../../";
import http.response;

// What reading input finds, as text: input arrives in a first piece of
// first bytes (0: all of it), then pieces of step bytes (0: the rest), and
// closed says the connection ends after it.
fn read_all(input: const u8[:], head: bool, closed: bool, first: i64, step: i64) -> u8[>..] {
    var out:  u8[>..] = [];
    var body: u8[>..] = [];
    var held: u8[>..] = [];
    var rr = http::ResponseReader { head_request: head, .. };
    var used = 0;
    var at = 0;
    loop {
        var p = http::read_part(rr, held[used..]);
        used += p.used;
        if p.kind == http::RESPONSE_MORE {
            if at < input.len {
                let want = if at == 0 && first > 0 { first } else if step > 0 { step } else { input.len - at };
                let n = min(want, input.len - at);
                held.append(input[at..at + n]);
                at += n;
                continue;
            }
            guard closed else {
                format(out, "more, used ", used);
                return out;
            }
            p = http::read_closed(rr);
        }
        if p.kind == http::RESPONSE_INTERIM || p.kind == http::RESPONSE_HEAD {
            format(out, if p.kind == http::RESPONSE_HEAD { "head " } else { "interim " }, rr.status, " [");
            var fields = 0;
            var bytes = 0;
            http::each_field(rr) { n, v =>
                fields++;
                bytes += v.len;
                if fields <= 4 && v.len <= 40 { format(out, n, "=", v, ";"); }
            };
            if fields > 4 || bytes > 160 { format(out, " ", fields, " fields, ", bytes, " bytes of values"); }
            out.append("]");
            if p.kind == http::RESPONSE_HEAD { format(out, " length ", rr.length); }
            out.append(", ");
        } else if p.kind == http::RESPONSE_BODY {
            assert(p.data.len > 0);
            body.append(p.data);
        } else if p.kind == http::RESPONSE_END {
            // Bytes that haven't arrived yet are past the response too.
            assert(!rr.keep_alive || used == held.len);
            let keep = rr.keep_alive && used == input.len;
            format(out, "body [", body, "], end", if keep { ", reuse" } else { "" });
            if p.data.len > 0 { format(out, ", trailers [", p.data.len, " bytes]"); }
            format(out, ", used ", used);
            return out;
        } else {
            // After an error, the bytes used before it don't matter.
            format(out, "error: ", rr.error);
            return out;
        }
    }
}

fn response(label: const u8[:], input: const u8[:], head: bool = false, closed: bool = false) {
    let whole = read_all(input, head, closed, 0, 0);
    var differ = 0;
    if input.len <= 2048 {
        for k in 1..input.len {
            if read_all(input, head, closed, k, 0) != whole { differ++; }
        }
    }
    for step in [1, 3, 64] {
        if read_all(input, head, closed, 0, step) != whole { differ++; }
    }
    if differ > 0 { print(label, ": ", whole, " (", differ, " cuts differ): FAILED"); }
    else { print(label, ": ", whole); }
}

fn repeat(start: const u8[:], unit: const u8[:], times: i64, end: const u8[:]) -> u8[>..] {
    var s: u8[>..] = [];
    s.append(start);
    for i in times { s.append(unit); }
    s.append(end);
    return s;
}

fn main() {
    print("framing:");
    response("length", "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nX-A:  b \r\n\r\nhello");
    response("length, repeated", "HTTP/1.1 200 OK\r\nContent-Length: 5, 5\r\ncontent-length: 05\r\n\r\nhello");
    response("length 0", "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
    response("chunked", "HTTP/1.1 200 OK\r\nTransfer-Encoding: Chunked\r\n\r\n5;a=b\r\nhello\r\n6\r\n world\r\n0\r\n\r\n");
    response("chunked, trailers", "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nok\r\n0\r\nX-T: 1\r\nX-U: 2\r\n\r\n");
    response("to the close", "HTTP/1.1 200 OK\r\n\r\nuntil the end", false, true);
    response("to the close, still open", "HTTP/1.1 200 OK\r\n\r\nso far");
    response("HEAD", "HTTP/1.1 200 OK\r\nContent-Length: 99\r\n\r\n", true);
    response("204", "HTTP/1.1 204 No Content\r\nContent-Length: 3\r\n\r\n");
    response("304", "HTTP/1.1 304 Not Modified\r\nTransfer-Encoding: chunked\r\n\r\n");
    response("no reason", "HTTP/1.1 200\r\nContent-Length: 2\r\n\r\nok");

    print("interim heads:");
    response("100, 103, 200", "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 103 Early Hints\r\nLink: </a.css>\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
    response("a 103 that closes", "HTTP/1.1 103 Early Hints\r\nConnection: close\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
    response("a 103 with both framings", "HTTP/1.1 103 Early Hints\r\nTransfer-Encoding: chunked\r\nContent-Length: 2\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
    response("a 103 with a bad length", "HTTP/1.1 103 Early Hints\r\nContent-Length: x\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
    response("101", "HTTP/1.1 101 Switching Protocols\r\nUpgrade: x\r\nConnection: Upgrade\r\n\r\nnew protocol");
    response("16 103s", repeat("", "HTTP/1.1 103 Early Hints\r\n\r\n", 16, "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n"));
    response("17 103s", repeat("", "HTTP/1.1 103 Early Hints\r\n\r\n", 17, "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n"));

    print("reuse:");
    response("HTTP/1.0", "HTTP/1.0 200 OK\r\nContent-Length: 2\r\n\r\nok");
    response("HTTP/1.0, keep-alive", "HTTP/1.0 200 OK\r\nConnection: keep-alive\r\nContent-Length: 2\r\n\r\nok");
    response("close among options", "HTTP/1.1 200 OK\r\nConnection: keep-alive, close\r\nContent-Length: 2\r\n\r\nok");
    response("close in a second field", "HTTP/1.1 200 OK\r\nConnection: x\r\nConnection: Close\r\nContent-Length: 2\r\n\r\nok");
    response("bytes after it", "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nokHTTP/1.1 200");
    response("bytes after a chunked one", "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\nx");

    print("refused:");
    response("lengths differ", "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nContent-Length: 6\r\n\r\nhello");
    response("lengths differ in a list", "HTTP/1.1 200 OK\r\nContent-Length: 5, 6\r\n\r\nhello");
    response("an empty length", "HTTP/1.1 200 OK\r\nContent-Length: 5,\r\n\r\nhello");
    response("a length past i64", "HTTP/1.1 200 OK\r\nContent-Length: 9999999999999999999\r\n\r\nhello");
    response("a length with 20 leading zeros", "HTTP/1.1 200 OK\r\nContent-Length: 000000000000000000005\r\n\r\nhello");
    response("a signed length", "HTTP/1.1 200 OK\r\nContent-Length: +5\r\n\r\nhello");
    response("another coding", "HTTP/1.1 200 OK\r\nTransfer-Encoding: gzip, chunked\r\n\r\n0\r\n\r\n");
    response("chunked twice", "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked, chunked\r\n\r\n0\r\n\r\n");
    response("chunked in two fields", "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n");
    response("both framings", "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nContent-Length: 5\r\n\r\n0\r\n\r\n");
    response("chunked in HTTP/1.0", "HTTP/1.0 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n");
    response("a bad chunk", "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nhello\r\n0\r\n\r\n");
    response("a bad chunk size", "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nz\r\n");
    response("HTTP/2", "HTTP/2 200 OK\r\n\r\n");
    response("a short status", "HTTP/1.1 20 OK\r\n\r\n");
    response("status 600", "HTTP/1.1 600 No\r\n\r\n");
    response("a bare LF", "HTTP/1.1 200 OK\nContent-Length: 0\n\n");
    response("a bare LF in a field", "HTTP/1.1 200 OK\r\nX: a\nContent-Length: 0\r\n\r\n");
    response("a folded field", "HTTP/1.1 200 OK\r\nX: a\r\n  b\r\nContent-Length: 0\r\n\r\n");
    response("a space before the colon", "HTTP/1.1 200 OK\r\nX : a\r\n\r\n");
    response("a control byte", "HTTP/1.1 200 OK\r\nX: a\x01\r\n\r\n");

    print("closed early:");
    response("nothing", "", false, true);
    response("in the head", "HTTP/1.1 200 OK\r\nContent-", false, true);
    response("in a length", "HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\nhello", false, true);
    response("in chunks", "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhel", false, true);
    response("after a HEAD's head", "HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\n", true, true);

    print("limits:");
    response("a head of 8,192 bytes", repeat("HTTP/1.1 200 OK\r\nX: ", "a", 8168, "\r\n\r\n"));
    response("a head of 8,193 bytes", repeat("HTTP/1.1 200 OK\r\nX: ", "a", 8169, "\r\n\r\n"));
    response("100 fields", repeat("HTTP/1.1 200 OK\r\n", "X: y\r\n", 99, "Content-Length: 0\r\n\r\n"));
    response("101 fields", repeat("HTTP/1.1 200 OK\r\n", "X: y\r\n", 101, "\r\n"));
    let chunked = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n";
    response("a chunk line of 128 bytes", repeat(str(chunked, "1;a="), "b", 124, "\r\nx\r\n0\r\n\r\n"));
    response("a chunk line of 129 bytes", repeat(str(chunked, "1;a="), "b", 125, "\r\nx\r\n0\r\n\r\n"));
    response("64 chunks of a byte", repeat(chunked, "1\r\nx\r\n", 64, "0\r\n\r\n"));
    response("trailers of 8,192 bytes", repeat(str(chunked, "0\r\n"), "X: y\r\n", 1365, "\r\n"));
    response("trailers of 8,193 bytes", repeat(str(chunked, "0\r\n"), "X: y\r\n", 1364, "X:  y\r\n\r\n"));
}
