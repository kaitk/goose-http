// Fuzz targets for the package's parsers of what a peer sends, for libFuzzer
// through fuzz/build.sh, which compiles this file's C with a C entry point for
// each target (targets.c). Each target takes the fuzzer's bytes:
//
//   fuzz_request    an HTTP/1.1 request: its head through parse, its fields,
//                   query, and target through the handler's helpers, and a
//                   chunked body through chunked_len, dechunk, and read_body
//                   fed in pieces whose sizes the first bytes choose, which
//                   must agree
//   fuzz_hpack      field blocks through one connection's decoding table, a
//                   2-byte length before each, the first byte its limit; each
//                   block's fields encoded again and decoded by a second pair
//                   of tables, which must give them back
//   fuzz_h2frame    frames through h2_parse, and SETTINGS' parameters through
//                   h2_apply_settings
//   fuzz_multipart  a multipart/form-data body through each_part, whole and
//                   in pieces whose sizes the first bytes choose, which must
//                   give the same parts, and through find_part
//   fuzz_response   an HTTP/1.1 response through ResponseReader, whole and in
//                   pieces whose sizes the first bytes choose, which must give
//                   the same heads, body, trailers, end, and bytes used; the
//                   first byte also says whether the request was HEAD and
//                   whether the connection closes after the bytes
//   fuzz_forwarded  field lines apart at '\n', each first byte picking the
//                   name X-Forwarded-For or Forwarded (the first byte says
//                   which, and whether the peer is trusted), its lowercase
//                   form, or another, through forwarded_client, which must
//                   agree with a plain walk from the nearest hop; and each
//                   value and hop through node, network, and ipv6_into,
//                   whose addresses must read the same once formatted. The
//                   walk splits hops with node and forwarded_for too, so it
//                   checks the choice of hop, not how a hop is read
//   fuzz_fields     field lines apart at '\n', each first byte picking
//                   Authorization or Accept-Encoding, or its lowercase form,
//                   through authorization, basic_auth, bearer, and coding_q,
//                   which must agree with plain readers of the same values
//
// A crash, a sanitizer report, or a failed assert is a finding.
import std;
import http from "../";
import http.response;

fn main() {}

export fn fuzz_request(data: const u8[:]) -> i64 {
    guard data.len >= 2 else { return 0; }
    var r = rng { (data[0] as u64) << 8 | data[1] | 1 };
    let buf = data[2..];
    // Forgotten, so that an input gives the same result on its own.
    http::fields_memo = http::FieldsMemo { .. };
    let req, status = http::parse(buf);
    guard status == 200 else { return status; }

    // The same bytes again reuse the remembered fields, which must give the
    // same request.
    let again, same = http::parse(buf);
    assert(same == 200 && again.len == req.len && again.fields == req.fields && again.body == req.body &&
           again.chunked == req.chunked && again.expect == req.expect && again.keep_alive == req.keep_alive);

    // An accepted head is still INCOMPLETE without its last bytes, or the
    // server would answer a request before it had all arrived.
    let cut = r.rand_int(req.len);
    let _, early = http::parse(buf[..cut]);
    assert(early == http::INCOMPLETE);

    var count = 0;
    http::each_field(req) { n, v =>
        let first, found = http::field_of(req, n);
        assert(found);
        count++;
    };
    var out: u8[>..] = [];
    http::decode(http::path_of(req.target), out);
    http::each_query(req.target) { k, v =>
        out.clear();
        http::decode(v, out, true);
    };
    http::query_int(req.target, "n");
    http::authority(req);
    http::upgrade_of(req);

    guard req.chunked else { return count; }
    let rest = buf[req.len..];
    let wire, framed = http::chunked_len(rest);
    var data_in_pieces:     u8[>..] = [];
    var trailers_in_pieces: u8[>..] = [];
    var reader = http::BodyReader.ChunkSize;
    // What has arrived, of which read_body has used held[..used].
    var held: u8[>..] = [];
    var used = 0;
    var at = 0;
    var read = http::INCOMPLETE;
    while at < rest.len {
        let n = min(rest.len - at, 1 + r.rand_int(64));
        held.append(rest[at..at + n]);
        at += n;
        // read_body as a loop calls it: until it waits for more bytes.
        loop {
            let piece = held[used..];
            let d0, d1, s = http::read_body(piece, reader);
            read = s;
            guard s == 200 else { break; }
            let ended = match reader { None => true, _ => false };
            if ended { trailers_in_pieces.append(piece[d0..d1]); }
            else { data_in_pieces.append(piece[d0..d1]); }
            used += d1;
            guard !ended && d1 > 0 else { break; }
        }
        guard read != 400 else { break; }
        guard match reader { None => false, _ => true } else { break; }
    }
    let ended = match reader { None => true, _ => false };
    if framed == 200 {
        assert(ended && used == wire);
        var copy: u8[>..] = [];
        copy.append(rest[..wire]);
        let n, t = http::dechunk(copy);
        assert(copy[..n] == data_in_pieces);
        assert(copy[t..wire] == trailers_in_pieces);
    } else if framed == 400 {
        assert(read == 400);
    } else {
        assert(!ended && read != 400);
    }
    return count;
}

