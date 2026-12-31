// HTTP/2 with prior knowledge (h2c, RFC 9113) on a connection a loop hands
// over: frames in, through HPACK, to the handler's events, one exchange per
// stream; and the handler's HTTP/1.1 response back out as HEADERS and DATA,
// under the flow-control windows, the streams taking turns. A listener with
// Config.h2c (or a Listener's h2c) gives its connections here, and an
// HTTP/1.1 one those that open with the preface. Nothing here
// makes a system call: the loop reads and writes, and calls h2_answer with
// what it read, as it calls answer for HTTP/1.1.
namespace http;

import std;
import message;
import hpack;
import h2frame;
import timers;
import mail;
import sys;

// The most streams a connection's H2Conn lists; Config.h2_max_streams is
// taken up to it.
let H2_STREAM_CAP = 256;
// The control frames a client may send in a burst, PING, SETTINGS, PRIORITY,
// and empty DATA and CONTINUATION, and how many a second it gets back,
// against floods of them (RFC 9113 §10.5). A WINDOW_UPDATE spends nothing: it
// gets no answer, costs less than a small request, and a client of small
// windows sends hundreds. The same for resets, the 2023 rapid reset attack:
// each the client sends, and each its errors made this side send for a stream
// not yet answered. Past either, the connection ends with ENHANCE_YOUR_CALM. h2load,
// nghttp, and curl spend one control frame a connection, their SETTINGS, and
// a client that leaves a page resets every stream it has open, up to
// H2_STREAM_CAP: the bursts allow 100 times the one, and twice the other
// (task 014.01, "Flood budgets").
let H2_CONTROL_BURST = 100;
let H2_CONTROL_RATE = 10;
let H2_RESET_BURST = 2 * H2_STREAM_CAP;
let H2_RESET_RATE = 32;
// CONTINUATION frames one header block may take past its HEADERS. The byte
// cap bounds gathered bytes, not frame count, and each fragment costs the
// same work whatever its payload (task 094.03); past the cap, ENHANCE_YOUR_CALM.
// 64 leaves room for blocks split near the frame size; an application that
// raises max_head far past the default can meet this cap first.
let H2_CONTINUATION_CAP = 64;
// About the most bytes that wait for a connection's socket under its one
// charge, BLOCKED_RESERVE: an answer that begins past them, as handlers woken
// while the socket is blocked write, is charged for itself (h2_answer). Woken
// handlers' answers to a client that reads wait here too on the ring, until its
// sends complete, so it's well above max_queued.
let H2_UNSENT: i64 = 1048576;
// The longest request, and its block, that field_block keeps for reuse;
// and how many it keeps besides the last: with it, enough for HttpArena's
// seven JSON URIs taken in turn.
let H2_REPLAY_HEAD = 256;
let H2_OLDER = 7;
let H2_REPLAY_BLOCK = 64;
// The same for h2_head's response heads: a file's head, with its ETag and
// Last-Modified, runs to some 280 bytes, and with the last, enough for
// HttpArena's 20 static files taken in turn.
let H2_KEPT_HEAD = 320;
let H2_KEPT_OLDER = 23;
// The older heads and requests are slots of a run of the spill pool, which
// grows as a connection keeps more of them: one whose heads don't vary keeps
// none, and one that keeps few holds little.
let H2_OLDER_HEAD_SLOT = H2_KEPT_HEAD + H2_REPLAY_BLOCK;
let H2_BEFORE_SLOT = H2_REPLAY_BLOCK + H2_REPLAY_HEAD;

// An h2c connection: its pool element, which the loop's slot points to
// (EpollConn.h2).
struct H2Conn {
    ours: H2Settings = H2Settings { .. },
    peer: H2Settings = H2Settings { .. },
    dec:  HpackTable = HpackTable { .. },
    enc:  HpackTable = HpackTable { .. },
    // What this side may still send, and what the client may.
    send_window: i64 = H2_INITIAL_WINDOW,
    recv_window: i64 = H2_INITIAL_WINDOW,
    // Received since the last WINDOW_UPDATE for the connection.
    taken: i64 = 0,
    // The highest stream the client opened, and the preface, read with this
    // side's SETTINGS sent.
    last_stream: i64  = 0,
    started:     bool = false,
    // A GOAWAY went out: no new streams.
    goaway: bool = false,
    // A DATA frame whose payload is still arriving: its stream, the bytes to
    // come with its padding, the padding, and whether END_STREAM ends it.
    data_stream: i64  = 0,
    data_left:   i64  = 0,
    data_pad:    i64  = 0,
    data_end:    bool = false,
    // A frame longer than the read buffer, other than DATA, gathered: a run
    // of the spill pool, and how much of it has arrived.
    big:     u8[:],
    big_got: i64 = 0,
    // A field block gathered from a HEADERS frame and its CONTINUATIONs: its
    // stream, whether the HEADERS ended the stream, whether it opened it,
    // whether it was a stream error, how many CONTINUATIONs it has taken, and
    // the bytes, a run of the spill pool.
    fb_stream:    i64  = 0,
    fb_end:       bool = false,
    fb_fresh:     bool = false,
    fb_broken:    bool = false,
    fb_fragments: i64  = 0,
    fb:           u8[:],
    // The flood budgets, and when they last grew. And the highest stream
    // this side reset: frames for a client stream at or below it that isn't
    // open are ignored, as frames in flight at a reset must be (§5.1). Those
    // for a stream below it that closed otherwise, or never opened, are
    // ignored too, as §5.1 lets an endpoint do for any closed stream, where
    // a record of each reset would grow with the streams.
    control:  i64 = H2_CONTROL_BURST,
    resets:   i64 = H2_RESET_BURST,
    refilled: i64 = 0,
    reset_to: i64 = 0,
    // The highest stream the client opened after a GOAWAY, which this side
    // dropped: frames for a client stream past last_stream and at or below
    // it are ignored (§6.8), and past it, are an idle stream's.
    dropped_to: i64 = 0,
    // The streams open, as indexes into the stream pool, and where the
    // scheduler's turn starts.
    streams: i32[..H2_STREAM_CAP] = [],
    turn:    i64                  = 0,
    // On the ring, whether the connection is in its loop's list of those with
    // more to write (pump_h2).
    again: bool = false,
    // The last response head or trailers whose block left enc as it found
    // it, with the block and enc.changes then: a head or trailers of the
    // same bytes take the block while the count holds (h2_head).
    replay_head:    u8[..H2_KEPT_HEAD]    = [],
    replay_block:   u8[..H2_REPLAY_BLOCK] = [],
    replay_changes: i64                   = -1,
    // The heads kept before it, while the count holds, and their blocks: a
    // run of the spill pool of up to H2_KEPT_OLDER slots, each a head and
    // then its block, H2_KEPT_HEAD bytes in. older_count of them, the
    // newest in the slot before older_next, which the oldest leaves first.
    older:            u8[:],
    older_head_lens:  i32[H2_KEPT_OLDER] = [0; H2_KEPT_OLDER],
    older_block_lens: i32[H2_KEPT_OLDER] = [0; H2_KEPT_OLDER],
    older_count:      i64                = 0,
    older_next:       i64                = 0,
    // The same for the last request whose block left dec as it found it: the
    // block, the request's method, path, and field lines, the lengths of the
    // first two, its content-length, and dec.changes then (field_block).
    seen_block:   u8[..H2_REPLAY_BLOCK] = [],
    seen_request: u8[..H2_REPLAY_HEAD]  = [],
    seen_method:  i64                   = 0,
    seen_path:    i64                   = 0,
    seen_length:  i64                   = -1,
    seen_changes: i64                   = -1,
    // And for those kept before it: the blocks and the requests, a run of
    // the spill pool as older is, each slot a block and then its request,
    // H2_REPLAY_BLOCK bytes in; their lengths, the requests' parts' lengths,
    // method, path, and all, and their content-lengths.
    before:            u8[:],
    before_block_lens: i32[H2_OLDER] = [0; H2_OLDER],
    before_methods:    i32[H2_OLDER] = [0; H2_OLDER],
    before_paths:      i32[H2_OLDER] = [0; H2_OLDER],
    before_ends:       i32[H2_OLDER] = [0; H2_OLDER],
    before_lengths:    i64[H2_OLDER] = [0; H2_OLDER],
    before_count:      i64           = 0,
    before_next:       i64           = 0,
    // Whether h2_answer wrote HEADERS or DATA, until the loop has queued or
    // sent them; whether some waited for the socket after the loop's last
    // turn (h2_moves); and how many of the bytes waiting were queued after
    // the last of them, all where none does. On the completion loop it can
    // be more than is left.
    wrote: bool = false,
    owes:  bool = false,
    // The sweep found a stream stalled for write_ms (h2_stalled): h2_answer
    // resets each still due.
    expire: bool = false,
    after:  i64  = 0,
}

// A stream, in the stream pool: its exchange, and what its frames left.
struct H2Stream<S> {
    id: i64 = 0,
    // The connection's slot in the loop's pool; and when a sweep first found
    // the stream blocked (h2_blocked) since it last wrote DATA, or -1, beside
    // the window that DATA spends.
    slot:        i64 = -1,
    stalled_at:  i64 = -1,
    send_window: i64 = 0,
    recv_window: i64 = 0,
    taken:       i64 = 0,
    // END_STREAM came from the client, or went to it.
    remote_closed: bool = false,
    local_closed:  bool = false,
    headers_sent:  bool = false,
    // REQUEST was called, and whether the body is still being gathered for
    // it, as HTTP/1.1 gathers one that fits in the read buffer.
    called:    bool = false,
    gathering: bool = false,
    // END is owed, after the body held while the exchange waited.
    end_owed: bool = false,
    // content-length, or -1, and the body's bytes so far.
    length:   i64 = -1,
    received: i64 = 0,
    // While gathering, the request's method, target, and field lines, end
    // to end, which REQUEST's Request points into.
    method_len: i64 = 0,
    target_len: i64 = 0,
    rq:         u8[:],
    // The response's head while begin keeps it open, and once HEADERS went,
    // its trailer lines, which carry END_STREAM in place of the body's last
    // frame; DATA waiting for window from out_at on, with END_STREAM after it
    // where out_end; the body gathered or held while the exchange waits; and
    // the request's trailers, held.
    head:     u8[:],
    out:      u8[:],
    out_at:   i64  = 0,
    out_end:  bool = false,
    held:     u8[:],
    trailers: u8[:],
    x:        Exchange<S>,
}

