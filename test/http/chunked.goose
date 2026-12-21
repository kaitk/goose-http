// Chunked bodies: dechunk on a whole body, and read_body on one arriving in
// pieces of every size, with extensions, trailers, and the bodies refused,
// max_body on a whole chunked body, and the cap on a chunk's size line.
import std;
import http from "../../";
import check from "../";

// The chunked body at the start of text, decoded, or its status.
fn dechunked(text: const u8[:], out: u8[>..]&) -> i32 {
    let n, s = http::chunked_len(text);
    if s == 200 {
        var buf: u8[>..] = [];
        buf.append(text[..n]);
        let k, t = http::dechunk(buf);
        out.append(buf[..k]);
    }
    return s;
}

fn test_chunked() {
    let r, s = http::parse("POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: Chunked\r\n\r\n");
    assert(s == 200 && r.chunked && r.body == 0);

    var out: u8[>..] = [];
    let one = "5\r\nhello\r\n0\r\n\r\n";
    assert(dechunked(one, out) == 200);
    check::same(out, "hello");
    // Every prefix is incomplete, and what follows is left alone.
    for n in one.len { assert(dechunked(one[..n], out) == http::INCOMPLETE); }
    let n1, s1 = http::chunked_len("0\r\n\r\nGET");
    assert(s1 == 200 && n1 == 5);

    out.clear();
    assert(dechunked("3;x=y\r\nabc\r\nA\r\n0123456789\r\n0\r\nT: v\r\n\r\n", out) == 200);
    check::same(out, "abc0123456789");
    out.clear();
    assert(dechunked("1\r\n2\r\n1\r\n0\r\n0\r\n\r\n", out) == 200);
    check::same(out, "20");

    // A size that isn't hex or is too long, data longer than its size, bare
    // LFs, and control bytes in an extension.
    assert(dechunked("5x\r\nhello\r\n0\r\n\r\n", out) == 400);
    assert(dechunked("\r\n", out) == 400);
    assert(dechunked("1000000000000000\r\n", out) == 400);
    assert(dechunked("2\r\nabc\r\n0\r\n\r\n", out) == 400);
    assert(dechunked("2\nab\r\n0\r\n\r\n", out) == 400);
    assert(dechunked("0;a\x01\r\n\r\n", out) == 400);
    // Whitespace before an extension's ';' (BWS, RFC 9112 §7.1.1), but not
    // after the size alone.
    out.clear();
    assert(dechunked("5 ;a=b\r\nhello\r\n0\r\n\r\n", out) == 200);
    check::same(out, "hello");
    assert(dechunked("5\t;a\r\nhello\r\n0 ;z\r\n\r\n", out) == 200);
    assert(dechunked("5 \r\nhello\r\n0\r\n\r\n", out) == 400);
    // Extensions: a token, an optional value, a token or a quoted string.
    assert(dechunked("1;a=\"b;\\\"c\" ; d = e\r\nx\r\n0;z\r\n\r\n", out) == 200);
    assert(dechunked("5;\r\nhello\r\n0\r\n\r\n", out) == 400);
    assert(dechunked("5;bad[=x\r\nhello\r\n0\r\n\r\n", out) == 400);
    assert(dechunked("5;a=\r\nhello\r\n0\r\n\r\n", out) == 400);
    assert(dechunked("5;a=\"b\r\nhello\r\n0\r\n\r\n", out) == 400);
    assert(dechunked("0;a \r\n\r\n", out) == 400);
    assert(dechunked("0\r\n\n", out) == 400);
    print("dechunk: whole bodies, prefixes, extensions, and 400s");
}

// Reads the chunked body at the start of text as the loops do, with text
// arriving k bytes at a time, into out. Returns the status, and how many of
// text's bytes the body took.
fn read_in_pieces(text: const u8[:], k: i64, out: u8[>..]&) -> i32, i64 {
    var r:   http::BodyReader = http::BodyReader.ChunkSize;
    var buf: u8[>..]          = [];
    var pos = 0;
    while r != http::BodyReader.None {
        let d0, d1, s = http::read_body(buf[pos..], r);
        if s == http::INCOMPLETE {
            guard buf.len < text.len else { return http::INCOMPLETE, pos; }
            buf.append(text[buf.len..min(buf.len + k, text.len)]);
            continue;
        }
        guard s == 200 else { return s, pos; }
        // The last run is the trailer section, not data.
        if r != http::BodyReader.None { out.append(buf[pos + d0..pos + d1]); }
        pos += d1;
    }
    return 200, pos;
}