export fn fuzz_hpack(data: const u8[:]) -> i64 {
    guard data.len >= 1 else { return 0; }
    let limit = (data[0] as i64) * 32;
    var t = http::hpack_table(limit);
    var enc = http::hpack_table(limit);
    var dec = http::hpack_table(limit);
    defer {
        http::hpack_free(t);
        http::hpack_free(enc);
        http::hpack_free(dec);
    }
    var scratch: u8[>..] = [];
    // The block's names and values, one after another, and where each ends.
    var bytes:   u8[>..]  = [];
    var ends:    i64[>..] = [];
    var encoded: u8[>..]  = [];
    var at = 1;
    while at + 2 <= data.len {
        let len = min((data[at] as i64) << 8 | data[at + 1], data.len - at - 2);
        let fb = data[at + 2..at + 2 + len];
        at += 2 + len;
        scratch.clear();
        bytes.clear();
        ends.clear();
        var lower = true;
        let ok = http::hpack_decode(t, fb, scratch) { n, v =>
            // The encoder takes lowercase names only (RFC 9113 §8.2.1).
            for c in n { lower = lower && !(c >= 'A' && c <= 'Z'); }
            bytes.append(n);
            ends.push(bytes.len);
            bytes.append(v);
            ends.push(bytes.len);
        };
        // A failed block ends the connection.
        guard ok else { return 0; }
        guard lower else { continue; }

        fn item(k: i64) -> const u8[:] { bytes[if k == 0 { 0 } else { ends[k - 1] }..ends[k]] }
        encoded.clear();
        http::hpack_begin(enc, encoded);
        for i in ends.len / 2 {
            http::hpack_encode(enc, encoded, item(2 * i), item(2 * i + 1), i % 3);
        }
        scratch.clear();
        var k = 0;
        let again = http::hpack_decode(dec, encoded, scratch) { n, v =>
            assert(k < ends.len && item(k) == n && item(k + 1) == v);
            k += 2;
        };
        assert(again && k == ends.len);
    }
    return 0;
}

export fn fuzz_h2frame(data: const u8[:]) -> i64 {
    guard data.len >= 1 else { return 0; }
    let max = if data[0] & 1 != 0 { http::H2_MAX_FRAME_SIZE } else { http::H2_MIN_FRAME_SIZE };
    var settings = http::H2Settings { .. };
    var at = 1;
    var frames = 0;
    while at < data.len {
        let f, size, err = http::h2_parse(data[at..], max);
        guard size > 0 else { break; }
        assert(size <= data.len - at);
        at += size;
        frames++;
        guard err.code == 0 || err.stream != 0 else { break; }
        if f.kind == http::H2_SETTINGS && err.code == 0 {
            guard http::h2_apply_settings(settings, f.data) == http::H2_NO_ERROR else { break; }
        }
    }
    return frames;
}

let FORM_HEAD = "POST / HTTP/1.1\r\nHost: a\r\nContent-Type: multipart/form-data; boundary=XyZ\r\n\r\n";

// Each part event as bytes: a tag, then a head's fields or a piece of data.
// Pieces of data in a row join, so that the logs of the whole body and of its
// pieces compare.
fn log_part(log: u8[>..]&, part: http::Part) {
    match part {
        Head h => {
            log.push('H');
            log.append(h.fields);
            log.push(0);
        },
        Data d => {
            if log.len == 0 || log[log.len - 1] != 'D' {
                log.push(0);
                log.push('D');
            }
            // Data goes before its tag, so that the next piece still joins.
            log.pop();
            log.append(d.bytes);
            log.push('D');
        },
        End => { log.push('E'); },
    }
}