// The settings this side sends, from cfg.
fn h2_settings_of(cfg: const Config&) -> H2Settings {
    return H2Settings {
        enable_push:            false,
        max_concurrent_streams: clamp(cfg.h2_max_streams, 1, H2_STREAM_CAP),
        initial_window_size:    clamp(cfg.h2_stream_window, 0, H2_MAX_WINDOW),
        max_header_list_size:   cfg.max_head,
        no_rfc7540_priorities:  true,
        ..
    };
}

// A new connection's state, for the loop to put in its pool at accept.
fn h2_conn(cfg: const Config&, now: i64) -> H2Conn {
    return H2Conn { ours: h2_settings_of(cfg), recv_window: H2_INITIAL_WINDOW, refilled: now, .. };
}

// Whether a connection holds nothing a client has begun: no stream, and no
// frame or field block half read. Such a one may give way at max_conns.
fn h2_calm(h: const H2Conn&) -> bool {
    return h.streams.len == 0 && h.fb_stream == 0 && h.big.len == 0 && h.data_left == 0;
}

// A new stream's state, which the loop makes once and h2_answer copies for
// each stream: a literal made for each stream costs several copies of its
// bytes, about 5% of a single small response's cycles on h2c.
fn h2_blank<S>(fresh: const S&) -> H2Stream<S> {
    return H2Stream<S> { x: Exchange<S> { state: fresh, .. }, .. };
}

// The key of a stream's later: in place of a connection's slot, its index in
// the stream pool, past every slot and the worker's, so each stream has a
// live entry in the box of its own, and a number of its own (decisions, "An
// h2 stream is an exchange"), drawn only where it can wait, with a box. A
// connection's key gives index -1 or less.
fn h2_key(max_conns: i64, index: i64, boxed: bool) -> u64 {
    let base = later_base(max_conns + 1 + index);
    return if boxed { base | next_number(h2_numbers, index) } else { base };
}
fn h2_key_index(max_conns: i64, key: u64) -> i64 { later_slot(key) - max_conns - 1 }

// Whether a stream at index can have a key: below the 20 bits of a key's
// slot, and below HTTP/3's streams.
fn h2_keyed(max_conns: i64, index: i64) -> bool { max_conns + 1 + index < h3_first }

// The live entries a loop's box keeps for streams, past the connections' and
// the worker's: one for each stream its connections may have open at once,
// as many as keys reach, less HTTP/3's. Every listener may speak h2: an
// HTTP/1.1 one takes h2c by prior knowledge.
fn h2_live_keys(cfg: const Config&) -> i64 { min(h2_wanted_keys(cfg), stream_slots(cfg) - h3_live_keys(cfg)) }

fn h2_wanted_keys(cfg: const Config&) -> i64 { cfg.max_conns * clamp(cfg.h2_max_streams, 1, H2_STREAM_CAP) }

// Whether stream st waits for a message to key.
fn h2_waits_for(st, key: u64) -> bool {
    return st.id > 0 && mail_kind(st.x.stream, key) != NO_EVENT;
}

// Gives back what the connection holds: its streams, with CLOSED to each
// handler owed a call, its runs, and its pool element. The loop calls it as
// the connection closes.
fn h2_release<S, H>(h: H2Conn&, streams: H2Stream<S>[>..]&, spill: u8[>..]&, fd: i32) {
    let open = h.streams;
    for k in open {
        let st .= streams[k];
        h2_abandon(st, fd, 0, H);
        h2_free(st, spill);
        streams.free(k);
    }
    h.streams.clear();
    if h.big.len > 0 { spill.free_slice(h.big); }
    if h.fb.len > 0 { spill.free_slice(h.fb); }
    if h.older.len > 0 { spill.free_slice(h.older); }
    if h.before.len > 0 { spill.free_slice(h.before); }
    h.big = h.big[..0];
    h.fb = h.fb[..0];
    h.older = h.older[..0];
    h.before = h.before[..0];
    hpack_free(h.dec);
    hpack_free(h.enc);
}

// Whether h's connection waits for its handlers alone, as far as its streams
// say: one waits (later), and none holds DATA for a window. With nothing
// unsent, the sweep then leaves it to later's limit.
fn h2_waits<S>(h: const H2Conn&, streams: H2Stream<S>[>..]&) -> bool {
    var waits = false;
    for k in h.streams {
        if streams[k].out.len > 0 { return false; }
        waits = waits || streams[k].x.stream.waiting;
    }
    return waits;
}

// Whether stream st would be offered MORE with window to send: a response
// begun with begin, once the request's body has ended or was dropped
// (schedule).
inline fn h2_offers_more(st) -> bool {
    return st.called && st.x.stream.open && !st.x.stream.waiting && (st.remote_closed || st.x.skip) &&
           st.held.len == 0 && !st.local_closed;
}

// Whether flow control holds stream st of h's connection: DATA waits, or
// MORE would be offered, and the stream's window or the connection's is
// spent. One that waits with nothing unsent has its own limit.
inline fn h2_blocked(h: const H2Conn&, st) -> bool {
    return min(st.send_window, h.send_window) <= 0 && (st.out.len > 0 || h2_offers_more(st));
}

// Marks when the sweep finds each of h's streams blocked, and clears it for
// one that isn't. Returns whether one has been blocked since write_ms ago, at
// each sweep, with no DATA of its own written: a stalled response, which
// h2_answer then resets (expire), as HTTP/1.1's write_ms closes the connection of a client
// that doesn't read. While h's socket is blocked, the loop reads nothing from
// it, so credit the client gave may wait there unseen. That time, since the
// last sweep, isn't the client's, and moves each mark on: blocked says so, with
// next_sweep when this one was due. So a client whose socket is blocked at every
// sweep keeps its streams.
fn h2_stalled<S>(h: H2Conn&, streams: H2Stream<S>[>..]&, now: i64, write_ms: i64, blocked: bool, next_sweep: i64) -> bool {
    let unseen = if blocked { now - next_sweep + 1000 } else { 0 };
    var due = false;
    for k in h.streams {
        let st .= streams[k];
        if !h2_blocked(h, st) { st.stalled_at = -1; }
        else if st.stalled_at < 0 { st.stalled_at = now; }
        else if unseen > 0 { st.stalled_at += unseen; }
        else if now - st.stalled_at >= write_ms { due = true; }
    }
    if due { h.expire = true; }
    return due;
}

// Counts output queued behind the had bytes that wait for connection c's
// socket, total with it. Returns whether it's control frames that end what
// h2_waits gives c, which then has idle_ms from here, as a stream's move
// does: its deadline may have passed.
fn h2_queued<S, C>(c: C&, h: H2Conn&, streams: H2Stream<S>[>..]&, had: i64, total: i64) -> bool {
    let response = h.wrote;
    h.wrote = false;
    guard total > had else { return false; }
    h.after = if response { 0 } else { min(h.after, had) + total - had };
    return had == 0 && !response && c.state == OPEN && h2_waits(h, streams);
}

// Whether a loop's turn on h's connection restarts its idle_ms. left is what
// waits for the socket after it, took whether the socket took any, and moved
// whether a stream moved (h2_answer). While a response's frames wait, only
// what the socket takes counts, up to the last of them: the handler can go on
// writing, and the client sending, without it. The turn that wrote the first
// of them to wait moved.
fn h2_moves(h: H2Conn&, left: i64, took: bool, moved: bool) -> bool {
    let owed = h.owes;
    h.owes = left > h.after;
    return if owed { took } else { moved };
}

// Grows run, a run of spill in slots of size bytes, to hold slot k, at most
// cap slots: to twice its slots, or k + 1, whichever is more.
fn h2_slot(spill: u8[>..]&, run: u8[:]&, k: i64, size: i64, cap: i64) {
    guard (k + 1) * size > run.len else { return; }
    run = spill.realloc_slice(run, min(max(2 * run.len / size, k + 1), cap) * size);
}

// Ends a wait that no WAKE or TIMEOUT ends, as its stream closes or its
// handler answers; the retire after it gives back its timer and sockets.
fn h2_unwait(s: Stream&) { s.waiting = false; }

// Calls H with CLOSED for stream st, if it was owed another call, with
// status, the refusal the loop writes in the handler's place, or 0.
fn h2_abandon<S, H>(st: H2Stream<S>&, fd: i32, status: i32) {
    let x .= st.x;
    let owed = st.called && (x.stream.open || x.stream.waiting || (!st.remote_closed && !x.answered) || st.end_owed);
    h2_unwait(x.stream);
    retire(x.stream);
    guard owed else { return; }
    var sink: u8[>..] = [];
    let none = Request { .. };
    x.stream.timer = Handle { slot: OVER, gen: 0 };
    H(Event { kind: CLOSED, req: none, data: "", whole: false, trailers: "", status: status }, &x.state,
      Reply { buf: sink, common: "", keep_alive: x.keep_alive, minor: H2_MINOR, head: x.head, stream: x.stream,
              fd: fd });
    x.stream.timer = Handle { .. };
    x.stream.open = false;
}

// Gives back a stream's runs and timer; the caller frees its pool element.
fn h2_free<S>(st: H2Stream<S>&, spill: u8[>..]&) {
    drop_timer(st.x.stream);
    h2_unwait(st.x.stream);
    retire(st.x.stream);
    if st.rq.len > 0 { spill.free_slice(st.rq); }
    if st.head.len > 0 { spill.free_slice(st.head); }
    if st.out.len > 0 {
        release_held(st.slot, st.out.len);
        spill.free_slice(st.out);
    }
    if st.held.len > 0 {
        release_held(st.slot, st.held.len);
        spill.free_slice(st.held);
    }
    if st.trailers.len > 0 { spill.free_slice(st.trailers); }
    st.rq = st.rq[..0];
    st.head = st.head[..0];
    st.out = st.out[..0];
    st.held = st.held[..0];
    st.trailers = st.trailers[..0];
    st.id = 0;
    st.slot = -1;
}