fn test_read_body() {
    // Each body, arriving in pieces of every size, decodes as dechunk does.
    let bodies = ["5\r\nhello\r\n0\r\n\r\n", "3;x=y\r\nabc\r\nA\r\n0123456789\r\n0\r\nT: v\r\n\r\n",
                  "1\r\n2\r\n1\r\n0\r\n0\r\n\r\n", "0\r\n\r\n"];
    for b in bodies {
        var want: u8[>..] = [];
        assert(dechunked(b, want) == 200);
        for k in 1..b.len + 1 {
            var got:  u8[>..] = [];
            var text: u8[>..] = [];
            text.append(b);
            text.append("GET");
            let s, n = read_in_pieces(text, k, got);
            assert(s == 200 && n == b.len);
            check::same(got, want);
        }
    }
    var got: u8[>..] = [];
    let s1, n1 = read_in_pieces("5\r\nhel", 2, got);
    assert(s1 == http::INCOMPLETE && got == "hel");
    let bad = ["5x\r\nhello\r\n0\r\n\r\n", "\r\n", "1000000000000000\r\n", "2\r\nabc\r\n0\r\n\r\n",
               "2\nab\r\n0\r\n\r\n", "0;a\x01\r\n\r\n", "5;\r\nhello\r\n0\r\n\r\n", "0\r\n\n"];
    for b in bad {
        for k in 1..b.len + 1 {
            got.clear();
            let s, n = read_in_pieces(b, k, got);
            assert(s == 400);
        }
    }
    print("read_body: ", bodies.len, " bodies and ", bad.len, " refused, in pieces of every size");

    // The trailer section comes whole, after the data, and so do a whole
    // body's trailers from dechunk.
    var rt: http::BodyReader = http::BodyReader.ChunkSize;
    let tb = "1\r\nx\r\n0\r\nT: v\r\nU: w\r\n\r\nGET";
    let a0, a1, sa = http::read_body(tb, rt);
    assert(sa == 200 && tb[a0..a1] == "x");
    let b0, b1, sb = http::read_body(tb[a1..], rt);
    assert(sb == 200 && rt == http::BodyReader.None && tb[a1 + b0..a1 + b1] == "T: v\r\nU: w\r\n\r\n");
    let tv, found = http::field_in(tb[a1 + b0..a1 + b1 - 2], "u");
    assert(found && tv == "w");
    var whole: u8[>..] = [];
    whole.append(tb[..tb.len - 3]);
    let wn, wt = http::dechunk(whole);
    assert(wn == 1 && whole[wt..whole.len - 2] == "T: v\r\nU: w\r\n");
    for b in ["0\r\nbad\r\n\r\n", "0\r\n: v\r\n\r\n", "0\r\nT: \x01\r\n\r\n"] {
        var none: u8[>..] = [];
        let s, n = read_in_pieces(b, b.len, none);
        assert(s == 400);
        assert(dechunked(b, none) == 400);
    }
    print("trailers: U is ", tv);

    // A Content-Length body ends at its length.
    var r: http::BodyReader = http::BodyReader.Length { left: 5 };
    let d0, d1, s = http::read_body("hel", r);
    let left = match r { Length l => l.left, _ => -1 };
    assert(s == 200 && d0 == 0 && d1 == 3 && left == 2);
    let e0, e1, t = http::read_body("loGET", r);
    assert(t == 200 && e1 == 2 && r == http::BodyReader.None);
    print("Content-Length body: ", left, " left after 3 of 5");
}

struct Conn { fd: i32 = 1, state: u8 = http::OPEN, tls: i32 = -1, x: http::Exchange<bool> }

// The status line of the answer to a POST of the chunked body, with a
// max_body of 1024, and the body's length if the handler got it. fields go
// in the head.
fn limited(body: const u8[:], fields: const u8[:] = "") -> u8[>..] {
    let cfg = http::Config { max_body: 1024, .. };
    let nothing = http::Request { .. };
    let none = http::Event { kind: http::NO_EVENT, req: nothing, .. };
    let fresh = false;
    var c = Conn { .. };
    var input: u8[>..] = [];
    var out:   u8[>..] = [];
    var got = -1;
    fn handle(ev: http::Event, st: bool&, o: http::Reply) {
        if ev.kind == http::REQUEST && ev.whole { got = ev.data.len; }
        http::respond(o, 200, "text/plain", "ok");
    }
    input.append("POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n");
    input.append(fields);
    input.append("\r\n");
    input.append(body);
    http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, handle, check::go_on) { false };
    var line: u8[>..] = [];
    line.append(out[..find(out, "\r\n")]);
    if got >= 0 { format(line, ", ", got, " bytes"); }
    if c.state == http::CLOSING { line.append(", closing"); }
    return line;
}

// A chunked body that fits the read buffer whole is held to max_body, as one
// that comes in pieces is.
fn test_max_body() {
    var at: u8[>..] = [];
    at.append("400\r\n");
    for i in 1024 { at.push('a'); }
    at.append("\r\n0\r\n\r\n");
    var over: u8[>..] = [];
    over.append("2800\r\n");
    for i in 10240 { over.push('a'); }
    over.append("\r\n0\r\n\r\n");
    // Three chunks of 400 bytes: each within the limit, 1200 in all.
    var split: u8[>..] = [];
    for k in 3 {
        split.append("190\r\n");
        for i in 400 { split.push('a'); }
        split.append("\r\n");
    }
    split.append("0\r\n\r\n");
    print("chunked, at max_body: ", limited(at));
    print("chunked, past it: ", limited(over));
    print("chunked, past it in 3 chunks: ", limited(split));
}