export fn fuzz_multipart(data: const u8[:]) -> i64 {
    guard data.len >= 2 else { return 0; }
    var r = rng { (data[0] as u64) << 8 | data[1] | 1 };
    let body = data[2..];
    let req, status = http::parse(FORM_HEAD);
    assert(status == 200);

    var whole = http::Multipart { .. };
    assert(http::start_multipart(req, whole));
    var whole_log: u8[>..] = [];
    let whole_ok = http::each_part(whole, body) { part => log_part(whole_log, part); };

    var split = http::Multipart { .. };
    assert(http::start_multipart(req, split));
    var split_log: u8[>..] = [];
    var split_ok = true;
    var at = 0;
    while at < body.len && split_ok {
        let n = min(body.len - at, 1 + r.rand_int(64));
        split_ok = http::each_part(split, body[at..at + n]) { part => log_part(split_log, part); };
        at += n;
    }
    assert(whole_ok == split_ok);
    if whole_ok {
        assert(http::multipart_done(whole) == http::multipart_done(split));
        if http::multipart_done(whole) { assert(whole_log == split_log); }
    }
    http::find_part(req, body, "a");
    return 0;
}

// What reading data as a response finds, as bytes to compare: each head's
// status and field lines, the decoded body, the trailers, the error or how
// it ended, and the bytes used. data arrives whole, or with r in pieces of 1
// to 64 bytes; closed says the connection ends after it.
fn read_response_log(data: const u8[:], head: bool, closed: bool, r: rng&, pieces: bool) -> u8[>..] {
    var log:  u8[>..] = [];
    var body: u8[>..] = [];
    var held: u8[>..] = [];
    var rr = http::ResponseReader { head_request: head, .. };
    var used = 0;
    var at = 0;
    loop {
        var p = http::read_part(rr, held[used..]);
        used += p.used;
        assert(used <= held.len);
        if p.kind == http::RESPONSE_MORE {
            if at < data.len {
                let n = if pieces { min(data.len - at, 1 + r.rand_int(64)) } else { data.len - at };
                held.append(data[at..at + n]);
                at += n;
                continue;
            }
            guard closed else {
                format(log, "more ", used);
                return log;
            }
            p = http::read_closed(rr);
        }
        if p.kind == http::RESPONSE_INTERIM || p.kind == http::RESPONSE_HEAD {
            format(log, "head ", rr.status, " ", rr.length, "\n", http::head_fields(rr));
        } else if p.kind == http::RESPONSE_BODY {
            assert(p.data.len > 0);
            body.append(p.data);
        } else if p.kind == http::RESPONSE_END {
            // Bytes that haven't arrived yet are past the response too.
            assert(!rr.keep_alive || used == held.len);
            format(log, "body ", body, "\ntrailers ", p.data, "\nend ", rr.keep_alive && used == data.len, " ", used);
            return log;
        } else {
            assert(p.kind == http::RESPONSE_ERROR);
            format(log, "error ", rr.error);
            return log;
        }
    }
}

export fn fuzz_response(data: const u8[:]) -> i64 {
    guard data.len >= 2 else { return 0; }
    var r = rng { (data[0] as u64) << 8 | data[1] | 1 };
    let head = data[0] & 1 != 0;
    let closed = data[0] & 2 != 0;
    let whole = read_response_log(data[2..], head, closed, r, false);
    let split = read_response_log(data[2..], head, closed, r, true);
    assert(whole == split);
    return whole.len;
}

// The networks fuzz_forwarded trusts.
fn trusted_nets() -> http::Network[>..] {
    var nets: http::Network[>..] = [];
    for text in ["127.0.0.0/8", "10.0.0.0/8", "198.51.100.64/26", "2001:db8::/32", "fd00::/7", "::1"] {
        let n, ok = http::network(text);
        assert(ok);
        nets.push(n);
    }
    return nets;
}

fn same_address(a: http::Address, b: http::Address) -> bool {
    for i in 16 { guard a.ip[i] == b.ip[i] else { return false; } }
    return a.port == b.port;
}