// Where find_any stops a field name of h2's: a byte that isn't a token
// character, or is uppercase.
let H2_NAME_END = h2_name_end_set();

fn h2_name_end_set() -> ByteSet {
    var m = [false; 256];
    for i in 256 { m[i] = !is_tchar(i as u8) || i >= 'A' && i <= 'Z'; }
    return byte_set(m);
}

// Whether a request's field name, not a pseudo-field, is one HTTP/2 allows: a
// token (RFC 9110 §5.1), which field_at relies on, without uppercase
// (§8.2.1), and none of the fields of HTTP/1.1's connection (§8.2.2).
fn h2_name_ok(name: const u8[:]) -> bool {
    guard name.len > 0 && find_any(name, H2_NAME_END) < 0 else { return false; }
    return name != "connection" && name != "keep-alive" && name != "proxy-connection" &&
           name != "transfer-encoding" && name != "upgrade";
}

// Where find_any stops a field value of h2's: a control byte other than tab.
let H2_VALUE_END = h2_value_end_set();

fn h2_value_end_set() -> ByteSet {
    var m = [false; 256];
    for i in 256 { m[i] = i < 32 && i != '\t' || i == 127; }
    return byte_set(m);
}

// Whether a field value is one this server takes: no whitespace at either
// end (§8.2.1), and no control byte but tab, as parse has it. HTTP/2 itself
// forbids only NUL, CR, and LF.
fn h2_value_ok(value: const u8[:]) -> bool {
    guard value.len > 0 else { return true; }
    guard find_any(value, H2_VALUE_END) < 0 else { return false; }
    let a = value[0];
    let z = value[value.len - 1];
    return a != ' ' && a != '\t' && z != ' ' && z != '\t';
}

// Whether a request's :method and :path, as HTTP/1.1's request line has
// them (parse): a token, and visible ASCII with whole escapes, from '/' or
// "*" for OPTIONS (§8.3.1). Not for a CONNECT, which has no :path.
fn h2_request_ok(method: const u8[:], path: const u8[:]) -> bool {
    guard method.len > 0 else { return false; }
    for c in method { guard is_tchar(c) else { return false; } }
    for c in path { guard c > ' ' && c < 0x7f else { return false; } }
    return escapes_ok(path) && (path[0] == '/' || path == "*" && method == "OPTIONS");
}

// How many of a response head's line ends h2_head_block keeps from its
// search for the blank line; it searches again for any past them.
let H2_HEAD_LINES = 16;

// Appends the HPACK of the HTTP/1.1 response head at text's front, its status
// line and field lines, through enc, once the head is whole: the fields'
// names lowercased in text itself, and those of HTTP/1.1's connection
// dropped (§8.2.2). Returns the head's length with its blank line, or -1,
// with nothing appended, while the head isn't whole, as begin's isn't until
// its first send: a field can't be taken back from the table.
fn h2_head_block(enc: HpackTable&, fb: u8[>..]&, text: u8[:]) -> i64 {
    var ends: i32[..H2_HEAD_LINES] = [];
    var start = 0;
    var at = 0;
    loop {
        let nl = position(text[at..], '\n');
        guard nl >= 0 else { return -1; }
        let e = at + nl;
        at = e + 1;
        guard e > start && text[e - 1] == '\r' else { continue; }
        if e - 1 == start { break; }
        if ends.len < H2_HEAD_LINES { ends.push((e - 1) as i32); }
        start = at;
    }
    let size = at;
    hpack_begin(enc, fb);
    let line = if ends.len > 0 { text[..ends[0] as i64] } else { text[..0] };
    var status: i32 = 500;
    if line.len >= 12 && ascii::is_digit(line[9]) && ascii::is_digit(line[10]) && ascii::is_digit(line[11]) {
        let d0: i32 = line[9] - '0';
        let d1: i32 = line[10] - '0';
        let d2: i32 = line[11] - '0';
        status = d0 * 100 + d1 * 10 + d2;
    }
    var digits: u8[..3] = [];
    format(digits, status);
    hpack_encode(enc, fb, ":status", digits);
    h2_field_lines(enc, fb, text, line.len + 2, size, ends, 1);
    return size;
}

// Appends the HPACK of the field lines of text[pos0..size], which ends with
// a blank line, through enc: the names lowercased in text itself, and those
// of HTTP/1.1's connection dropped (§8.2.2). ends[i0..], where it reaches,
// holds the lines' ends from pos0 on, and the rest are searched for.
inline fn h2_field_lines(enc: HpackTable&, fb: u8[>..]&, text: u8[:], pos0: i64, size: i64, ends: const i32[:], i0: i64) {
    var i = i0;
    var pos = pos0;
    while pos < size - 2 {
        let cr = if i < ends.len { ends[i] as i64 } else { pos + find(text[pos..], "\r\n") };
        i++;
        let l = text[pos..cr];
        pos = cr + 2;
        let colon = position(l, ':');
        if colon <= 0 { continue; }
        let name = l[..colon];
        for &c in name { if c >= 'A' && c <= 'Z' { c += 32; } }
        if name == "connection" || name == "keep-alive" || name == "proxy-connection" ||
           name == "transfer-encoding" || name == "upgrade" { continue; }
        let how = if h2_per_response(name) { HPACK_NO_INDEX } else { HPACK_INDEX };
        hpack_encode(enc, fb, name, trim(l[colon + 1..]), how);
    }
}

// Whether a response field's value tells one response from another: an
// entry for it would push out those that repeat, and change the table,
// which ends h2_head's reuse of a block. Date is indexed: it changes once a
// second, and every response then repeats it.
inline fn h2_per_response(name: const u8[:]) -> bool {
    return name == "etag" || name == "content-length" || name == "last-modified";
}

// Writes a response's trailer lines, which end with a blank line, as
// HEADERS with END_STREAM on stream id, their block in fb.
fn h2_write_trailers(h: H2Conn&, spill: u8[>..]&, out: u8[>..]&, fb: u8[>..]&, id: i64, lines: u8[:]) {
    fb.clear();
    // Lines that start as a head does could take a kept head's block.
    if starts_with(lines, "HTTP/") { h2_trailer_block(h.enc, fb, lines); } else { h2_head(h, spill, fb, lines, true); }
    h2_write_headers(out, id, fb, true, h.peer.max_frame_size);
}

// Appends the HPACK of trailer lines, which end with a blank line, through
// enc, as h2_head_block does a head's field lines. Returns lines.len.
fn h2_trailer_block(enc: HpackTable&, fb: u8[>..]&, lines: u8[:]) -> i64 {
    hpack_begin(enc, fb);
    h2_field_lines(enc, fb, lines, 0, lines.len, [], 0);
    return lines.len;
}

// h2_head_block through h.enc, or h2_trailer_block for trailers that don't
// start with "HTTP/", as every head does; but a head or trailers of the same
// bytes as ones h kept take their kept block, while enc is as the blocks
// left it: the last first, as cheaply as when it was the only one kept, then
// the older, which h keeps in a run of spill.
fn h2_head(h: H2Conn&, spill: u8[>..]&, fb: u8[>..]&, text: u8[:], trailers: bool = false) -> i64 {
    let n = h.replay_head.len;
    let valid = h.enc.changes == h.replay_changes;
    if n > 0 && valid && text.len >= n && text[..n] == h.replay_head {
        fb.append(h.replay_block);
        return n;
    }
    if valid {
        for i in 1..h.older_count + 1 {
            var k = h.older_next - i;
            if k < 0 { k += H2_KEPT_OLDER; }
            let o: i64 = h.older_head_lens[k];
            let m = k * H2_OLDER_HEAD_SLOT;
            if text.len >= o && text[..o] == h.older[m..m + o] {
                let b = m + H2_KEPT_HEAD;
                fb.append(h.older[b..b + h.older_block_lens[k]]);
                return o;
            }
        }
    }
    // Copied before h2_head_block lowercases the names in text.
    var held: u8[..H2_KEPT_HEAD] = [];
    held.append(text[..min(text.len, H2_KEPT_HEAD)]);
    let changes = h.enc.changes;
    let mark = fb.len;
    let size = if trailers { h2_trailer_block(h.enc, fb, text) } else { h2_head_block(h.enc, fb, text) };
    guard size >= 0 && size <= H2_KEPT_HEAD && h.enc.changes == changes && fb.len - mark <= H2_REPLAY_BLOCK else {
        return size;
    }
    if !valid {
        h.older_count = 0;
        h.older_next = 0;
    } else if n > 0 {
        let k = h.older_next;
        h.older_next = if k + 1 == H2_KEPT_OLDER { 0 } else { k + 1 };
        h.older_count = min(h.older_count + 1, H2_KEPT_OLDER);
        h2_slot(spill, h.older, k, H2_OLDER_HEAD_SLOT, H2_KEPT_OLDER);
        let m = k * H2_OLDER_HEAD_SLOT;
        h.older[m..m + n].move_from(h.replay_head[..]);
        h.older_head_lens[k] = n as i32;
        let b = h.replay_block.len;
        h.older[m + H2_KEPT_HEAD..m + H2_KEPT_HEAD + b].move_from(h.replay_block[..]);
        h.older_block_lens[k] = b as i32;
    }
    h.replay_head.clear();
    h.replay_head.append(held[..size]);
    h.replay_block.clear();
    h.replay_block.append(fb[mark..]);
    h.replay_changes = changes;
    return size;
}

