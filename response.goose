// An HTTP/1.1 response read from bytes as they arrive, for a program that
// drives its own socket, such as a proxy on the worker's loop: the caller
// feeds what it holds, and each call says how much of it was used and what
// it found. It makes no system call and holds at most one head, copied into
// its own storage. http.client reads its responses with it.
//
//   import http.response;
//
//   var rr = http::ResponseReader { .. };
//   let p = http::read_part(rr, held[used..]);   // RESPONSE_HEAD: rr.status
//   used += p.used;                              // RESPONSE_BODY: p.data
namespace http;

import std;
import message;

// The most a response head may take, its status line and fields with the
// blank line, and the most a chunk's line or the trailers may wait for in the
// caller's input.
let MAX_RESPONSE_HEAD = 8192;
// The most 1xx heads before the final one.
let MAX_INTERIM = 16;

// What read_part found. RESPONSE_MORE needs more bytes, after the used ones.
let RESPONSE_MORE = 0;
let RESPONSE_INTERIM = 1;
let RESPONSE_HEAD = 2;
let RESPONSE_BODY = 3;
let RESPONSE_END = 4;
let RESPONSE_ERROR = -1;

// One step of a response: what read_part or read_closed found, how many of
// the input's bytes it used, and for RESPONSE_BODY the piece, a view of the
// input; at RESPONSE_END of a chunked body, its trailer fields, each line
// ending in CRLF.
struct ResponsePart {
    kind: i32         = 0,
    used: i64         = 0,
    data: const u8[:] = "",
}

let STAGE_HEAD = 0;
let STAGE_INTERIM = 1;
let STAGE_BODY = 2;
let STAGE_DONE = 3;
let STAGE_FAILED = 4;

// One response's progress. Make a fresh one for each response; head_request
// says the request was HEAD, whose response has no body.
struct ResponseReader {
    head_request: bool = false,
    max_fields:   i64  = MAX_FIELDS,
    // The head's status code, 1xx for an interim head, and the x of HTTP/1.x.
    status: i64 = 0,
    minor:  i32 = 0,
    // The body's length from Content-Length, 0 for a response without one,
    // or -1 for a chunked body or one that ends with the connection.
    length: i64 = -1,
    // At RESPONSE_END: whether the connection may carry another request.
    keep_alive: bool = false,
    // The body's bytes as sent so far, chunk framing and trailers included.
    wire: i64 = 0,
    // At RESPONSE_ERROR: what was wrong.
    error:     const u8[:] = "",
    stage:     i32         = STAGE_HEAD,
    chunked:   bool        = false,
    close:     bool        = false,
    body:      BodyReader  = BodyReader.None,
    interim:   i64         = 0,
    count:     i64         = 0,
    fields_at: i64         = 0,
    // Where the head's next line to check starts; bytes before it are checked.
    line:  i64                     = 0,
    bytes: u8[..MAX_RESPONSE_HEAD] = [],
}

// The value of the head's field name, compared ignoring ASCII case, and
// whether it has it; the first, if it repeats. An interim head's fields last
// until the next read_part, the final head's as long as the reader.
fn header(r: const ResponseReader&, name: const u8[:]) -> const u8[:], bool {
    return field_in(head_fields(r), name);
}

// Calls F(name, value) for each of the head's fields, in order.
fn each_field<F>(r: const ResponseReader&) {
    let fields = head_fields(r);
    var pos = 0;
    while pos < fields.len {
        let n, v, next = field_at(fields, pos);
        F(n, v);
        pos = next;
    }
}

// The head's field lines, each ending in CRLF.
fn head_fields(r: const ResponseReader&) -> const u8[:] {
    guard r.line > r.fields_at else { return ""; }
    return r.bytes[r.fields_at..r.line];
}

fn fail_response(r: ResponseReader&, why: const u8[:]) -> ResponsePart {
    r.stage = STAGE_FAILED;
    r.error = why;
    return ResponsePart { kind: RESPONSE_ERROR, .. };
}