// Whether a's first n.bits bits are n's, a bit at a time.
fn inside(a: http::Address, n: http::Network) -> bool {
    for i in n.bits as i64 {
        let m = (0x80 >> (i % 8)) as! u8;
        guard (a.ip[i / 8] & m) == (n.ip[i / 8] & m) else { return false; }
    }
    return true;
}

fn inside_any(a: http::Address, nets: const http::Network[:]) -> bool {
    var any = false;
    for n in nets {
        let k = inside(a, n);
        assert(k == http::in_network(a, n));
        any = any || k;
    }
    return any;
}

fn lower(c: u8) -> u8 { if c >= 'A' && c <= 'Z' { c + 32 } else { c } }

fn same_text(a: const u8[:], b: const u8[:]) -> bool {
    guard a.len == b.len else { return false; }
    for i in a.len { guard lower(a[i]) == lower(b[i]) else { return false; } }
    return true;
}

// node, network, and ipv6_into on text: what each reads, formatted, reads
// again as the same address, and formats the same.
fn round_trip(text: const u8[:]) {
    var out:   u8[>..] = [];
    var again: u8[>..] = [];
    let a, ok = http::node(text);
    if ok {
        http::format_address(out, a);
        let b, good = http::address(out);
        assert(good);
        for i in 16 { assert(a.ip[i] == b.ip[i]); }
        http::format_address(again, b);
        assert(again == out);
    }
    let n, net = http::network(text);
    if net {
        assert(n.bits >= 0 && n.bits <= 128);
        out.clear();
        http::format_address(out, http::Address { ip: n.ip, .. });
        // An IPv4-mapped address formats as IPv4, whose bits count 96 fewer.
        let v4 = position(out, ':') < 0;
        if !v4 || n.bits >= 96 {
            format(out, "/", if v4 { n.bits - 96 } else { n.bits });
            let m, good = http::network(out);
            assert(good && m.bits == n.bits);
            for i in 16 { assert(m.ip[i] == n.ip[i]); }
        }
    }
    var ip: u8[16] = [0; 16];
    if http::ipv6_into(text, ip) {
        out.clear();
        http::format_address(out, http::Address { ip: ip, .. });
        let b, good = http::address(out);
        assert(good);
        for i in 16 { assert(ip[i] == b.ip[i]); }
    }
}

let BAD_HOP = -1;

// The comma that ends the Forwarded element starting at v[i..], outside
// quoted strings (RFC 9110 §5.6.4), v.len for none, or -1 where a quoted
// string doesn't end, or holds a byte it can't.
fn next_element(v: const u8[:], i: i64) -> i64 {
    var quoted = false;
    var j = i;
    while j < v.len {
        let c = v[j];
        if !quoted {
            if c == ',' { return j; }
            if c == '"' { quoted = true; }
            j++;
            continue;
        }
        let at = if c == '\\' { j + 1 } else { j };
        guard at < v.len && (v[at] == '\t' || v[at] >= ' ' && v[at] != 0x7f) else { return -1; }
        if c == '"' { quoted = false; }
        j = at + 1;
    }
    return if quoted { -1 } else { v.len };
}