// A size line of n bytes before its CRLF: hex, then sep, then 'a's.
fn line_of(hex: const u8[:], sep: const u8[:], n: i64) -> u8[>..] {
    var s: u8[>..] = [];
    s.append(hex);
    s.append(sep);
    while s.len < n { s.push('a'); }
    return s;
}

// The status chunked_len gives text, and the one read_body gives it in
// pieces of every size, which must agree, as must the data and the bytes
// used of a body they take.
fn line_status(text: const u8[:]) -> i32 {
    let n, s = http::chunked_len(text);
    var want: u8[>..] = [];
    assert(dechunked(text, want) == s);
    for k in 1..text.len + 1 {
        var got: u8[>..] = [];
        let t, m = read_in_pieces(text, k, got);
        assert(t == s);
        if s == 200 { assert(m == n && got == want); }
    }
    return s;
}

// A chunk's size line is at most MAX_CHUNK_LINE bytes before its CR,
// wherever it comes in the body.
fn test_line_cap() {
    let max = http::MAX_CHUNK_LINE;
    let ok = line_of("1", ";", max);
    let long = line_of("1", ";", max + 1);
    var body: u8[>..] = [];
    body.append(ok);
    // 128 bytes and a CR, then the LF, then the rest, are incomplete until
    // the body ends.
    body.push('\r');
    let n1, s1 = http::chunked_len(body);
    body.push('\n');
    let n2, s2 = http::chunked_len(body);
    body.append("x\r\n0\r\n\r\n");
    assert(s1 == http::INCOMPLETE && s2 == http::INCOMPLETE && line_status(body) == 200);
    // The 129th byte is refused whether or not more follows, and so is a
    // 129-byte line with its CRLF.
    let n3, s3 = http::chunked_len(long);
    var rt: http::BodyReader = http::BodyReader.ChunkSize;
    let r0, r1, s4 = http::read_body(long, rt);
    assert(s3 == 400 && s4 == 400);
    var crlf: u8[>..] = [];
    crlf.append(long);
    crlf.append("\r\nx\r\n0\r\n\r\n");
    assert(line_status(crlf) == 400);
    var cr: u8[>..] = [];
    cr.append(long);
    cr.push('\r');
    let n4, s5 = http::chunked_len(cr);
    assert(s5 == 400);
    // At the boundary, a CR must be followed by LF, and a bare LF or DEL is
    // refused as anywhere in the line.
    for end in ["\rx", "\n", "\x7f"] {
        var b: u8[>..] = [];
        b.append(ok);
        b.append(end);
        b.append("\r\nx\r\n0\r\n\r\n");
        assert(line_status(b) == 400);
    }

    // In a later chunk, the last chunk, after a multi-digit size or
    // whitespace, at 128 bytes and at 129.
    var accepted = 0;
    var refused = 0;
    for n in [max, max + 1] {
        var later: u8[>..] = [];
        later.append("1\r\nx\r\n");
        later.append(line_of("1", ";", n));
        later.append("\r\ny\r\n0\r\n\r\n");
        var last: u8[>..] = [];
        last.append("1\r\nx\r\n");
        last.append(line_of("0", ";", n));
        last.append("\r\n\r\n");
        var digits: u8[>..] = [];
        digits.append(line_of("10", ";", n));
        digits.append("\r\n0123456789abcdef\r\n0\r\n\r\n");
        var ws: u8[>..] = [];
        ws.append(line_of("1", " \t;", n));
        ws.append("\r\nx\r\n0\r\n\r\n");
        for s in [line_status(later), line_status(last), line_status(digits), line_status(ws)] {
            assert(s == (if n == max { 200 } else { 400 }));
            if s == 200 { accepted++; } else { refused++; }
        }
    }
    // Trailer fields aren't size lines: a longer one is taken.
    var trailer: u8[>..] = [];
    trailer.append("1\r\nx\r\n0\r\nT: ");
    for i in 4 * max { trailer.push('v'); }
    trailer.append("\r\n\r\n");
    assert(line_status(trailer) == 200);
    print("chunk lines: ", accepted, " of ", max, " bytes taken and ", refused, " of ", max + 1,
          " refused, in pieces of every size; a longer trailer taken");

    // Through the server, with max_body 1024: 400 and closed, before the
    // whole body's 413.
    var one: u8[>..] = [];
    one.append(long);
    one.append("\r\nx\r\n0\r\n\r\n");
    var past: u8[>..] = [];
    past.append("800\r\n");
    for i in 2048 { past.push('a'); }
    past.append("\r\n");
    past.append(one);
    print("chunk line of ", max + 1, ": ", limited(one));
    print("chunk line of ", max + 1, " past max_body: ", limited(past));
    // With the head, under Expect: refused without 100 Continue.
    print("chunk line of ", max + 1, " with Expect: ", limited(one, "Expect: 100-continue\r\n"));
}

fn main() {
    test_chunked();
    test_read_body();
    test_max_body();
    test_line_cap();
}