// Reads the next part of the response from input, the bytes the caller holds
// that no call has used: a head, interim or final, which it copies; a piece
// of the body, decoded if chunked; the end; RESPONSE_MORE once input holds
// no more of these; or RESPONSE_ERROR, after which it reads nothing. After
// the final head, call it again even with no input: a body without bytes
// still ends with RESPONSE_END. A chunk's line and the trailers wait whole in
// input, so the caller keeps room for MAX_RESPONSE_HEAD bytes. A 101 ends the
// response at its head, and the bytes after it are the new protocol's.
fn read_part(r: ResponseReader&, input: const u8[:]) -> ResponsePart {
    if r.stage == STAGE_INTERIM {
        r.bytes.clear();
        r.line = 0;
        r.count = 0;
        r.fields_at = 0;
        r.status = 0;
        r.stage = STAGE_HEAD;
    }
    if r.stage == STAGE_HEAD { return read_head(r, input); }
    if r.stage == STAGE_BODY {
        let p = read_body_part(r, input);
        r.wire += p.used;
        return p;
    }
    if r.stage == STAGE_DONE { return ResponsePart { kind: RESPONSE_END, .. }; }
    return ResponsePart { kind: RESPONSE_ERROR, .. };
}

// What the connection's end means, once read_part wants more: the end of a
// body that ends with the connection, or of one already read; any other
// response was cut short, RESPONSE_ERROR.
fn read_closed(r: ResponseReader&) -> ResponsePart {
    let raw = match r.body { Raw => true, None => true, _ => false };
    guard r.stage == STAGE_DONE || (r.stage == STAGE_BODY && raw) else {
        guard r.stage != STAGE_FAILED else { return ResponsePart { kind: RESPONSE_ERROR, .. }; }
        return fail_response(r, "closed early");
    }
    r.stage = STAGE_DONE;
    r.body = BodyReader.None;
    r.keep_alive = false;
    return ResponsePart { kind: RESPONSE_END, .. };
}

fn read_head(r: ResponseReader&, input: const u8[:]) -> ResponsePart {
    let start = r.bytes.len;
    let take = min(r.bytes.cap - start, input.len);
    r.bytes.append(input[..take]);
    let b = r.bytes[..];
    var end = 0;
    loop {
        let p = r.line;
        if p == 0 {
            let e = line_end(b, 0);
            guard e != 0 else { break; }
            guard e > 0 else { return fail_response(r, "status line"); }
            let line = b[..e - 2];
            guard line.len >= 12 && starts_with(line, "HTTP/1.") && ascii::is_digit(line[7]) && line[8] == ' ' &&
                  ascii::is_digit(line[9]) && ascii::is_digit(line[10]) && ascii::is_digit(line[11]) &&
                  (line.len == 12 || line[12] == ' ')
            else { return fail_response(r, "status line"); }
            let code = (line[9] - '0') as i64 * 100 + (line[10] - '0') as i64 * 10 + (line[11] - '0');
            guard code >= 100 && code < 600 else { return fail_response(r, "status line"); }
            r.status = code;
            r.minor = line[7] - '0';
            r.line = e;
            r.fields_at = e;
            continue;
        }
        guard p < b.len else { break; }
        if b[p] == '\r' {
            guard p + 1 < b.len else { break; }
            guard b[p + 1] == '\n' else { return fail_response(r, "field"); }
            end = p + 2;
            break;
        }
        // A token and a colon, then a value without control bytes but tab:
        // no whitespace before the colon, and no obsolete line folding.
        var q = p;
        while q < b.len && is_tchar(b[q]) { q++; }
        guard q < b.len else { break; }
        guard q > p && b[q] == ':' else { return fail_response(r, "field"); }
        let e = line_end(b, q);
        guard e != 0 else { break; }
        guard e > 0 else { return fail_response(r, "field"); }
        r.count++;
        guard r.count <= r.max_fields else { return fail_response(r, "too many fields"); }
        r.line = e;
    }
    if end == 0 {
        guard r.bytes.len < r.bytes.cap else { return fail_response(r, "head too long"); }
        return ResponsePart { kind: RESPONSE_MORE, used: take };
    }
    r.bytes.resize(end);
    let used = end - start;
    if r.status < 200 && r.status != 101 {
        let length, codings, why = framing(r);
        guard why.len == 0 else { return fail_response(r, why); }
        r.interim++;
        guard r.interim <= MAX_INTERIM else { return fail_response(r, "too many interim heads"); }
        r.stage = STAGE_INTERIM;
        return ResponsePart { kind: RESPONSE_INTERIM, used: used };
    }
    return final_head(r, used);
}