export fn fuzz_forwarded(data: const u8[:]) -> i64 {
    guard data.len >= 1 else { return 0; }
    let field = if data[0] & 1 != 0 { "Forwarded" } else { "X-Forwarded-For" };
    let rfc7239 = data[0] & 1 != 0;
    let peer_text = if data[0] & 2 != 0 { "203.0.113.5" } else { "127.0.0.1" };
    let p, pok = http::address(peer_text);
    assert(pok);
    let nets = trusted_nets();

    // Lines apart at '\n': each one's first byte picks its name, the field's,
    // the field's in lowercase, or another; the rest is its value.
    var head: u8[>..] = [];
    head.append("GET / HTTP/1.1\r\nHost: a\r\n");
    var at = 1;
    while at < data.len {
        let nl = position(data[at..], '\n');
        let end = if nl < 0 { data.len } else { at + nl };
        let line = data[at..end];
        at = end + 1;
        guard line.len > 0 else { continue; }
        let pick = line[0] & 3;
        if pick == 3 { head.append("X-Other"); }
        else if pick == 2 { for c in field { head.push(lower(c)); } }
        else { head.append(field); }
        head.append(": ");
        head.append(line[1..]);
        head.append("\r\n");
        round_trip(line[1..]);
    }
    head.append("\r\n");
    http::fields_memo = http::FieldsMemo { .. };
    let req, status = http::parse(head);
    guard status == 200 else { return 0; }

    // The hops in order, farthest first: an address, or BAD_HOP for one that
    // can't be read. A Forwarded line goes on after an element it can't read,
    // unless a quoted string in it doesn't end, or holds a byte it can't.
    var hops:  http::Address[>..] = [];
    var kinds: i64[>..]           = [];
    http::each_field(req) { n, v =>
        let named = same_text(n, field);
        if named && rfc7239 {
            var i = 0;
            loop {
                let f, e, ok = http::forwarded_for(v, i);
                guard ok else {
                    hops.push(http::Address { .. });
                    kinds.push(BAD_HOP);
                    let c = next_element(v, i);
                    guard c >= 0 && c < v.len else { break; }
                    i = c + 1;
                    continue;
                }
                round_trip(f);
                let a, good = http::node(f);
                hops.push(a);
                kinds.push(if good { 0 } else { BAD_HOP });
                if e == v.len { break; }
                i = e + 1;
            }
        } else if named {
            var i = 0;
            loop {
                var e = i;
                while e < v.len && v[e] != ',' { e++; }
                var s = i;
                var t = e;
                while s < t && (v[s] == ' ' || v[s] == '\t') { s++; }
                while t > s && (v[t - 1] == ' ' || v[t - 1] == '\t') { t--; }
                round_trip(v[s..t]);
                let a, good = http::node(v[s..t]);
                hops.push(a);
                kinds.push(if good { 0 } else { BAD_HOP });
                if e == v.len { break; }
                i = e + 1;
            }
        }
    };

    // From the nearest: the first hop not trusted is the client, and one that
    // can't be read ends the walk at the hop nearer than it.
    var want = p;
    if inside_any(p, nets) {
        var k = hops.len;
        while k > 0 {
            k--;
            guard kinds[k] != BAD_HOP else { break; }
            want = hops[k];
            guard inside_any(hops[k], nets) else { break; }
        }
    }
    let got = http::forwarded_client(req, p, nets, field);
    assert(same_address(got, want));
    return hops.len;
}

// RFC 9110 Ā§5.6.2's token characters, spelled out.
fn token_char(c: u8) -> bool {
    let l = lower(c);
    return l >= 'a' && l <= 'z' || c >= '0' && c <= '9' || position("!#$%&'*+-.^_`|~", c) >= 0;
}

fn all_token(s: const u8[:]) -> bool {
    for c in s { guard token_char(c) else { return false; } }
    return s.len > 0;
}

fn trimmed(s: const u8[:]) -> const u8[:] {
    var a = 0;
    var b = s.len;
    while a < b && (s[a] == ' ' || s[a] == '\t') { a++; }
    while b > a && (s[b - 1] == ' ' || s[b - 1] == '\t') { b--; }
    return s[a..b];
}

// Whether text is base64 (RFC 4648 Ā§4), and its bytes, six bits at a time.
fn plain_base64(text: const u8[:], out: u8[>..]&) -> bool {
    guard text.len % 4 == 0 else { return false; }
    var n = text.len;
    while n > 0 && text.len - n < 2 && text[n - 1] == '=' { n--; }
    var bits: i64 = 0;
    var have = 0;
    for c in text[..n] {
        let v = position("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/", c);
        guard v >= 0 else { return false; }
        bits = (bits << 6 | v) & 0xffff;
        have += 6;
        if have >= 8 {
            have -= 8;
            out.push((bits >> have & 0xff) as! u8);
        }
    }
    return true;
}

// A qvalue in thousandths, or -1: a digit, then a '.' and up to three more.
fn plain_qvalue(text: const u8[:]) -> i64 {
    guard text.len >= 1 && text.len <= 5 && (text.len == 1 || text[1] == '.') else { return -1; }
    var w = 0;
    for k in 4 {
        let at = if k == 0 { 0 } else { k + 1 };
        let c: u8 = if at < text.len { text[at] } else { '0' };
        guard c >= '0' && c <= '9' else { return -1; }
        w = w * 10 + (c - '0');
    }
    return if w <= 1000 { w } else { -1 };
}