// Answers what connection c, an h2c one in slot, has in rbuf[..rlen], into
// wbuf, as answer does for HTTP/1.1, and moves the rest of rbuf to its
// front: frames in, the handler called for each stream's events, and the
// streams' output written while wbuf is under limit: cfg.write_buffer on
// epoll, and what cfg.h2_pass leaves on the completion loop. Once wbuf holds
// hold bytes, frames that can bring an answer, HEADERS and DATA, wait in rbuf.
// An answer that begins all the same, as at WAKE, is stored and charged as what
// a window holds is (hold_back) once wbuf holds store: what H2_UNSENT leaves of
// what waits for the socket. wake, unless
// its kind is NO_EVENT, is a WAKE or TIMEOUT for stream wake_at, which
// stopped waiting. A connection error writes GOAWAY and leaves c CLOSING.
// Before a stream holds n bytes more, of a response for its client's windows
// or of a request's body, FITS(slot, n)
// makes room for them in the worker's budget. It may close other connections,
// with their handlers' CLOSED, since no call of H is under way then, and all
// that this one reads after is its own. Where it returns false, this
// connection is the one to go: its streams have ended, and c is left
// DRAINING, for the loop to reset with nothing more sent.
// Returns the bytes left in rbuf, whether wbuf filled with output still to
// write, and whether a stream moved: the preface, a HEADERS frame's or a
// DATA payload's bytes taken, or a HEADERS or DATA frame written (h.wrote).
// Only that, or what the socket takes (h2_moves), moves the connection's
// deadline: control frames, CONTINUATIONs, and output queued behind a closed
// window don't. The worker's scratch, which this reuses: bout, the handler's
// response; bfields and bpseudo, the request's field lines and its
// pseudo-fields' values; bcookie, its cookies joined; bhuff, HPACK's
// Huffman-decoded strings; and bfb, a field block to send. A new stream
// starts as a copy of blank, the loop's h2_blank.
//
// FITS brings the loop's state, about 25 more arguments, to each function here
// that may reach it. So those that every request goes through are inline fns,
// and what Goose can't inline, a call that takes a function value, H or a
// block, is in a function of its own (decode, abandon_stream) (task 102).
fn h2_answer<S, H, FITS, C>(c: C&, slot: i64, h: H2Conn&, streams: H2Stream<S>[>..]&, spill: u8[>..]&,
                            rbuf:    u8[:], rlen: i64, wbuf: u8[>..]&, limit: i64, hold: i64, store: i64, bout: u8[>..]&, bfields: u8[>..]&,
                            bpseudo: u8[>..]&, bcookie: u8[>..]&, bhuff: u8[>..]&, bfb: u8[>..]&,
                            common:  const u8[:],
                            cfg:     const Config&, blank: const H2Stream<S>&, stopping: bool, now: i64, wake: const Event&,
                            wake_at: i64) -> i64, bool, bool {
    var off = 0;
    var dead = false;
    var streamed = false;
    var closed_now = 0;
    let max_frame = h.ours.max_frame_size;
    let gone = Request { .. };

    // The budgets grow back with time.
    let grown = now - h.refilled;
    if grown >= 1000 / H2_CONTROL_RATE {
        h.control = min(H2_CONTROL_BURST, h.control + grown * H2_CONTROL_RATE / 1000);
        h.resets = min(H2_RESET_BURST, h.resets + grown * H2_RESET_RATE / 1000);
        h.refilled = now;
    }

    // Ends the connection with a GOAWAY of code, and CLOSED to the handlers
    // owed a call.
    fn conn_error(code: u32) {
        guard !dead else { return; }
        dead = true;
        h2_write_goaway(wbuf, h.last_stream, code);
        h.goaway = true;
        h2_release(h, streams, spill, c.fd, H);
        c.state = CLOSING;
        off = rlen;
    }

    // The worker's budget has no room for what stream k would hold, and this
    // connection is the one to go: its streams end here, so that what they
    // hold is free at once, with CLOSED to the handlers owed a call. One that
    // has answered on k is owed none, not even for an END still to come.
    fn overrun(k: i64) {
        dead = true;
        h.goaway = true;
        if streams[k].x.answered { streams[k].end_owed = false; }
        h2_release(h, streams, spill, c.fd, H);
        c.state = DRAINING;
        off = rlen;
    }

    // Spends a unit of a budget, and ends the connection when it's spent.
    fn spend_control() {
        h.control--;
        if h.control < 0 { conn_error(H2_ENHANCE_YOUR_CALM); }
    }

    fn spend_reset() {
        h.resets--;
        if h.resets < 0 { conn_error(H2_ENHANCE_YOUR_CALM); }
    }

    // Resets may come out of id order. One of an idle stream, past
    // last_stream, isn't kept: frames there keep their errors.
    fn remember_reset(id: i64) {
        if id > h.reset_to && id <= h.last_stream { h.reset_to = id; }
    }

    // Whether id is idle: an even one, as this side opens none; or past the
    // last stream the client opened, and not one it opened after a GOAWAY,
    // or closed by opening one (§5.1.1), whose frames this side ignores
    // (§6.8).
    fn idle_stream(id: i64) -> bool {
        return (id > h.last_stream && id > h.dropped_to) || !h2_client_stream(id);
    }

    // Whether frames for id, a client stream not open and at or below
    // last_stream, are ignored.
    fn was_reset(id: i64) -> bool {
        return id <= h.reset_to;
    }

    // The pool index of stream id, or -1 for one not open.
    fn stream_at(id: i64) -> i64 {
        for k in h.streams { if streams[k].id == id { return k; } }
        return -1;
    }

    // Closes stream k: its pool element and its place in the list.
    fn close_stream(k: i64) {
        h2_free(streams[k], spill);
        var at = 0;
        while at < h.streams.len && h.streams[at] != k { at++; }
        if at < h.streams.len { h.streams.remove_at(at); }
        streams.free(k);
        closed_now++;
    }

    // A stream error: RST_STREAM with code, CLOSED to its handler if it was
    // owed a call, and the stream closed.
    fn reset(k: i64, code: u32) {
        let st .= streams[k];
        h2_write_rst_stream(wbuf, st.id, code);
        remember_reset(st.id);
        h2_abandon(st, c.fd, 0, H);
        close_stream(k);
    }

    // A stream error the client caused: a reset that spends what the
    // client's own RST_STREAM would.
    fn fault(k: i64, code: u32) {
        let answered = streams[k].x.answered;
        reset(k, code);
        if !answered { spend_reset(); }
    }

    // The same for stream id, which isn't open.
    fn fault_unopened(id: i64, code: u32) {
        h2_write_rst_stream(wbuf, id, code);
        remember_reset(id);
        spend_reset();
    }

    // DATA frames for st, as many as the windows and data allow; the last
    // with END_STREAM when end and all of data went, unless trailers carry
    // it. Returns what went.
    fn data_frames(st: H2Stream<S>&, data: const u8[:], end: bool) -> i64 {
        let fin = end && st.head.len == 0;
        var at = 0;
        loop {
            // A SETTINGS reduction can leave a window negative (RFC 9113
            // §6.9.2); clamp the length so the slice never sees it, and an
            // empty final DATA with END_STREAM still goes (§6.9.1).
            let n = max(0, min(min(data.len - at, h.peer.max_frame_size), min(st.send_window, h.send_window)));
            let last = end && at + n == data.len;
            guard n > 0 || (fin && data.len == at) else { return at; }
            h2_write_data(wbuf, st.id, data[at..at + n], last && fin);
            h.wrote = true;
            st.stalled_at = -1;
            at += n;
            st.send_window -= n;
            h.send_window -= n;
            if last { return at; }
            if at == data.len { return at; }
        }
    }

    // The response's end: its trailers, if it has any, as HEADERS with
    // END_STREAM, encoded now so that the HPACK table's changes reach the
    // client in the order they were made. Then the stream closes once the
    // client's END_STREAM has come, and if it hasn't, the rest of the body
    // isn't wanted (§8.1).
    fn local_end(k: i64) {
        let st .= streams[k];
        // close_stream frees them.
        if st.head.len > 0 {
            h2_write_trailers(h, spill, wbuf, bfb, st.id, st.head);
            h.wrote = true;
        }
        st.local_closed = true;
        if st.remote_closed {
            close_stream(k);
            return;
        }
        h2_write_rst_stream(wbuf, st.id, H2_NO_ERROR);
        remember_reset(st.id);
        close_stream(k);
    }

    // Holds data that stream k's windows don't allow until they do, or that
    // begins past store until the socket has room, behind what it holds
    // already. Apart from queue, which every response with a body goes through.
    fn hold_back(k: i64, data: const u8[:], end: bool) {
        let st .= streams[k];
        let rest = st.out.len - st.out_at;
        if rest == 0 {
            if st.out.len > 0 {
                release_held(slot, st.out.len);
                spill.free_slice(st.out);
                st.out = st.out[..0];
            }
            guard FITS(slot, data.len) else {
                overrun(k);
                return;
            }
            st.out = spill.alloc_slice(data.len);
            st.out.move_from(data);
            // It has idle_ms from here: the deadline may have passed while the stream waited.
            streamed = true;
            st.out_at = 0;
            st.out_end = end;
            return;
        }
        // In the place of what went. The run's whole length is charged until
        // then.
        let more = rest + data.len - st.out.len;
        if more > 0 {
            guard FITS(slot, more) else {
                overrun(k);
                return;
            }
        }
        if st.out_at > 0 {
            st.out[..rest].move_from(st.out[st.out_at..]);
            st.out_at = 0;
        }
        st.out = spill.realloc_slice(st.out, rest + data.len);
        if more < 0 { release_held(slot, -more); }
        st.out[rest..].move_from(data);
        st.out_end = st.out_end || end;
    }

    // Queues body bytes for stream k's DATA, written now as far as the
    // windows allow, with END_STREAM after them where end.
    fn queue(k: i64, data: const u8[:], end: bool) {
        let st .= streams[k];
        guard !st.local_closed else { return; }
        var sent = 0;
        // An empty end costs wbuf a frame's head alone, and isn't stored.
        if st.out.len - st.out_at == 0 && (wbuf.len < store || data.len == 0) {
            sent = data_frames(st, data, end);
            if sent == data.len {
                if end { local_end(k); }
                return;
            }
        }
        hold_back(k, data[sent..], end);
    }

    // A whole response head, in bfb, and the body bytes after it: HEADERS,
    // with END_STREAM where the response ended with no body and no
    // trailers, then DATA.
    fn head_done(k: i64, body: const u8[:], ended: bool) {
        let st .= streams[k];
        h2_write_headers(wbuf, st.id, bfb, ended && body.len == 0 && st.head.len == 0, h.peer.max_frame_size);
        h.wrote = true;
        st.headers_sent = true;
        if ended && body.len == 0 {
            local_end(k);
            return;
        }
        queue(k, body, ended);
    }

    // Holds a response's trailer lines in st.head, idle once its HEADERS
    // go, for local_end.
    fn hold_trailers(st: H2Stream<S>&, lines: const u8[:]) {
        st.head = spill.alloc_slice(lines.len);
        st.head.move_from(lines);
    }

    // Turns what the handler wrote into stream k's output: the HTTP/1.1
    // head into HEADERS, once it's whole, and the rest into DATA, with
    // END_STREAM once the response has ended, or its trailers, which end
    // leaves after the body, into HEADERS after the DATA. The head's names
    // are lowercased in bytes.
    inline fn emit(k: i64, bytes: u8[:]) {
        let st .= streams[k];
        var cut = bytes.len;
        match st.x.stream.framing {
            Trailers t => {
                st.x.stream.framing = Framing.Close;
                cut = t.at;
            },
            _ => {},
        }
        guard !st.local_closed else { return; }
        // Ended by http::cut: reset, so the client doesn't take what went
        // for the whole response. The handler ended the exchange, so an END
        // it's owed goes, rather than become CLOSED.
        if st.x.stream.framing == Framing.Cut {
            st.end_owed = false;
            reset(k, H2_INTERNAL_ERROR);
            return;
        }
        let ended = !st.x.stream.open;
        if st.headers_sent {
            if cut < bytes.len { hold_trailers(st, bytes[cut..]); }
            queue(k, bytes[..cut], ended);
            return;
        }
        if st.head.len == 0 {
            bfb.clear();
            let size = h2_head(h, spill, bfb, bytes[..cut]);
            if size >= 0 {
                if cut < bytes.len { hold_trailers(st, bytes[cut..]); }
                head_done(k, bytes[size..cut], ended);
                return;
            }
            // begin's head, open until the first send.
            if cut > 0 {
                st.head = spill.alloc_slice(cut);
                st.head.move_from(bytes[..cut]);
            }
            return;
        }
        let had = st.head.len;
        st.head = spill.realloc_slice(st.head, had + cut);
        st.head[had..].move_from(bytes[..cut]);
        bfb.clear();
        let size = h2_head_block(h.enc, bfb, st.head);
        guard size >= 0 else { return; }
        // The head leaves the stream before head_done, which may close it.
        let text = st.head;
        st.head = st.head[..0];
        if cut < bytes.len { hold_trailers(st, bytes[cut..]); }
        head_done(k, text[size..], ended);
        spill.free_slice(text);
    }

    // Calls H for ev on stream k, and turns what it wrote into frames.
    // Returns whether it wrote anything.
    fn call(k: i64, ev: Event) -> bool {
        // bout is empty between calls; it's cleared after the call, once
        // nothing of ev, which the checker can't tell from bout, is used.
        let st .= streams[k];
        let was_open = st.x.stream.open;
        st.x.stream.moved = false;
        H(ev, &st.x.state, Reply { buf: bout, common: common, keep_alive: st.x.keep_alive, minor: H2_MINOR,
                                   head: st.x.head, stream: st.x.stream, fd: c.fd });
        let wrote = bout.len > 0;
        // retire gives the timer back now, so that another stream's wait in
        // this pass can have it.
        if (wrote || was_open) && st.x.stream.waiting && !st.x.stream.open { h2_unwait(st.x.stream); }
        retire(st.x.stream);
        if !st.x.answered && !st.x.stream.open && (wrote || was_open) { st.x.answered = true; }
        let ending = !st.x.keep_alive;
        if wrote || (was_open && !st.x.stream.open) { emit(k, bout); }
        bout.clear();
        // The handler dropped the rest of the body (drop_input), or answered
        // before its end, with DATA that still waits for a window: it's thrown
        // away from here, and no END is owed (pump).
        if (st.x.stream.dropped || st.x.answered) && st.id > 0 && !st.local_closed {
            st.x.skip = true;
            st.end_owed = false;
        }
        // As HTTP/1.1's Connection: close, a handler that clears keep_alive
        // ends the connection, once the streams the client opened are done.
        if ending && !h.goaway {
            h2_write_goaway(wbuf, h.last_stream, H2_NO_ERROR);
            h.goaway = true;
        }
        return wrote;
    }

    // Answers stream k with a refusal of status, if nothing of its response
    // went yet, which closes the stream: CLOSED first to its handler, if it
    // was owed a call, as for a reset.
    fn refuse_stream(k: i64, status: i32) {
        let st .= streams[k];
        guard !st.x.answered && !st.x.stream.open && !st.headers_sent else { return; }
        h2_abandon(st, c.fd, status, H);
        bout.clear();
        refuse(bout, status, common);
        st.x.answered = true;
        emit(k, bout);
        bout.clear();
    }

    // Answers a stream that never opened with status, and resets it if the
    // client still has a body to send.
    fn refuse_new(id: i64, status: i32, end_stream: bool) {
        bout.clear();
        refuse(bout, status, common);
        bfb.clear();
        h2_head_block(h.enc, bfb, bout);
        h2_write_headers(wbuf, id, bfb, true, h.peer.max_frame_size);
        h.wrote = true;
        bout.clear();
        if !end_stream {
            h2_write_rst_stream(wbuf, id, H2_NO_ERROR);
            remember_reset(id);
        }
    }

    // The request of stream k, from what was kept while its body gathered. A
    // body without a content-length is chunked, as HTTP/1.1 marks a body
    // whose length is known only at its end.
    fn kept_request(st: H2Stream<S>&) -> Request {
        let m = st.method_len;
        let t = m + st.target_len;
        return Request { method: st.rq[..m], target: st.rq[m..t], minor: 1, keep_alive: true,
                         body: max(st.length, 0), chunked: st.length < 0, fields: st.rq[t..], .. };
    }

    // After a call that the body's end leaves owing an answer: one that did
    // nothing gets 500, as HTTP/1.1's does.
    fn owe_answer(k: i64) {
        let st .= streams[k];
        guard st.id > 0 && !st.local_closed else { return; }
        if !st.x.answered && !st.x.stream.open && !st.x.stream.waiting { refuse_stream(k, 500); }
    }

    // The body's pieces held while the exchange waited, then END if the
    // client's has come. Stops while the exchange waits, unless its wait
    // takes them.
    fn pump(k: i64) {
        loop {
            let st .= streams[k];
            // A dropped body's held pieces go unread, and an exchange that
            // neither answers nor waits gets 500, as at the body's end
            // (owe_answer).
            if st.x.skip {
                if st.held.len > 0 {
                    release_held(slot, st.held.len);
                    spill.free_slice(st.held);
                    st.held = st.held[..0];
                }
                if st.id > 0 && !st.local_closed && !st.x.answered && !st.x.stream.open && !st.x.stream.waiting {
                    refuse_stream(k, 500);
                }
                return;
            }
            guard st.id > 0 && st.called && !st.local_closed && !holds_body(st.x.stream) else { return; }
            if st.held.len > 0 {
                let id = st.id;
                let n = st.held.len;
                // The piece goes to the handler from the spill pool, which its
                // call may grow but never moves.
                call(k, Event { kind: BODY, req: gone, data: st.held, whole: false, trailers: "" });
                guard streams[k].id == id else { return; }
                let s2 .= streams[k];
                release_held(slot, s2.held.len);
                spill.free_slice(s2.held);
                s2.held = s2.held[..0];
                s2.taken += n;
                continue;
            }
            if st.end_owed {
                st.end_owed = false;
                let id = st.id;
                call(k, Event { kind: END, req: gone, data: "", whole: false, trailers: st.trailers });
                guard streams[k].id == id else { return; }
                owe_answer(k);
            }
            return;
        }
    }

    // A piece of stream k's body, from the client. Inline, or gcc moves each
    // loop's own functions out of line (task 102).
    inline fn body(k: i64, piece: const u8[:]) {
        let st .= streams[k];
        st.received += piece.len;
        if st.length >= 0 && st.received > st.length {
            fault(k, H2_PROTOCOL_ERROR);
            return;
        }
        // Dropped (drop_input): thrown away, whatever its length.
        if st.x.skip { return; }
        if st.local_closed { return; }
        if st.received > cfg.max_body {
            // Once its response has begun, 413 can't go out: the stream is
            // reset, so the handler isn't left with a body cut short.
            if st.x.answered || st.x.stream.open || st.headers_sent { reset(k, H2_CANCEL); }
            else { refuse_stream(k, 413); }
            return;
        }
        if st.gathering {
            // Within half the stream's window too, as a gathered body's
            // window comes back only once it's whole.
            if st.held.len + piece.len <= min(cfg.max_head, h.ours.initial_window_size / 2) {
                guard FITS(slot, piece.len) else {
                    overrun(k);
                    return;
                }
                let had = st.held.len;
                st.held = spill.realloc_slice(st.held, had + piece.len);
                st.held[had..].move_from(piece);
                return;
            }
            // Too long to gather: REQUEST now, and the body in pieces.
            st.gathering = false;
            st.called = true;
            let id = st.id;
            let req = kept_request(st);
            call(k, Event { kind: REQUEST, req: req, data: "", whole: false, trailers: "" });
            guard streams[k].id == id else { return; }
            // Dropped at once: the pieces gathered go too, so MORE needn't
            // wait for another frame.
            if streams[k].x.skip {
                pump(k);
                return;
            }
        }
        let s .= streams[k];
        if holds_body(s.x.stream) || s.held.len > 0 {
            guard FITS(slot, piece.len) else {
                overrun(k);
                return;
            }
            let had = s.held.len;
            s.held = spill.realloc_slice(s.held, had + piece.len);
            s.held[had..].move_from(piece);
            pump(k);
            return;
        }
        s.taken += piece.len;
        call(k, Event { kind: BODY, req: gone, data: piece, whole: false, trailers: "" });
        if streams[k].x.skip { pump(k); }
    }

    // The client's END_STREAM on stream k: REQUEST with the body gathered,
    // or END, and the content-length checked (§8.1.1).
    fn remote_end(k: i64) {
        let st .= streams[k];
        // Before remote_closed, which tells h2_abandon that no CLOSED is owed.
        if st.length >= 0 && st.received != st.length {
            fault(k, H2_PROTOCOL_ERROR);
            return;
        }
        st.remote_closed = true;
        if st.local_closed {
            close_stream(k);
            return;
        }
        let id = st.id;
        if st.gathering {
            st.gathering = false;
            st.called = true;
            st.taken += st.held.len;
            let req = kept_request(st);
            call(k, Event { kind: REQUEST, req: req, data: st.held, whole: true, trailers: st.trailers });
            guard streams[k].id == id else { return; }
            let s .= streams[k];
            if s.held.len > 0 {
                release_held(slot, s.held.len);
                spill.free_slice(s.held);
                s.held = s.held[..0];
            }
            owe_answer(k);
            return;
        }
        // A dropped body owes no END: MORE goes on (schedule).
        if st.x.skip { return; }
        st.end_owed = true;
        pump(k);
    }

    // A whole field block for stream id: a request, where fresh, or a
    // stream's trailers. A broken one, whose HEADERS was a stream error, is
    // decoded and refused, and one for a stream this side reset is decoded
    // and dropped.
    inline fn field_block(id: i64, fb: const u8[:], end_stream: bool, broken: bool, fresh: bool) {
        let k = stream_at(id);
        bfields.clear();
        bpseudo.clear();
        bcookie.clear();
        bhuff.clear();
        var bad = broken;
        var regular = false;
        var size = 0;
        var m0 = -1; var m1 = -1;
        var p0 = -1; var p1 = -1;
        var a0 = -1; var a1 = -1;
        var scheme = false;
        var web = false;
        var host = false;
        var length = -1;
        var expect = false;
        var unmet = false;
        let trailers = k >= 0;
        let changes = h.dec.changes;
        let valid = !trailers && changes == h.seen_changes;
        // A block of the same bytes as a request h kept, while dec is as the
        // blocks left it, is that request again: its parts go where the
        // decoding puts them, its host line among the fields, and the checks
        // below pass as they did for it. The last request first, then the
        // older, the newest first.
        var seen = valid && h.seen_block.len > 0 && fb == h.seen_block;
        if seen {
            let mp = h.seen_method + h.seen_path;
            bpseudo.append(h.seen_request[..mp]);
            bfields.append(h.seen_request[mp..]);
            m0 = 0; m1 = h.seen_method; p0 = m1; p1 = mp;
            scheme = true;
            length = h.seen_length;
        } else if valid {
            for i in 1..h.before_count + 1 {
                var j = h.before_next - i;
                if j < 0 { j += H2_OLDER; }
                let b = j * H2_BEFORE_SLOT;
                guard h.before_block_lens[j] == fb.len && fb == h.before[b..b + fb.len] else { continue; }
                let r = b + H2_REPLAY_BLOCK;
                let mn: i64 = h.before_methods[j];
                let mp = mn + h.before_paths[j];
                bpseudo.append(h.before[r..r + mp]);
                bfields.append(h.before[r + mp..r + h.before_ends[j]]);
                m0 = 0; m1 = mn; p0 = mn; p1 = mp;
                scheme = true;
                length = h.before_lengths[j];
                seen = true;
                break;
            }
        }
        // One byte of the block can stand for a table entry of 4 KB, so
        // nothing is kept past max_head.
        fn decode() -> bool {
            return hpack_decode(h.dec, fb, bhuff) { name, value =>
                size += name.len + value.len + 32;
                if !bad && size <= cfg.max_head {
                    if name.len > 0 && name[0] == ':' {
                        if regular || trailers { bad = true; }
                        else if name == ":method" && m0 < 0 {
                            m0 = bpseudo.len; bpseudo.append(value); m1 = bpseudo.len;
                        } else if name == ":path" && p0 < 0 {
                            p0 = bpseudo.len; bpseudo.append(value); p1 = bpseudo.len;
                        } else if name == ":authority" && a0 < 0 {
                            a0 = bpseudo.len; bpseudo.append(value); a1 = bpseudo.len;
                            if !is_host(value) { bad = true; }
                        } else if name == ":scheme" && !scheme {
                            scheme = true;
                            web = value == "https" || value == "http";
                        } else { bad = true; }
                        if !h2_value_ok(value) { bad = true; }
                    } else {
                        regular = true;
                        if !h2_name_ok(name) || !h2_value_ok(value) { bad = true; }
                        else if name == "te" && value != "trailers" { bad = true; }
                        else if name == "cookie" {
                            if bcookie.len > 0 { bcookie.append("; "); }
                            bcookie.append(value);
                        } else {
                            if name == "host" {
                                // One Host, the same as :authority (§8.3.1),
                                // which comes before it.
                                if host || a0 >= 0 && !same_name(value, bpseudo[a0..a1]) || !is_host(value) { bad = true; }
                                host = true;
                            }
                            if name == "expect" {
                                // 100-continue is the only expectation (RFC 9110 §10.1.1).
                                if eq_fold(value, "100-continue") { expect = true; } else { unmet = true; }
                            }
                            if name == "content-length" {
                                let n, nok = parse_int(value);
                                if !nok || !digits_only(value) || (length >= 0 && n != length) { bad = true; }
                                length = n;
                            }
                            bfields.append(name);
                            bfields.append(": ");
                            bfields.append(value);
                            bfields.append("\r\n");
                        }
                    }
                }
            };
        }
        let ok = seen || decode();
        guard ok else {
            conn_error(H2_COMPRESSION_ERROR);
            return;
        }
        guard trailers || fresh else { return; }
        // A new request's head, refused below or not, ends the mark.
        if !trailers && cfg.max_trusted > 0 { guest_unmark(slot, now); }
        if bcookie.len > 0 {
            bfields.append("cookie: ");
            bfields.append(bcookie);
            bfields.append("\r\n");
        }
        if trailers {
            // A stream's second field block ends it (§8.1).
            guard !bad && end_stream && size <= cfg.max_head else {
                fault(k, H2_PROTOCOL_ERROR);
                return;
            }
            let st .= streams[k];
            // A dropped body's trailers go unread.
            if !st.x.skip {
                if st.trailers.len > 0 { spill.free_slice(st.trailers); }
                st.trailers = spill.alloc_slice(bfields.len);
                st.trailers.move_from(bfields[..]);
            }
            remote_end(k);
            return;
        }
        // A stream this call closed still counts: the client learns of its
        // end only once what this call writes reaches it.
        if h.streams.len + closed_now >= h.ours.max_concurrent_streams {
            h2_write_rst_stream(wbuf, id, H2_REFUSED_STREAM);
            remember_reset(id);
            return;
        }
        let connect = m0 >= 0 && bpseudo[m0..m1] == "CONNECT";
        // An http or https request names its authority, in :authority or Host
        // (§8.3.1).
        if web && a0 < 0 && !host { bad = true; }
        // No body follows (§8.1.1). A replayed head is checked too, since its
        // block doesn't say whether one does.
        if end_stream && length > 0 { bad = true; }
        if m0 < 0 || (connect && (a0 < 0 || scheme || p0 >= 0)) || (!connect && (!scheme || p0 < 0 || p1 == p0)) {
            bad = true;
        } else if !seen && !connect && !h2_request_ok(bpseudo[m0..m1], bpseudo[p0..p1]) {
            bad = true;
        }
        // A head past max_head was kept only in part, and gets 431 below.
        if broken || bad && size <= cfg.max_head {
            fault_unopened(id, H2_PROTOCOL_ERROR);
            return;
        }
        if size > cfg.max_head {
            refuse_new(id, 431, end_stream);
            return;
        }
        // Valid (§8.5), but this server makes no tunnels.
        if connect {
            refuse_new(id, 501, end_stream);
            return;
        }
        if p1 - p0 > cfg.max_line {
            refuse_new(id, 414, end_stream);
            return;
        }
        if length > cfg.max_body {
            refuse_new(id, 413, end_stream);
            return;
        }
        if unmet {
            refuse_new(id, 417, end_stream);
            return;
        }
        if a0 >= 0 && !host {
            bfields.append("host: ");
            bfields.append(bpseudo[a0..a1]);
            bfields.append("\r\n");
        }
        let method = bpseudo[m0..m1];
        let target = bpseudo[p0..p1];
        if !seen && !expect && h.dec.changes == changes && fb.len <= H2_REPLAY_BLOCK &&
           method.len + target.len + bfields.len <= H2_REPLAY_HEAD {
            if changes != h.seen_changes {
                h.before_count = 0;
                h.before_next = 0;
            } else if h.seen_block.len > 0 {
                let j = h.before_next;
                h.before_next = if j + 1 == H2_OLDER { 0 } else { j + 1 };
                h.before_count = min(h.before_count + 1, H2_OLDER);
                h2_slot(spill, h.before, j, H2_BEFORE_SLOT, H2_OLDER);
                let b = j * H2_BEFORE_SLOT;
                h.before[b..b + h.seen_block.len].move_from(h.seen_block[..]);
                h.before_block_lens[j] = h.seen_block.len as i32;
                let r = b + H2_REPLAY_BLOCK;
                h.before[r..r + h.seen_request.len].move_from(h.seen_request[..]);
                h.before_methods[j] = h.seen_method as i32;
                h.before_paths[j] = h.seen_path as i32;
                h.before_ends[j] = h.seen_request.len as i32;
                h.before_lengths[j] = h.seen_length;
            }
            h.seen_block.clear();
            h.seen_block.append(fb);
            h.seen_request.clear();
            h.seen_request.append(method);
            h.seen_request.append(target);
            h.seen_request.append(bfields);
            h.seen_method = method.len;
            h.seen_path = target.len;
            h.seen_length = length;
            h.seen_changes = changes;
        }

        let k2 = streams.alloc_index(blank);
        if !h2_keyed(cfg.max_conns, k2) {
            streams.free(k2);
            h2_write_rst_stream(wbuf, id, H2_REFUSED_STREAM);
            remember_reset(id);
            return;
        }
        h.streams.push(k2 as i32);
        let st .= streams[k2];
        st.id = id;
        st.slot = slot;
        st.send_window = h.peer.initial_window_size;
        st.recv_window = h.ours.initial_window_size;
        st.length = length;
        st.x.keep_alive = true;
        st.x.head = method == "HEAD";
        st.x.minor = H2_MINOR;
        st.x.since = now;
        st.x.began = now;
        st.x.stream.direct = false;
        st.x.stream.place = slot as i32;
        st.x.stream.later = MailAddress { box: c.x.stream.later.box, key: h2_key(cfg.max_conns, k2, c.x.stream.later.box.slot >= 0) };
        if end_stream {
            st.remote_closed = true;
            st.called = true;
            let req = Request { method: method, target: target, minor: 1, keep_alive: true, fields: bfields, .. };
            call(k2, Event { kind: REQUEST, req: req, data: "", whole: true, trailers: "" });
            owe_answer(k2);
            return;
        }
        st.gathering = true;
        st.method_len = method.len;
        st.target_len = target.len;
        st.rq = spill.alloc_slice(method.len + target.len + bfields.len);
        st.rq[..method.len].move_from(method);
        st.rq[method.len..method.len + target.len].move_from(target);
        st.rq[method.len + target.len..].move_from(bfields[..]);
        // The handler may refuse before any of the body (Config.head_first).
        if cfg.head_first {
            st.gathering = false;
            st.called = true;
            let req = kept_request(st);
            call(k2, Event { kind: REQUEST, req: req, data: "", whole: false, trailers: "" });
            let s2 .= streams[k2];
            guard s2.id == id else { return; }
            if s2.x.skip {
                pump(k2);
                return;
            }
            if s2.x.answered || s2.x.stream.open { return; }
        }
        // The client may wait for this before it sends the body; without
        // head_first, the handler is called only once some of it has come.
        if expect {
            bfb.clear();
            hpack_encode(h.enc, bfb, ":status", "100");
            h2_write_headers(wbuf, id, bfb, false, h.peer.max_frame_size);
            h.wrote = true;
        }
    }

    // The client's settings (§6.5.3), acknowledged.
    fn settings(f: const H2Frame&) {
        if f.flags & H2_ACK != 0 { return; }
        spend_control();
        guard !dead else { return; }
        let before = h.peer.initial_window_size;
        let code = h2_apply_settings(h.peer, f.data);
        guard code == H2_NO_ERROR else {
            conn_error(code);
            return;
        }
        hpack_limit(h.enc, h.peer.header_table_size);
        let delta = h.peer.initial_window_size - before;
        if delta != 0 {
            let open = h.streams;
            for k in open {
                streams[k].send_window += delta;
                if streams[k].send_window > H2_MAX_WINDOW {
                    conn_error(H2_FLOW_CONTROL_ERROR);
                    return;
                }
            }
        }
        h2_write_settings_ack(wbuf);
    }

    // CLOSED for stream k, which its client reset.
    fn abandon_stream(k: i64) { h2_abandon(streams[k], c.fd, 0, H); }

    // A whole frame other than DATA.
    inline fn frame(buf: const u8[:]) {
        let f, size, err = h2_parse(buf, max_frame);
        if err.code != 0 && err.stream == 0 {
            conn_error(err.code);
            return;
        }
        let id = f.stream;
        if h.fb_stream != 0 && (f.kind != H2_CONTINUATION || id != h.fb_stream) {
            conn_error(H2_PROTOCOL_ERROR);
            return;
        }
        // A stream error in HEADERS waits for its block, which is decoded
        // first, as it may change the HPACK table (§4.3).
        if err.code != 0 && f.kind != H2_HEADERS {
            let k = stream_at(id);
            // An idle stream gets no RST_STREAM (§6.4): a PRIORITY's error
            // there ends the connection with its code, and any other frame,
            // which can't name an idle stream (§5.1), with PROTOCOL_ERROR.
            if k >= 0 { fault(k, err.code); }
            else if idle_stream(id) { conn_error(if f.kind == H2_PRIORITY { err.code } else { H2_PROTOCOL_ERROR }); }
            else { fault_unopened(id, err.code); }
            return;
        }
        match f.kind {
            H2_HEADERS => {
                guard h2_client_stream(id) else { conn_error(H2_PROTOCOL_ERROR); return; }
                let k = stream_at(id);
                var fresh = false;
                if k >= 0 {
                    if streams[k].remote_closed { conn_error(H2_STREAM_CLOSED); return; }
                } else if id <= h.last_stream {
                    // Trailers in flight when this side reset the stream
                    // (§5.1): decoded, for the HPACK table, and dropped. Each
                    // spends what a reset does, so a client can't repeat
                    // them on the id for free. A block without END_STREAM
                    // isn't trailers: it would open a stream on an id
                    // already closed (§5.1.1), STREAM_CLOSED as for any
                    // frame on a closed stream not ignored (§5.1).
                    guard f.flags & H2_END_STREAM != 0 && was_reset(id) else { conn_error(H2_STREAM_CLOSED); return; }
                    spend_reset();
                    guard !dead else { return; }
                } else if h.goaway {
                    // A stream opened after a GOAWAY, which this side
                    // ignores (§6.8): decoded and dropped, as above, and
                    // last_stream stays as the GOAWAY may have given it.
                    spend_reset();
                    guard !dead else { return; }
                    if id > h.dropped_to { h.dropped_to = id; }
                } else {
                    h.last_stream = id;
                    fresh = true;
                }
                if f.data.len > 0 && (k >= 0 || fresh) { streamed = true; }
                let end = f.flags & H2_END_STREAM != 0;
                if f.flags & H2_END_HEADERS != 0 {
                    field_block(id, f.data, end, err.code != 0, fresh);
                } else {
                    h.fb_stream = id;
                    h.fb_fragments = 0;
                    h.fb_end = end;
                    h.fb_fresh = fresh;
                    h.fb_broken = err.code != 0;
                    h.fb = spill.alloc_slice(f.data.len);
                    h.fb.move_from(f.data);
                }
            },
            H2_CONTINUATION => {
                guard h.fb_stream != 0 else { conn_error(H2_PROTOCOL_ERROR); return; }
                h.fb_fragments += 1;
                guard h.fb_fragments <= H2_CONTINUATION_CAP else {
                    conn_error(H2_ENHANCE_YOUR_CALM); return;
                }
                if f.data.len == 0 && f.flags & H2_END_HEADERS == 0 { spend_control(); }
                guard !dead else { return; }
                let had = h.fb.len;
                guard had + f.data.len <= 2 * cfg.max_head + max_frame else {
                    conn_error(H2_ENHANCE_YOUR_CALM); return;
                }
                h.fb = spill.realloc_slice(h.fb, had + f.data.len);
                h.fb[had..].move_from(f.data);
                if f.flags & H2_END_HEADERS != 0 {
                    let sid = h.fb_stream;
                    h.fb_stream = 0;
                    // A GOAWAY that went out after the block's HEADERS, at a
                    // stop or a handler's end of keep-alive, named the
                    // stream: it's decoded and refused, so the client may
                    // send it again.
                    if h.fb_fresh && h.goaway {
                        field_block(sid, h.fb, h.fb_end, h.fb_broken, false);
                        if !dead {
                            h2_write_rst_stream(wbuf, sid, H2_REFUSED_STREAM);
                            remember_reset(sid);
                        }
                    } else {
                        field_block(sid, h.fb, h.fb_end, h.fb_broken, h.fb_fresh);
                    }
                    if h.fb.len > 0 { spill.free_slice(h.fb); }
                    h.fb = h.fb[..0];
                }
            },
            H2_PRIORITY => { spend_control(); },
            H2_RST_STREAM => {
                guard !idle_stream(id) else { conn_error(H2_PROTOCOL_ERROR); return; }
                // Every reset the client sends spends, of a stream answered or
                // gone too: a client that sends each request with its reset,
                // and reads nothing, has its answers queued with no other limit.
                spend_reset();
                guard !dead else { return; }
                let k = stream_at(id);
                guard k >= 0 else { return; }
                // Not a reset of this side's: the client's frames after it
                // are STREAM_CLOSED, which §5.1 allows, unless the stream is
                // at or below the highest this side reset, where they're
                // ignored as for any closed stream there.
                abandon_stream(k);
                close_stream(k);
                // The client knows this one closed (closed_now).
                closed_now--;
            },
            H2_SETTINGS => { settings(f); },
            H2_PUSH_PROMISE => { conn_error(H2_PROTOCOL_ERROR); },
            H2_PING => {
                if f.flags & H2_ACK == 0 {
                    spend_control();
                    if !dead { h2_write_ping(wbuf, f.data, true); }
                }
            },
            H2_GOAWAY => {
                // A client's GOAWAY limits only the streams this side would
                // open, which it opens none of (§6.8). As Go's server does,
                // this side answers with its own and ends the connection
                // once the streams open finish; the client learns which of
                // its later streams went unread.
                if !h.goaway {
                    h2_write_goaway(wbuf, h.last_stream, H2_NO_ERROR);
                    h.goaway = true;
                }
            },
            H2_WINDOW_UPDATE => {
                if id == 0 {
                    h.send_window += f.increment;
                    if h.send_window > H2_MAX_WINDOW { conn_error(H2_FLOW_CONTROL_ERROR); return; }
                } else {
                    guard !idle_stream(id) else { conn_error(H2_PROTOCOL_ERROR); return; }
                    let k = stream_at(id);
                    guard k >= 0 else { return; }
                    streams[k].send_window += f.increment;
                    if streams[k].send_window > H2_MAX_WINDOW { fault(k, H2_FLOW_CONTROL_ERROR); }
                }
            },
            _ => {},
        }
    }

    // The frame gathered in big, now whole. Apart from the loop, which would
    // hold a second copy of frame.
    fn big_frame() {
        frame(h.big);
        if h.big.len > 0 { spill.free_slice(h.big); }
        h.big = h.big[..0];
        h.big_got = 0;
    }

    // A DATA frame's header at rbuf[off..], which must hold it and, if
    // PADDED, its pad length. Returns false to wait for more bytes.
    fn data_head() -> bool {
        let len = h2_be24(rbuf, off);
        let flags = rbuf[off + 4];
        let id = h2_stream_id(rbuf, off + 5);
        let padded = flags & H2_PADDED != 0;
        guard !padded || rlen - off >= H2_HEAD + 1 else { return false; }
        guard id != 0 else {
            conn_error(H2_PROTOCOL_ERROR);
            return true;
        }
        if h.fb_stream != 0 {
            conn_error(H2_PROTOCOL_ERROR);
            return true;
        }
        var padding = 0;
        if padded {
            guard len >= 1 else {
                conn_error(H2_FRAME_SIZE_ERROR);
                return true;
            }
            padding = rbuf[off + H2_HEAD];
            guard padding <= len - 1 else {
                conn_error(H2_PROTOCOL_ERROR);
                return true;
            }
        }
        guard len <= h.recv_window else {
            conn_error(H2_FLOW_CONTROL_ERROR);
            return true;
        }
        h.recv_window -= len;
        let end = flags & H2_END_STREAM != 0;
        if len == 0 && !end { spend_control(); }
        guard !dead else { return true; }
        var target = id;
        let k = stream_at(id);
        if k < 0 {
            // Ignored: a stream this side reset (was_reset), or one opened
            // after a GOAWAY. An empty one with END_STREAM spends as one
            // without it does, since none of them moves a stream.
            if idle_stream(id) {
                conn_error(H2_PROTOCOL_ERROR);
                return true;
            } else if id <= h.last_stream && !was_reset(id) {
                conn_error(H2_STREAM_CLOSED);
                return true;
            }
            if len == 0 && end {
                spend_control();
                guard !dead else { return true; }
            }
            target = 0;
        } else if streams[k].remote_closed {
            fault(k, H2_STREAM_CLOSED);
            target = 0;
        } else if len > streams[k].recv_window {
            fault(k, H2_FLOW_CONTROL_ERROR);
            target = 0;
        } else {
            streams[k].recv_window -= len;
            // The pad length counts against the window as the padding does.
            if padded { streams[k].taken += 1; }
        }
        off += H2_HEAD + (if padded { 1 } else { 0 });
        h.data_stream = target;
        h.data_left = len - (if padded { 1 } else { 0 });
        h.data_pad = padding;
        h.data_end = end;
        h.taken += if padded { 1 } else { 0 };
        if h.data_left == 0 { data_done(); }
        return true;
    }

    // What of the DATA frame in progress rbuf holds.
    inline fn data_take() {
        let n = min(rlen - off, h.data_left);
        let payload = max(0, min(n, h.data_left - h.data_pad));
        let piece = rbuf[off..off + payload];
        off += n;
        h.data_left -= n;
        h.taken += n;
        if h.data_stream != 0 {
            let k = stream_at(h.data_stream);
            if k >= 0 {
                if n > payload { streams[k].taken += n - payload; }
                if payload > 0 {
                    // A dropped body's DATA isn't the stream's progress.
                    if !streams[k].x.skip { streamed = true; }
                    body(k, piece);
                }
            }
        }
        if h.data_left == 0 { data_done(); }
    }

    fn data_done() {
        let id = h.data_stream;
        h.data_stream = 0;
        guard id != 0 && h.data_end else { return; }
        let k = stream_at(id);
        if k >= 0 { remote_end(k); }
    }

    // WINDOW_UPDATEs once half a window has gone: for a stream, of what its
    // handler took, and for the connection, of all that came, so that a body
    // held stops no other (body charges what's held).
    fn give_back() {
        if h.taken > 0 && h.taken >= cfg.h2_conn_window / 2 {
            h2_write_window_update(wbuf, 0, h.taken);
            h.recv_window += h.taken;
            h.taken = 0;
        }
        for k in h.streams {
            let st .= streams[k];
            // A dropped body gets no more than its window: the stream ends
            // after its response.
            if !st.remote_closed && st.taken > 0 && st.taken >= h.ours.initial_window_size / 2 && !st.x.skip {
                h2_write_window_update(wbuf, st.id, st.taken);
                st.recv_window += st.taken;
                st.taken = 0;
            }
        }
    }

    // The streams' waiting DATA, a frame each in turn, and MORE for the
    // responses begun with begin, until wbuf holds limit. Returns whether it
    // stopped there with more to write.
    inline fn schedule() -> bool {
        loop {
            // The last of the pass's turns that wrote or called, or -1.
            var moved = -1;
            let order = h.streams;
            let n = order.len;
            for j in n {
                // The next call starts at the stream this one didn't reach.
                if wbuf.len >= limit {
                    h.turn = (h.turn + j) % n;
                    return true;
                }
                let k: i64 = order[(h.turn + j) % n];
                let st .= streams[k];
                if st.slot != slot || st.id == 0 { continue; }
                let left = st.out.len - st.out_at;
                if left > 0 || (st.out_end && st.out.len > 0) {
                    let room = min(min(left, h.peer.max_frame_size), min(st.send_window, h.send_window));
                    if room > 0 {
                        let last = st.out_end && room == left && st.head.len == 0;
                        h2_write_data(wbuf, st.id, st.out[st.out_at..st.out_at + room], last);
                        h.wrote = true;
                        st.stalled_at = -1;
                        st.out_at += room;
                        st.send_window -= room;
                        h.send_window -= room;
                        moved = j;
                        if st.out_at == st.out.len {
                            release_held(slot, st.out.len);
                            spill.free_slice(st.out);
                            st.out = st.out[..0];
                            st.out_at = 0;
                            if st.out_end { local_end(k); }
                        }
                    }
                    continue;
                }
                // MORE, as HTTP/1.1 offers it: once the body has ended or was
                // dropped, while the stream's window is open.
                if h2_offers_more(st) && st.send_window > 0 && h.send_window > 0 {
                    let id = st.id;
                    let wrote = call(k, Event { kind: MORE, req: gone, data: "", whole: false, trailers: "" });
                    guard streams[k].id == id else {
                        moved = j;
                        continue;
                    }
                    let s .= streams[k];
                    if !wrote && !s.x.stream.moved && s.x.stream.open && !s.x.stream.waiting {
                        reset(k, H2_INTERNAL_ERROR);
                    }
                    moved = j;
                }
            }
            // The next pass starts after the last stream that moved, and a
            // pass that moved none leaves the turn, so that the connection's
            // window goes round the streams that can use it.
            guard moved >= 0 && !dead else { return false; }
            h.turn = (h.turn + moved + 1) % n;
        }
    }

    if !h.started {
        let p = h2_preface(rbuf[..rlen]);
        if p == 0 { return rlen, false, false; }
        if p < 0 {
            conn_error(H2_PROTOCOL_ERROR);
            return 0, false, false;
        }
        h.started = true;
        streamed = true;
        off = p;
        h2_write_settings(wbuf, h.ours);
        if cfg.h2_conn_window > H2_INITIAL_WINDOW {
            let more = min(cfg.h2_conn_window, H2_MAX_WINDOW) - H2_INITIAL_WINDOW;
            h2_write_window_update(wbuf, 0, more);
            h.recv_window += more;
        }
    }

    if wake.kind != NO_EVENT && wake_at >= 0 && streams[wake_at].slot == slot {
        let id = streams[wake_at].id;
        call(wake_at, wake);
        if streams[wake_at].id == id {
            let st .= streams[wake_at];
            if st.remote_closed && !st.end_owed && st.held.len == 0 { owe_answer(wake_at); }
            pump(wake_at);
        }
    }

    var held_back = false;
    while off < rlen && !dead {
        // What can bring an answer waits while wbuf holds hold: a new stream, so
        // that a burst goes out in pieces of about that, and a body's bytes, whose
        // end does. The ring's hold is 0 while the socket is blocked.
        if wbuf.len >= hold {
            let kind: u8 = if h.big_got == 0 && rlen - off >= H2_HEAD { rbuf[off + 3] } else { 0xff };
            if h.data_left > 0 || kind == H2_HEADERS || kind == H2_DATA {
                held_back = true;
                break;
            }
        }
        if h.data_left > 0 {
            data_take();
            continue;
        }
        if h.big_got > 0 {
            let n = min(rlen - off, h.big.len - h.big_got);
            h.big[h.big_got..h.big_got + n].move_from(rbuf[off..off + n]);
            h.big_got += n;
            off += n;
            if h.big_got == h.big.len {
                big_frame();
            }
            continue;
        }
        guard rlen - off >= H2_HEAD else { break; }
        let len = h2_be24(rbuf, off);
        guard len <= max_frame else {
            conn_error(H2_FRAME_SIZE_ERROR);
            break;
        }
        if rbuf[off + 3] == H2_DATA {
            guard data_head() else { break; }
            continue;
        }
        let size = H2_HEAD + len;
        if size > rlen - off {
            guard size > rbuf.len else { break; }
            h.big = spill.alloc_slice(size);
            let n = rlen - off;
            h.big[..n].move_from(rbuf[off..rlen]);
            h.big_got = n;
            off = rlen;
            break;
        }
        frame(rbuf[off..off + size]);
        if !dead { off += size; }
    }
    var full = false;
    // After the WAKE and the frames read, which may have moved a stream: the
    // streams still due, at most 8 a pass, so that a pass writes a bounded
    // run of RST_STREAMs whatever the send queue holds.
    if h.expire && !dead {
        h.expire = false;
        var left = 8;
        let order = h.streams;
        for k in order {
            guard left > 0 else { break; }
            let st .= streams[k];
            if st.slot != slot || st.id == 0 { continue; }
            if st.stalled_at >= 0 && now - st.stalled_at >= cfg.write_ms && h2_blocked(h, st) {
                reset(k, H2_CANCEL);
                left--;
            }
        }
    }
    if !dead {
        give_back();
        full = schedule() || held_back;
    }
    // MORE's DATA may have ended the connection (overrun).
    if dead { full = false; } else {
        if stopping && !h.goaway {
            h2_write_goaway(wbuf, h.last_stream, H2_NO_ERROR);
            h.goaway = true;
        }
        if h.goaway && h.streams.len == 0 && !full { c.state = CLOSING; }
    }
    let rest = if dead { 0 } else { rlen - off };
    if rest > 0 && off > 0 { rbuf[..rest].move_from(rbuf[off..rlen]); }
    if cfg.max_trusted > 0 { guest_turn(slot); }
    return rest, full, streamed || h.wrote;
}