// The head's Content-Length, or -1, and how many transfer codings it lists,
// or what's wrong with them: what a proxy can't pass on unchanged (RFC 9112
// §6.3) is refused, both framings, a coding other than chunked, chunked twice
// or in HTTP/1.0, and lengths that differ. A close among a Connection field's
// options, in any head, rules out reuse.
fn framing(r: ResponseReader&) -> i64, i64, const u8[:] {
    let fields = head_fields(r);
    var length = -1;
    var codings = 0;
    var bad_length = false;
    var bad_coding = false;
    var pos = 0;
    while pos < fields.len {
        let name, value, next = field_at(fields, pos);
        pos = next;
        if same_name(name, "Content-Length") {
            each_split(value, ',') {
                let v = trim_ows(it);
                var digits = v.len > 0;
                for c in v { if !ascii::is_digit(c) { digits = false; } }
                let n, ok = parse_int(v);
                if !digits || !ok || (length >= 0 && n != length) { bad_length = true; }
                else { length = n; }
            };
        } else if same_name(name, "Transfer-Encoding") {
            each_split(value, ',') {
                if !same_name(trim_ows(it), "chunked") { bad_coding = true; }
                codings++;
            };
        } else if same_name(name, "Connection") {
            each_split(value, ',') { if same_name(trim_ows(it), "close") { r.close = true; } };
        }
    }
    if bad_length { return -1, 0, "content length"; }
    if bad_coding || codings > 1 || (codings > 0 && r.minor == 0) { return -1, 0, "transfer coding"; }
    if codings > 0 && length >= 0 { return -1, 0, "both framings"; }
    return length, codings, "";
}

// Frames the final head's body.
fn final_head(r: ResponseReader&, used: i64) -> ResponsePart {
    let length, codings, why = framing(r);
    guard why.len == 0 else { return fail_response(r, why); }
    r.stage = STAGE_BODY;
    r.chunked = false;
    let bodyless = r.head_request || r.status == 101 || r.status == 204 || r.status == 304;
    if bodyless {
        r.length = 0;
        r.body = BodyReader.None;
    } else if codings > 0 {
        r.length = -1;
        r.chunked = true;
        r.body = BodyReader.ChunkSize;
    } else if length >= 0 {
        r.length = length;
        r.body = if length > 0 { BodyReader.Length { left: length } } else { BodyReader.None };
    } else {
        r.length = -1;
        r.body = BodyReader.Raw;
    }
    let raw = match r.body { Raw => true, _ => false };
    r.keep_alive = r.minor > 0 && !r.close && r.status != 101 && !raw;
    return ResponsePart { kind: RESPONSE_HEAD, used: used };
}

fn read_body_part(r: ResponseReader&, input: const u8[:]) -> ResponsePart {
    var at = 0;
    loop {
        let ended = match r.body { None => true, _ => false };
        if ended {
            r.stage = STAGE_DONE;
            if at < input.len { r.keep_alive = false; }
            return ResponsePart { kind: RESPONSE_END, used: at };
        }
        // The trailers must end within MAX_RESPONSE_HEAD bytes, which a longer
        // input mustn't let past; read_body caps a chunk's line far shorter.
        let framing = match r.body { ChunkSize, ChunkEnd, ChunkTrailer => true, _ => false };
        let rest = if framing && input.len - at > MAX_RESPONSE_HEAD { input[at..at + MAX_RESPONSE_HEAD] } else { input[at..] };
        let d0, d1, s = read_body(rest, r.body);
        guard s != 400 else { return fail_response(r, "chunk"); }
        if s == INCOMPLETE {
            guard rest.len < MAX_RESPONSE_HEAD else { return fail_response(r, "trailers too long"); }
            return ResponsePart { kind: RESPONSE_MORE, used: at };
        }
        let done = match r.body { None => true, _ => false };
        if done && r.chunked {
            r.stage = STAGE_DONE;
            if at + d1 < input.len { r.keep_alive = false; }
            return ResponsePart { kind: RESPONSE_END, used: at + d1, data: rest[d0..d1 - 2] };
        }
        if d1 > d0 { return ResponsePart { kind: RESPONSE_BODY, used: at + d1, data: rest[d0..d1] }; }
        at += d1;
    }
}