// The weight of one Accept-Encoding element, whose parameters may only be q,
// or -1 for one that can't be read, and its coding. Looser than RFC 9110
// §12.4.2, as http::coding_q is: a quoted weight, an empty
// parameter, and a q given twice, of which the last counts, are read.
fn plain_element(e: const u8[:]) -> const u8[:], i64 {
    let semi = position(e, ';');
    let coding = trimmed(if semi < 0 { e } else { e[..semi] });
    guard all_token(coding) else { return coding, -1; }
    var q = 1000;
    var at = if semi < 0 { e.len + 1 } else { semi + 1 };
    while at <= e.len {
        let next = position(e[at..], ';');
        let end = if next < 0 { e.len } else { at + next };
        let p = trimmed(e[at..end]);
        at = end + 1;
        guard p.len > 0 else { continue; }
        guard p.len > 2 && lower(p[0]) == 'q' && p[1] == '=' else { return coding, -1; }
        let v = p[2..];
        q = plain_qvalue(if v.len > 2 && v[0] == '"' && v[v.len - 1] == '"' { v[1..v.len - 1] } else { v });
        guard q >= 0 else { return coding, -1; }
    }
    return coding, q;
}

fn plain_coding_q(req: const http::Request&, coding: const u8[:]) -> i64 {
    var own = -1;
    var any = -1;
    http::each_field(req) { n, v =>
        var i = if same_text(n, "Accept-Encoding") { 0 } else { v.len };
        while i < v.len {
            let end = next_element(v, i);
            guard end >= 0 else { break; }
            let name, q = plain_element(v[i..end]);
            i = end + 1;
            if same_text(name, coding) || same_text(coding, "gzip") && same_text(name, "x-gzip") { own = max(own, q); }
            else if name == "*" { any = max(any, q); }
        }
    };
    return if own >= 0 { own } else { max(any, 0) };
}

export fn fuzz_fields(data: const u8[:]) -> i64 {
    var head: u8[>..] = [];
    head.append("GET / HTTP/1.1\r\nHost: a\r\n");
    var at = 0;
    while at < data.len {
        let nl = position(data[at..], '\n');
        let end = if nl < 0 { data.len } else { at + nl };
        let line = data[at..end];
        at = end + 1;
        guard line.len > 0 else { continue; }
        let field = if line[0] & 1 != 0 { "Accept-Encoding" } else { "Authorization" };
        if line[0] & 2 != 0 { for c in field { head.push(lower(c)); } } else { head.append(field); }
        head.append(": ");
        head.append(line[1..]);
        head.append("\r\n");
    }
    head.append("\r\n");
    http::fields_memo = http::FieldsMemo { .. };
    let req, status = http::parse(head);
    guard status == 200 else { return 0; }

    for coding in ["gzip", "zstd", "br"] {
        assert(http::coding_q(req, coding) == plain_coding_q(req, coding));
    }

    // The first Authorization: its scheme up to the first space, a token.
    var value: u8[>..] = [];
    var seen = false;
    http::each_field(req) { n, v =>
        if !seen && same_text(n, "Authorization") { value.append(v); seen = true; }
    };
    var space = position(value, ' ');
    if space < 0 { space = value.len; }
    var rest = space;
    while rest < value.len && value[rest] == ' ' { rest++; }
    let good = all_token(value[..space]);
    let scheme, credentials, ok = http::authorization(req);
    assert(ok == good);
    assert(!ok || scheme == value[..space] && credentials == value[rest..]);

    // The bytes already in decoded stay.
    var plain:   u8[>..] = [];
    var decoded: u8[>..] = [];
    decoded.append("kept");
    let basic = good && same_text(value[..space], "Basic") && plain_base64(value[rest..], plain);
    let colon = if basic { position(plain, ':') } else { -1 };
    let user, pass, has = http::basic_auth(req, decoded);
    assert(has == (colon >= 0));
    assert(!has || user == plain[..colon] && pass == plain[colon + 1..]);
    assert(starts_with(decoded, "kept"));

    var tail = value.len;
    while tail > rest && value[tail - 1] == '=' { tail--; }
    var token68 = tail > rest;
    for c in value[rest..tail] {
        let l = lower(c);
        if !(l >= 'a' && l <= 'z' || c >= '0' && c <= '9' || position("-._~+/", c) >= 0) { token68 = false; }
    }
    let token, bears = http::bearer(req);
    assert(bears == (good && same_text(value[..space], "Bearer") && token68));
    assert(!bears || token == value[rest..]);
    return 1;
}
