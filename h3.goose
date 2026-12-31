// HTTP/3 (RFC 9114) over QUIC version 1 (RFC 9000, 9001, and 9002), on the
// listeners with Listener.h3, or Config.h3 for Config.port's: a UDP socket
// on the same port as the listener's TCP one, per worker, whose datagrams
// the loop hands here. Off unless a program asks: only a program that
// imports this module has it, and it adds no Alt-Svc field, which a program
// that wants browsers to find h3 sends itself. QUIC's handshake and packet
// protection are goose-tls's (tls::quic_accept), and so h3 needs TLS:
//
//   import http from "github.com/kaitk/goose-http@<tag>";
//   import tls from "github.com/kaitk/goose-tls@<tag>";
//   import http.tls;
//   import http.h3;
//
//   let ctx, ok = tls::server_files("server.crt", "server.key", ["h3", "h2", "http/1.1"]);
//
//   thread_fn worker(cfg: http::Config, ctx: tls::Context) {
//       var server = http::tls_server(ctx);
//       var h3 = http::h3_server(fresh);
//       http::exit_on_error(http::serve_epoll(cfg, fresh, server, h3) { ev, st, out => ... });
//       http::release(server);
//   }
//
// The handler is HTTP/1.1's and h2's: each request stream is an exchange,
// and its HTTP/1.1 response is turned into HEADERS and DATA frames, as h2
// does; it waits (later) as one there. A connection is accepted from the
// TlsServer's context, and its chooser is asked at the ClientHello, as over
// TCP; whichever context answers must list "h3".
//
// Two layers. The QUIC transport keeps its connections, streams, and sent
// packets in each worker's own pools (globals, which each worker has a copy
// of), and knows nothing of the handler. The HTTP/3 layer reads the bytes
// the transport received on each stream, calls the handler, and queues what
// it answers on the stream for the transport to send.
namespace http;

import std;
import os;
import dictionary;
import tls from "github.com/kaitk/goose-tls@v0.0.12";
import sys;
import message;
import quic;
import qpack;
import epoll;
import uring;
import mail;

// The Connection IDs this side issues, and the largest datagram it sends
// until a probe shows the path carries more: QUIC's smallest, which every
// path carries (RFC 9000, section 14).
let H3_CID_LEN = 8;
let H3_DATAGRAM = 1200;
// The datagram a connection probes for once its handshake is confirmed (RFC
// 8899's DPLPMTUD, one step): a 1,500-byte MTU's, under IPv6's header, or
// less where the client's max_udp_payload_size says so. A lost probe is
// tried again, H3_PROBE_TRIES times in all, then again after
// H3_PROBE_AGAIN_MS, RFC 8899's PMTU_RAISE_TIMER.
let H3_DATAGRAM_MAX = 1452;
let H3_PROBE_TRIES = 3;
let H3_PROBE_AGAIN_MS = 600000;
// A datagram's room in the receive buffer, the datagrams taken per receive,
// and the datagrams a worker queues before it sends them: several flushes'
// worth, since a full queue sent mid-flush splits that connection's GSO run.
let H3_SLOT = 2048;
let H3_BATCH = 32;
let H3_TX_MAX = 256;
// The transport parameters this side sends: the request streams a client
// may have open at once, its unidirectional streams, and what it may send on
// each stream and on the connection before more credit comes: the FIRST
// windows, which grow to the others by twice the bytes taken (h3_window).
// H3_POOLED counts the streams.
let H3_STREAMS = 128;
let H3_UNI_STREAMS = 8;
// The most streams a connection has open: those, and this side's control
// stream.
let H3_LIVE = H3_STREAMS + H3_UNI_STREAMS + 1;
let H3_FIRST_STREAM_WINDOW: i64 = 1 << 20;
let H3_FIRST_CONN_WINDOW:   i64 = 2 << 20;
let H3_STREAM_WINDOW:       i64 = 1 << 20;
let H3_CONN_WINDOW:         i64 = 16 << 20;
let H3_IDLE_MS = 30000;
// How often h3_sweep looks for stalled responses.
let H3_SWEEP_MS = 1000;
let H3_MAX_ACK_DELAY = 25;
// The most of a body one BODY carries: h2's default stream window
// (Config.h2_stream_window), as much as a held body gives at once there,
// which a handler with a bounded buffer allows for already. What a held body
// leaves in the stream's window, or a gathered one, comes in such pieces, and
// the exchange may hold again after each.
let H3_BODY_MAX: i64 = 65535;
// The most of a response a stream queues before the handler is asked for
// more (MORE).
let H3_SEND_AHEAD = 131072;
// The most a connection queues unsent before its new requests wait, as a TCP
// server's reads wait on a full socket: what a server holds is then a
// connection's queue, not every stream's whole response.
let H3_QUEUED: i64 = 65536;
// The most a connection queues unsent before its responses begun with begin
// wait for MORE, over all its streams (h3_serve_conn).
let H3_QUEUE_MAX: i64 = 1 << 20;
var h3queue: i64 = H3_QUEUE_MAX;
// RFC 9002's constants: the RTT before a sample, the timer granularity, the
// packet reordering threshold, and NewReno's windows.
let H3_INITIAL_RTT = 333;
let H3_GRANULARITY = 1;
let H3_PACKET_THRESHOLD = 3;
let H3_INITIAL_WINDOW: i64 = 10 * 1200;
let H3_MIN_WINDOW:     i64 = 2 * 1200;
// The most a connection has unacknowledged, which this side keeps to send
// again: 840 Mbit/s at a round trip of 40 ms, 335 at 100 ms, and 170 at 200.
let H3_MAX_WINDOW: i64 = 4 << 20;
var h3window_max: i64 = H3_MAX_WINDOW;
// AES-GCM's confidentiality limit, packets under one key (RFC 9001, section
// 6.6): past it a connection closes rather than update its keys.
let H3_AEAD_PACKETS: i64 = 1 << 23;
// Packets that failed to authenticate on a connection, past which it closes:
// the integrity limit of AEAD_CHACHA20_POLY1305, the lowest of the three.
let H3_FORGERIES: i64 = 1 << 36;
// The time a request reset before its answer takes of the budget for resets,
// h2's: H2_RESET_BURST of them at once, and H2_RESET_RATE a second (h3_fault).
// There is none for control frames, as h2 has: a packet costs its receipt and
// its AEAD whatever it holds, a client's acknowledgments and probes are
// control frames too, and what each kind makes this side send, once a turn, is
// one frame with the current value. A packet full of the dearest, those that
// name a stream, takes a few times what an empty one does.
let H3_RESET_MS = 1000 / H2_RESET_RATE;

// HTTP/3 frame types (RFC 9114, section 7.2), and stream types (6.2).
let H3F_DATA = 0x00;
let H3F_HEADERS = 0x01;
let H3F_CANCEL_PUSH = 0x03;
let H3F_SETTINGS = 0x04;
let H3F_PUSH_PROMISE = 0x05;
let H3F_GOAWAY = 0x07;
let H3F_MAX_PUSH_ID = 0x0d;
let H3S_CONTROL = 0x00;
let H3S_PUSH = 0x01;
let H3S_ENCODER = 0x02;
let H3S_DECODER = 0x03;
// HTTP/3's error codes (8.1) and QPACK's (RFC 9204, 6).
let H3_NO_ERROR = 0x100;
let H3_GENERAL_PROTOCOL_ERROR = 0x101;
let H3_INTERNAL_ERROR = 0x102;
let H3_STREAM_CREATION_ERROR = 0x103;
let H3_CLOSED_CRITICAL_STREAM = 0x104;
let H3_FRAME_UNEXPECTED = 0x105;
let H3_FRAME_ERROR = 0x106;
let H3_EXCESSIVE_LOAD = 0x107;
let H3_ID_ERROR = 0x108;
let H3_SETTINGS_ERROR = 0x109;
let H3_MISSING_SETTINGS = 0x10a;
let H3_REQUEST_REJECTED = 0x10b;
let H3_REQUEST_CANCELLED = 0x10c;
let H3_REQUEST_INCOMPLETE = 0x10d;
let H3_MESSAGE_ERROR = 0x10e;
let QPACK_DECOMPRESSION_FAILED = 0x200;
let QPACK_ENCODER_STREAM_ERROR = 0x201;
let QPACK_DECODER_STREAM_ERROR = 0x202;
// SETTINGS (7.2.4.1; RFC 9204, 5).
let H3_SETTING_QPACK_CAPACITY = 0x01;
let H3_SETTING_MAX_FIELD_SECTION = 0x06;
let H3_SETTING_QPACK_BLOCKED = 0x07;

// ---- Byte ranges, and the bytes of a stream ----

// [lo, hi) of a stream's or a level's bytes.
struct H3Span { lo: i64, hi: i64 }
// Ranges, apart and in order.
let H3_SPANS = 8;
struct H3Spans { s: H3Span[..H3_SPANS] = [] }

// Adds [lo, hi) to sp: false, with nothing added, where it's apart from the
// others and they're H3_SPANS already.
fn spans_add(sp: H3Spans&, lo: i64, hi: i64) -> bool {
    guard lo < hi else { return true; }
    if sp.s.len == H3_SPANS {
        var touches = false;
        for g in sp.s { if !(g.hi < lo || g.lo > hi) { touches = true; } }
        guard touches else { return false; }
    }
    var a = lo;
    var b = hi;
    var i = 0;
    while i < sp.s.len {
        let g = sp.s[i];
        if g.hi < a || g.lo > b {
            i++;
            continue;
        }
        a = min(a, g.lo);
        b = max(b, g.hi);
        sp.s.remove_at(i);
    }
    var at = 0;
    while at < sp.s.len && sp.s[at].lo < a { at++; }
    sp.s.insert_at(at, H3Span { lo: a, hi: b });
    return true;
}

// Adds [lo, hi) to sp, a set of bytes lost, making room where it's full by
// merging the two closest spans: that only sends some bytes again.
fn spans_cover(sp: H3Spans&, lo: i64, hi: i64) {
    if spans_add(sp, lo, hi) { return; }
    var best = 0;
    for j in 1..sp.s.len - 1 {
        if sp.s[j + 1].lo - sp.s[j].hi < sp.s[best + 1].lo - sp.s[best].hi { best = j; }
    }
    sp.s[best].hi = sp.s[best + 1].hi;
    sp.s.remove_at(best + 1);
    spans_add(sp, lo, hi);
}

// Takes [lo, hi) out of sp, a set of bytes lost.
fn spans_remove(sp: H3Spans&, lo: i64, hi: i64) {
    var i = 0;
    while i < sp.s.len {
        let g = sp.s[i];
        if g.hi <= lo || g.lo >= hi {
            i++;
            continue;
        }
        sp.s.remove_at(i);
        if g.hi > hi { spans_cover(sp, hi, g.hi); }
        if g.lo < lo { spans_cover(sp, g.lo, lo); }
        i = 0;
    }
}

// A run of cap bytes at at in one of the worker's byte pools, h3long's from
// H3_LONG bytes on and else h3short's, by its place rather than a slice: the
// transport's pools are globals, which a worker copies, so they hold no
// references (spec §11.2).
struct H3Run { at: i64 = 0, cap: i64 = 0 }

// The bytes this side sends on a stream, or as CRYPTO at a level, kept until
// they're acknowledged: offsets start..start + data.cap are in data; those
// below base are acknowledged, and queued ones run to end. next is the first
// offset never sent, and lost holds what was sent and lost. fin follows end,
// and max is the peer's limit.
struct H3Tx {
    data:      H3Run   = H3Run { .. },
    start:     i64     = 0,
    base:      i64     = 0,
    end:       i64     = 0,
    next:      i64     = 0,
    fin:       bool    = false,
    fin_sent:  bool    = false,
    fin_acked: bool    = false,
    max:       i64     = 0,
    acked:     H3Spans = H3Spans { .. },
    lost:      H3Spans = H3Spans { .. },
}

// What a stream, or a level's CRYPTO, received: offsets start..start +
// data.cap in data; read is how far it's been taken, upto how far it arrived
// without a gap, apart what arrived past one, high the largest offset seen,
// fin the final size, or -1, and max the limit this side gave.
struct H3Rx {
    data:  H3Run   = H3Run { .. },
    start: i64     = 0,
    read:  i64     = 0,
    upto:  i64     = 0,
    apart: H3Apart = H3Apart { .. },
    high:  i64     = 0,
    fin:   i64     = -1,
    max:   i64     = 0,
}

// Ranges received past a gap, in order and apart: h3apart[at..at + n] of a
// run of cap, which a stream has only while it has a gap.
struct H3Apart { at: i64 = 0, cap: i64 = 0, n: i64 = 0 }
// The most, 8 KB of them: a stream's whole window in datagrams of 1,200
// bytes, every other one lost, makes 437.
let H3_APART = 512;
reusable[] var h3apart: H3Span[>..] = [];
// The elements of h3apart, h3refs, h3sent, and h3strms in use (h3_short).
var h3apart_live: i64 = 0;
var h3refs_live:  i64 = 0;
var h3sent_live:  i64 = 0;
var h3strms_live: i64 = 0;

fn apart_drop(a: H3Apart&) {
    if a.cap > 0 { h3apart.free_slice(h3apart[a.at..a.at + a.cap]); }
    h3apart_live -= a.cap;
    a = H3Apart { .. };
}

// The first of a's ranges that ends at off or past it: its place, or a.n.
fn apart_find(a: const H3Apart&, off: i64) -> i64 {
    var lo = 0;
    var hi = a.n;
    while lo < hi {
        let mid = (lo + hi) / 2;
        if h3apart[a.at + mid].hi < off { lo = mid + 1; } else { hi = mid; }
    }
    return lo;
}

// Takes n of a's ranges out at i, and the run with the last.
fn apart_remove(a: H3Apart&, i: i64, n: i64) {
    guard n > 0 else { return; }
    h3apart[a.at + i..a.at + a.n - n].move_from(h3apart[a.at + i + n..a.at + a.n]);
    a.n -= n;
    if a.n == 0 { apart_drop(a); }
}

// Whether r can note that [lo, end) arrived: it touches what's there, or
// there's room for one more range apart.
fn rx_fits(r: const H3Rx&, lo: i64, end: i64) -> bool {
    if lo <= r.upto || lo >= end || r.apart.n < H3_APART { return true; }
    let i = apart_find(r.apart, lo);
    return i < r.apart.n && h3apart[r.apart.at + i].lo <= end;
}

// Notes that [lo, end), which fits, arrived. Returns how many of its bytes
// hadn't before.
fn rx_note(r: H3Rx&, lo: i64, end: i64) -> i64 {
    let a .= r.apart;
    if lo <= r.upto {
        var had = r.upto;
        r.upto = max(r.upto, end);
        var n = 0;
        while n < a.n && h3apart[a.at + n].lo <= r.upto {
            let g = h3apart[a.at + n];
            r.upto = max(r.upto, g.hi);
            had += g.hi - g.lo;
            n++;
        }
        apart_remove(a, 0, n);
        return r.upto - had;
    }
    let i = apart_find(a, lo);
    if i < a.n && h3apart[a.at + i].lo <= end {
        // One range takes the place of those it touches.
        var last = i;
        var had = h3apart[a.at + i].hi - h3apart[a.at + i].lo;
        while last + 1 < a.n && h3apart[a.at + last + 1].lo <= end {
            last++;
            had += h3apart[a.at + last].hi - h3apart[a.at + last].lo;
        }
        let from = min(lo, h3apart[a.at + i].lo);
        let hi = max(end, h3apart[a.at + last].hi);
        h3apart[a.at + i].lo = from;
        h3apart[a.at + i].hi = hi;
        apart_remove(a, i + 1, last - i);
        return hi - from - had;
    }
    if a.n == a.cap {
        let cap = max(2 * a.cap, 8);
        let s = if a.cap == 0 { h3apart.alloc_slice(cap) } else { h3apart.realloc_slice(h3apart[a.at..a.at + a.cap], cap) };
        a.at = h3apart.index_of(s[0]);
        h3apart_live += cap - a.cap;
        a.cap = cap;
    }
    h3apart[a.at + i + 1..a.at + a.n + 1].move_from(h3apart[a.at + i..a.at + a.n]);
    h3apart[a.at + i] = H3Span { lo: lo, hi: end };
    a.n++;
    return end - lo;
}

// The rest of r, up to final, won't be read: its bytes go, so that read and
// upto stay within the run, which rx_ready and rx_put rely on.
fn rx_skip(r: H3Rx&, final: i64) {
    run_drop(r.data);
    apart_drop(r.apart);
    r.start = final;
    r.read = final;
    r.upto = final;
    r.high = final;
}

// The worker's byte pools: every stream's and level's bytes, as runs. The
// long runs, most of what clients hold, are apart, in whole multiples of
// H3_LONG: under a budget what's free among them goes back to the system, and
// no short run keeps a page of it.
reusable[] var h3short: u8[>..] = [];
reusable[] var h3long: u8[>..] = [];
let H3_LONG: i64 = 16384;
// The bytes of h3long's runs in use, and the length past which it gives back
// what's freed, or -1 while it doesn't: without a budget, and where the
// system can't take it (long_gives).
var h3long_live:  i64 = 0;
var h3short_live: i64 = 0;
var h3long_keep:  i64 = -1;
var h3long_even = false;

// The page calls (shim/shared.c): the bytes from s's start to a multiple of
// unit, or -1 where runs of whole units can't be given back; s, such a run,
// given back, to read as zeros, or false; and s kept to pages of the smallest
// size, which a run gives back at once.
extern fn pages_align(s: const u8[:], unit: i64) -> i64;
extern fn pages_give_back(s: u8[:]) -> bool;
extern fn pages_small(s: u8[:]);

// Has h3long give memory back once it's longer than keep, or never, for -1.
// Its runs start where the system's pages do from its first use on, or never.
fn long_gives(keep: i64) {
    if h3long.len == 0 && keep >= 0 {
        let skip = pages_align(h3long.alloc_slice(H3_LONG), H3_LONG);
        if skip > 0 { h3long.alloc_slice(skip); }
        h3long_live = h3long.len;
        h3long_even = skip >= 0;
    }
    h3long_keep = if h3long_even { keep } else { -1 };
}

// The most of h3long that's in memory: its length, or the runs in use and
// what it keeps.
fn long_held() -> i64 { if h3long_keep < 0 { h3long.len } else { min(h3long.len, h3long_live + h3long_keep) } }

// What a run of cap bytes takes of h3long: up to a quarter more, or
// H3_LONG, so that a run that grows a little at a time moves seldom.
fn long_span(cap: i64) -> i64 {
    var step = H3_LONG;
    while step * 8 < cap { step *= 2; }
    return (cap + step - 1) / step * step;
}

// A run of cap bytes, all zero.
fn run_new(cap: i64) -> H3Run {
    guard cap > 0 else { return H3Run { .. }; }
    if cap < H3_LONG {
        h3short_live += cap;
        return H3Run { at: h3short.index_of(h3short.alloc_slice(cap)[0]), cap: cap };
    }
    let was = h3long.len;
    let s = h3long.alloc_slice(long_span(cap));
    h3long_live += s.len;
    if h3long_keep >= 0 && h3long.len > was { pages_small(h3long[was..]); }
    return H3Run { at: h3long.index_of(s[0]), cap: cap };
}

fn run_of(bytes: const u8[:]) -> H3Run {
    let r = run_new(bytes.len);
    run_bytes(r).move_from(bytes);
    return r;
}

fn run_bytes(r: H3Run) -> u8[:] {
    return if r.cap < H3_LONG { h3short[r.at..r.at + r.cap] } else { h3long[r.at..r.at + r.cap] };
}

// Moves r to a run of cap bytes, no fewer, keeping its bytes.
fn run_grow(r: H3Run&, cap: i64) {
    if r.cap >= H3_LONG && long_span(cap) == long_span(r.cap) {
        r.cap = cap;
        return;
    }
    let to = run_new(cap);
    run_bytes(to)[..r.cap].move_from(run_bytes(r));
    run_drop(r);
    r = to;
}

// Adds bytes at r's end.
fn run_append(r: H3Run&, bytes: const u8[:]) {
    let had = r.cap;
    run_grow(r, had + bytes.len);
    run_bytes(r)[had..].move_from(bytes);
}

fn run_drop(r: H3Run&) {
    if r.cap >= H3_LONG {
        let s = h3long[r.at..r.at + long_span(r.cap)];
        if h3long_keep >= 0 && h3long.len > h3long_keep && !pages_give_back(s) { h3long_even = false; h3long_keep = -1; }
        h3long_live -= s.len;
        h3long.free_slice(s);
    } else if r.cap > 0 {
        h3short_live -= r.cap;
        h3short.free_slice(h3short[r.at..r.at + r.cap]);
    }
    r = H3Run { .. };
}

// Moves bytes [from, from + n) of r to its front.
fn run_shift(r: H3Run, from: i64, n: i64) {
    guard n > 0 else { return; }
    let b = run_bytes(r);
    b[..n].move_from(b[from..from + n]);
}

// Room in t for its offsets up to need: what's acknowledged goes from the
// front, and the run grows.
fn tx_room(t: H3Tx&, need: i64) {
    if need - t.start <= t.data.cap { return; }
    let keep = t.end - t.base;
    if t.base > t.start && keep <= t.data.cap {
        run_shift(t.data, t.base - t.start, keep);
        t.start = t.base;
        if need - t.start <= t.data.cap { return; }
    }
    run_grow(t.data, max(max(need - t.start, 2 * t.data.cap), 1024));
}

// Queues bytes on t.
fn tx_put(t: H3Tx&, bytes: const u8[:]) {
    guard bytes.len > 0 else { return; }
    tx_room(t, t.end + bytes.len);
    run_bytes(t.data)[t.end - t.start..][..bytes.len].move_from(bytes);
    t.end += bytes.len;
}

// t's bytes [lo, hi), which it holds.
fn tx_bytes(t: const H3Tx&, lo: i64, hi: i64) -> u8[:] {
    return run_bytes(t.data)[lo - t.start..hi - t.start];
}

// Bytes [lo, hi) acknowledged: false where there's no room to record them
// apart from the others, so that they're sent again, as if lost. Merging two
// spans would mark the bytes between them acknowledged.
fn tx_ack(t: H3Tx&, lo: i64, hi: i64) -> bool {
    spans_remove(t.lost, lo, hi);
    var kept = true;
    if lo <= t.base && hi > t.base {
        t.base = hi;
    } else if lo > t.base && !spans_add(t.acked, lo, hi) {
        tx_lost(t, lo, hi);
        kept = false;
    }
    loop {
        guard t.acked.s.len > 0 && t.acked.s[0].lo <= t.base else { break; }
        t.base = max(t.base, t.acked.s[0].hi);
        t.acked.s.remove_at(0);
    }
    // A merge of lost spans may reach below base, where tx_room can move
    // start past it.
    spans_remove(t.lost, 0, t.base);
    return kept;
}

// Moves what's left of t's bytes, once they're under an eighth of a long run,
// to one of their size: a response keeps its room while it goes out, which a
// client could make the most of by leaving its last bytes.
fn tx_slim(t: H3Tx&) {
    let left = t.end - t.base;
    guard t.data.cap >= 2 * H3_LONG && left * 8 < t.data.cap else { return; }
    let to = run_of(tx_bytes(t, t.base, t.end));
    run_drop(t.data);
    t.data = to;
    t.start = t.base;
}

// Bytes [lo, hi), sent, are lost: what of them isn't acknowledged is sent
// again.
fn tx_lost(t: H3Tx&, lo: i64, hi: i64) {
    let a = max(lo, t.base);
    guard a < hi else { return; }
    spans_cover(t.lost, a, hi);
    for g in t.acked.s { spans_remove(t.lost, g.lo, g.hi); }
}

// Whether t has bytes or its end to send.
fn tx_pending(t: const H3Tx&) -> bool {
    return t.lost.s.len > 0 || t.next < t.end || (t.fin && !t.fin_sent);
}

fn tx_done(t: const H3Tx&) -> bool { t.fin && t.fin_acked && t.base >= t.end }

fn tx_free(t: H3Tx&) {
    run_drop(t.data);
    t = H3Tx { .. };
}

// Stores bytes at offset off in r; false, and r as it was, where they reach
// past r.max, or would leave more gaps than it notes (rx_fits). Bytes before
// read, or there already, are dropped; arrived counts the others.
fn rx_put(r: H3Rx&, off: i64, bytes: const u8[:], arrived: i64&) -> bool {
    let end = off + bytes.len;
    guard end <= r.max && rx_fits(r, max(off, r.read), end) else { return false; }
    r.high = max(r.high, end);
    let lo = max(off, r.read);
    guard lo < end else { return true; }
    if end - r.start > r.data.cap {
        // Drop what's been read from the front, then grow.
        if r.read > r.start {
            let from = r.read - r.start;
            run_shift(r.data, from, min(r.high - r.read, r.data.cap - from));
            r.start = r.read;
        }
        if end - r.start > r.data.cap {
            run_grow(r.data, min(max(max(end - r.start, 2 * r.data.cap), 512), r.max - r.start));
        }
    }
    run_bytes(r.data)[lo - r.start..end - r.start].move_from(bytes[lo - off..]);
    arrived += rx_note(r, lo, end);
    return true;
}

fn rx_put(r: H3Rx&, off: i64, bytes: const u8[:]) -> bool {
    var arrived: i64 = 0;
    return rx_put(r, off, bytes, arrived);
}

// The bytes in r from read on that arrived without a gap: start <= read <=
// upto <= start + data.cap.
fn rx_ready(r: const H3Rx&) -> const u8[:] { run_bytes(r.data)[r.read - r.start..r.upto - r.start] }

// Marks n of rx_ready's bytes taken.
fn rx_take(r: H3Rx&, n: i64) { r.read += n; }

fn rx_free(r: H3Rx&) {
    run_drop(r.data);
    apart_drop(r.apart);
    r = H3Rx { .. };
}

// ---- The transport's state ----

// What a sent packet carried that matters once it's acknowledged or lost
// (RFC 9002, section 2): a stream's bytes and end, a level's CRYPTO bytes,
// or a frame this side sends again with its current value if it's lost.
let R_STREAM:          u8 = 0;
let R_CRYPTO:          u8 = 1;
let R_HANDSHAKE_DONE:  u8 = 2;
let R_MAX_DATA:        u8 = 3;
let R_MAX_STREAMS:     u8 = 4;
let R_MAX_STREAM_DATA: u8 = 5;
let R_RESET:           u8 = 6;
let R_STOP:            u8 = 7;
struct H3Ref { kind: u8, fin: bool, stream: i32, gen: u32, off: i64, len: i64 }

// A sent packet, until it's acknowledged or lost: one of its connection's
// list for its space, in packet number order.
struct H3Sent {
    conn:      i32,
    gen:       u32,
    pn:        i64,
    time:      i64,
    size:      i64,
    eliciting: bool,
    in_flight: bool,
    // A path MTU probe, whose loss isn't congestion (RFC 9000, section 14.4).
    probe: bool = false,
    // Its frames, h3refs[refs_at..refs_at + refs_n].
    refs_at: i64 = 0,
    refs_n:  i64 = 0,
    next:    i32 = -1,
}

fn sent_refs(p: const H3Sent&) -> H3Ref[:] { h3refs[p.refs_at..p.refs_at + p.refs_n] }

reusable var h3sent: H3Sent[>..] = [];
reusable[] var h3refs: H3Ref[>..] = [];

// A stream's kinds: a request (a client's bidirectional stream); a client's
// unidirectional stream, before its type is read, and as its type says; and
// this side's control stream.
let K_REQUEST:     u8 = 0;
let K_UNI:         u8 = 1;
let K_CONTROL_IN:  u8 = 2;
let K_ENCODER_IN:  u8 = 3;
let K_DECODER_IN:  u8 = 4;
let K_IGNORED_IN:  u8 = 5;
let K_CONTROL_OUT: u8 = 6;

// A stream's transport: its bytes each way, and the frames owed for it.
struct H3Strm {
    conn: i32 = -1,
    gen:  u32 = 0,
    id:   i64 = 0,
    kind: u8  = 0,
    rx:   H3Rx,
    tx:   H3Tx,
    // The handler's layer has bytes or the end to read here.
    readable: bool = false,
    // In its connection's ready list.
    due: bool = false,
    // In its connection's sending list.
    listed: bool = false,
    // Its exchange waits (later): counted in its connection's waits.
    waits: bool = false,
    // New bytes here are a request body's, as far as h3_request_in has read:
    // it stopped inside a DATA frame, or holds back what comes (h3_holds).
    in_body: bool = false,
    // How long its client has held its response, in ms, as the sweeps found
    // it (h3_sweep), or -1: since the client last acknowledged some of it.
    stalled: i64 = -1,
    // This side sent STOP_SENDING, or the client RESET_STREAM: the rest of
    // the request is dropped; and the client STOP_SENDING: the response is.
    rx_stopped: bool = false,
    tx_stopped: bool = false,
    // Frames owed: MAX_STREAM_DATA, RESET_STREAM, and STOP_SENDING, with
    // their codes.
    owe_max:    bool = false,
    owe_reset:  bool = false,
    owe_stop:   bool = false,
    reset_code: i64  = 0,
    stop_code:  i64  = 0,
    // The client has this side's RESET_STREAM (RFC 9000, section 3.2).
    reset_acked: bool = false,
    // Its exchange is over and it holds nothing: it waits for the client to
    // say how long it was, or to acknowledge its reset (h3_ended).
    spent:     bool = false,
    next_free: i32  = -1,
    // Its place in its connection's streams.
    at: i32 = -1,
}

reusable var h3strms: H3Strm[>..] = [];

// A packet number space (RFC 9000, section 12.3): Initial, Handshake, and
// application data, each with its own numbers, acknowledgments, and CRYPTO.
struct H3Space {
    next_pn: i64     = 0,
    recv:    QRanges = QRanges { .. },
    // When the largest packet number received arrived, for an ACK's delay.
    largest_at: i64 = 0,
    // Ack-eliciting packets received since this side last sent an ACK, and
    // when one is due.
    unacked:             i64 = 0,
    ack_at:              i64 = 0,
    largest_acked:       i64 = -1,
    largest_sent:        i64 = -1,
    loss_time:           i64 = 0,
    last_eliciting:      i64 = 0,
    eliciting_in_flight: i64 = 0,
    head:                i32 = -1,
    tail:                i32 = -1,
    crypto_tx:           H3Tx,
    crypto_rx:           H3Rx,
    // Probe packets owed by a PTO (RFC 9002, section 6.2.4).
    probes: i64 = 0,
}

let H3_OPEN:     u8 = 0;
let H3_CLOSING:  u8 = 1;
let H3_DRAINING: u8 = 2;

// A connection.
struct H3Conn {
    live:     bool      = false,
    gen:      u32       = 0,
    listener: i32       = 0,
    peer:     UdpPeer   = UdpPeer { len: 0, addr: [0; 28] },
    t:        tls::Conn = tls::Conn { .. },
    cid:      u64       = 0,
    // The client's first Destination Connection ID, its Source Connection
    // ID, and the one this side sends to.
    odcid:       u8[..20] = [],
    odcid_key:   u64      = 0,
    client_scid: u8[..20] = [],
    dcid:        u8[..20] = [],
    // The sequence number of dcid among the client's Connection IDs, and a
    // retired one whose RETIRE_CONNECTION_ID is owed, or -1.
    dcid_seq:    i64  = 0,
    owe_retire:  i64  = -1,
    state:       u8   = 0,
    shaken:      bool = false,
    params_read: bool = false,
    validated:   bool = false,
    rx_bytes:    i64  = 0,
    tx_bytes:    i64  = 0,
    sp:          H3Space[3],
    // 1-RTT's key phase (RFC 9001, section 6), the first packet received in
    // it, whether an ACK has gone out for one received in it, when the
    // previous phase's keys go, and packets sealed and failed.
    phase:       u8   = 0,
    phase_first: i64  = 0,
    phase_acked: bool = true,
    prev_until:  i64  = 0,
    sealed:      i64  = 0,
    forged:      i64  = 0,
    // RFC 9002's RTT estimate and NewReno.
    latest_rtt:     i64  = 0,
    srtt:           i64  = H3_INITIAL_RTT,
    rttvar:         i64  = H3_INITIAL_RTT / 2,
    min_rtt:        i64  = 0,
    has_rtt:        bool = false,
    first_rtt_at:   i64  = 0,
    pto_count:      i64  = 0,
    cwnd:           i64  = H3_INITIAL_WINDOW,
    ssthresh:       i64  = 0x7fffffffffffffff,
    in_flight:      i64  = 0,
    recovery_start: i64  = -1,
    // The largest datagram it sends, and its path MTU probe: one in flight,
    // the probes lost, and when the next may go.
    dg_max:      i64  = H3_DATAGRAM,
    probing:     bool = false,
    probes_lost: i64  = 0,
    probe_at:    i64  = 0,
    // The client's transport parameters, and flow control each way: what
    // this side may send on the connection, and has sent; what the client
    // may, has, and has had taken.
    peer_params: QParams = QParams { .. },
    tx_max:      i64     = 0,
    tx_total:    i64     = 0,
    rx_max:      i64     = H3_FIRST_CONN_WINDOW,
    rx_total:    i64     = 0,
    rx_read:     i64     = 0,
    // Of rx_read, the bytes that arrived and were taken, without those a
    // reset or a stopped stream skipped.
    rx_taken: i64 = 0,
    // Streams: the client's bidirectional ones opened, its limit, and those
    // closed, and the same for its unidirectional ones; this side's control
    // stream, and the client's control and QPACK streams; and the streams
    // open, by their index in h3strms.
    bidi_next:     i64  = 0,
    bidi_max:      i64  = H3_STREAMS,
    bidi_closed:   i64  = 0,
    uni_next:      i64  = 0,
    uni_max:       i64  = H3_UNI_STREAMS,
    uni_closed:    i64  = 0,
    control_out:   i32  = -1,
    control_in:    i32  = -1,
    encoder_in:    i32  = -1,
    decoder_in:    i32  = -1,
    settings_seen: bool = false,
    // The client's last MAX_PUSH_ID, which may only rise, and GOAWAY, which
    // may only fall (RFC 9114, sections 7.2.7 and 5.2).
    push_max:    i64  = -1,
    goaway_in:   i64  = 0x7fffffffffffffff,
    goaway_sent: bool = false,
    goaway_owed: bool = false,
    // When its budget for resets is whole again (h3_fault).
    resets_until: i64            = 0,
    streams:      i32[..H3_LIVE] = [],
    // The streams with work for the connection's next turn, so that a turn
    // doesn't visit every stream: readable, or a request that may close or
    // take MORE since its bytes went out or were acknowledged (strm_due).
    ready: i32[..H3_LIVE] = [],
    // The streams that may have bytes or their end to send, in the order
    // they're served in turn; a packet visits these, not every stream.
    sending: i32[..H3_LIVE] = [],
    // The bytes queued on its streams and not yet sent once (H3_QUEUED).
    queued: i64 = 0,
    turn:   i64 = 0,
    // Frames owed: HANDSHAKE_DONE, MAX_DATA, MAX_STREAMS, PATH_RESPONSE, and
    // a CONNECTION_CLOSE, with its code.
    owe_done:        bool  = false,
    owe_max_data:    bool  = false,
    owe_max_streams: bool  = false,
    owe_max_uni:     bool  = false,
    owe_path:        bool  = false,
    path_data:       u8[8] = [0; 8],
    // A stream owes MAX_STREAM_DATA, STOP_SENDING, or RESET_STREAM.
    owe_streams: bool = false,
    owe_close:   bool = false,
    close_app:   bool = false,
    close_code:  i64  = 0,
    close_frame: i64  = 0,
    close_sends: i64  = 0,
    close_until: i64  = 0,
    idle_at:     i64  = 0,
    // When a request stream last moved: a field section whole, new bytes of
    // a body (H3Strm.in_body), or bytes out acknowledged. Past the handshake,
    // a connection closes H3_IDLE_MS after it, whatever other packets keep
    // idle_at.
    moved_at: i64 = 0,
    // Since when it has taken or sent little for what's outstanding, and how
    // much that is (h3_paced); the request bytes kept for its exchanges; and
    // what it holds, at the worker's last count (h3_count).
    paced_at: i64 = 0,
    paced:    i64 = 0,
    kept:     i64 = 0,
    holds:    i64 = 0,
    // The request streams whose exchange waits (later): h3_rests.
    waits: i64 = 0,
    // When h3_sweep last saw it, and its moved_at then.
    swept_at: i64 = -1,
    swept_to: i64 = 0,
    // TLS paused at the ClientHello, for the program's chooser (h3_hello).
    hello: bool = false,
    // Listed for a flush after this pass's datagrams, and its timer.
    touched:  bool = false,
    timer_at: i64  = 0,
    // Past its idle timeout or its closing: the HTTP/3 layer's pass gives its
    // exchanges CLOSED and frees it.
    dead: bool = false,
}

reusable var h3conns: H3Conn[>..] = [];

// A connection's next timer, in a heap ordered by time; one whose connection
// has since moved its timer is skipped.
struct H3Timer { at: i64, conn: i32, gen: u32 }

// The worker's QUIC: connections by the Connection ID this side gave them,
// and by the client's first, which its Initials use until it hears this
// side's; the timers, a heap; the connections touched in a pass; and the
// datagrams received, and queued to send. A global that shrank could leave
// a reference the layers were handed dangling (spec §5.1), so these only
// grow, with the counts in use beside them, and the layers' scratch is the
// loop hooks' locals, handed down. Every worker gets a copy of the fixed
// globals, which commits their pages whether or not it serves HTTP/3, so the
// large ones grow on first use.
var h3by_cid:    dictionary<u64, i32>;
var h3by_odcid:  dictionary<u64, i32>;
var h3timers:    H3Timer[>..]       = [];
var h3timers_n:  i64                = 0;
var h3touched:   i32[>..]           = [];
var h3touched_n: i64                = 0;
var h3rx:        u8[>..]            = [];
var h3rx_sizes:  i32[H3_BATCH]      = [0; H3_BATCH];
var h3rx_peers:  UdpPeer[H3_BATCH]  = [UdpPeer { len: 0, addr: [0; 28] }; H3_BATCH];
var h3q:         u8[>..]            = [];
var h3q_len:     i64                = 0;
var h3tx_sizes:  i32[H3_TX_MAX]     = [0; H3_TX_MAX];
var h3tx_peers:  UdpPeer[H3_TX_MAX] = [UdpPeer { len: 0, addr: [0; 28] }; H3_TX_MAX];
var h3tx_count:  i64                = 0;
// The packets of the datagrams queued unsealed, h3seal_conn's, and where
// the queue stood before them (h3_seal_queued).
var h3seal:   tls::QuicPacket[>..] = [];
var h3seal_n: i64                  = 0;
var h3seal_conn = tls::Conn { .. };
var h3seal_q:     i64  = 0;
var h3seal_count: i64  = 0;
var h3tx_fd:      i32  = -1;
var h3gso:        bool = true;
var h3rng = rng { 0 };
var h3open: i64 = 0;
// When h3_sweep is due.
var h3sweep_at: i64  = 0;
var h3stopping: bool = false;
// The listeners' UDP sockets, Config.port's first; -1 for one without h3.
var h3fds: i32[..MAX_LISTENERS + 1] = [];
// The most connections, as Config.max_conns; those open whose client's
// address isn't validated yet (h3_crowded); and the key of the worker's
// Retry tokens.
var h3max_conns: i64    = 0;
var h3unproven:  i64    = 0;
var h3token_key: u8[32] = [0; 32];
// The last H3_MEMOS response heads h3_head_block encoded, as the handler
// wrote them, and their field sections, which name the static table alone,
// so any connection may take them: a route's heads repeat within a second,
// and the Huffman coding of their values is most of the encoding's cost.
// Enough for a page's files taken in turn; the oldest goes first.
let H3_MEMO = 512;
let H3_MEMOS = 32;
var h3memo_head:      u8[>..]       = [];
var h3memo_head_len:  i64[H3_MEMOS] = [0; H3_MEMOS];
var h3memo_block:     u8[>..]       = [];
var h3memo_block_len: i64[H3_MEMOS] = [0; H3_MEMOS];
var h3memo_next:      i64           = 0;

// The last request field section h3_field_section decoded and accepted, and
// what it found there: a client sends the same section request after
// request. The decoding names the static table alone, so it depends on the
// bytes and max_head, which a reuse checks again.
let H3_FIELDS_MEMO = 256;
struct H3FieldsMemo {
    section: u8[..H3_FIELDS_MEMO]     = [],
    fields:  u8[..2 * H3_FIELDS_MEMO] = [],
    pseudo:  u8[..2 * H3_FIELDS_MEMO] = [],
    size:    i64                      = 0,
    m0:      i64                      = -1, m1: i64 = -1,
    p0:      i64                      = -1, p1: i64 = -1,
    a0:      i64                      = -1, a1: i64 = -1,
    scheme:  bool                     = false,
    web:     bool                     = false,
    host:    bool                     = false,
    length:  i64                      = -1,
    unmet:   bool                     = false,
}
var h3fields_memo = H3FieldsMemo { .. };

// The keys its UDP sockets are armed with, below the listeners' tags on
// either loop, and above any exchange's key (later_draw).
let H3_KEY_BASE: u64 = 0xFFFFFFFFFFFFFFF0;
fn h3_key(k: i64) -> u64 { H3_KEY_BASE - (k as u64) }

fn h3_space_key(s: i64) -> i64 { if s == 0 { tls::QUIC_INITIAL } else if s == 1 { tls::QUIC_HANDSHAKE } else { tls::QUIC_APP } }

// ---- Streams ----

fn strm_alloc(ci: i64, id: i64, kind: u8) -> i64 {
    let s = H3Strm { conn: ci as i32, id: id, kind: kind, rx: H3Rx { .. }, tx: H3Tx { .. }, .. };
    let k = h3strms.alloc_index(s);
    h3strms_live++;
    h3strms[k].gen = h3_next_gen();
    let c .= h3conns[ci];
    h3strms[k].at = c.streams.len as i32;
    c.streams.push(k as i32);
    return k;
}

fn strm_owes(k: i64) { h3conns[h3strms[k].conn].owe_streams = true; }

fn strm_sends(k: i64) {
    let st .= h3strms[k];
    guard !st.listed else { return; }
    st.listed = true;
    h3conns[st.conn].sending.push(k as i32);
}

fn strm_due(ci: i64, k: i64) {
    let st .= h3strms[k];
    guard !st.due else { return; }
    st.due = true;
    h3conns[ci].ready.push(k as i32);
}

// Sets whether stream k's exchange waits.
fn strm_waits(k: i64, waits: bool) {
    let st .= h3strms[k];
    guard st.waits != waits else { return; }
    st.waits = waits;
    h3conns[st.conn].waits += if waits { 1 } else { -1 };
}

fn strm_readable(ci: i64, k: i64) {
    h3strms[k].readable = true;
    strm_due(ci, k);
}

fn strm_find(c: const H3Conn&, id: i64) -> i64 {
    // The client's streams open in order: one at or past the next isn't open
    // yet, the usual case for a request's first frame.
    if id & 1 == 0 && id >> 2 >= (if id & 2 != 0 { c.uni_next } else { c.bidi_next }) { return -1; }
    for k in c.streams { if h3strms[k].id == id { return k; } }
    return -1;
}

// Frees stream k, a request whose exchange is over: a client's stream
// closed gives its credit back once half of it is spent.
fn strm_close(ci: i64, k: i64) {
    let c .= h3conns[ci];
    let s .= h3strms[k];
    if s.kind == K_REQUEST {
        c.bidi_closed++;
        if c.bidi_max - c.bidi_closed <= H3_STREAMS / 2 { c.owe_max_streams = true; }
    }
    strm_waits(k, false);
    // What a stopped stream never sent.
    c.queued -= max(s.tx.end - s.tx.next, 0);
    rx_free(s.rx);
    tx_free(s.tx);
    s.conn = -1;
    s.id = -1;
    // The streams' order doesn't matter: the last takes k's place.
    let last: i64 = c.streams[c.streams.len - 1];
    c.streams[s.at] = last as i32;
    h3strms[last].at = s.at;
    c.streams.pop();
    if s.listed {
        s.listed = false;
        var at = 0;
        while at < c.sending.len && c.sending[at] != k { at++; }
        if at < c.sending.len { c.sending.remove_at(at); }
    }
    // Closed outside its connection's turn, or readable while it waits on a
    // full queue (H3_QUEUED): its slot's next stream mustn't find it listed.
    s.readable = false;
    if s.due {
        s.due = false;
        var at = 0;
        while at < c.ready.len && c.ready[at] != k { at++; }
        if at < c.ready.len { c.ready.remove_at(at); }
    }
    h3strms.free(k);
    h3strms_live--;
}

// ---- Connections ----

// A random 8-byte Connection ID no connection of this worker has, or 0 when
// the OS gives no random bytes. The bytes are the OS's, not h3rng's, whose
// output predicts its next: one CID must not link to another (RFC 9000,
// section 5.1).
fn h3_new_cid() -> u64 {
    var b: u8[8] = [0; 8];
    loop {
        guard random_bytes(b) else { return 0; }
        let v = h3_cid_of(b);
        if v != 0 && !h3by_cid.contains(v) { return v; }
    }
}

fn h3_cid_bytes(v: u64, out: u8[..20]&) {
    out.clear();
    for i in 8 { out.push((v >> (56 - 8 * i)) as! u8); }
}

fn h3_cid_of(b: const u8[:]) -> u64 {
    var v: u64 = 0;
    for x in b[..min(b.len, 8)] { v = (v << 8) | x; }
    return v;
}

// h3by_odcid's key for a client's first DCID: SipHash-1-3 of it under the
// worker's secret, h3odcid_k, so that a client can't choose DCIDs whose keys
// share a probe run, as it could with std's hash, which has no secret.
var h3odcid_k: u64[2] = [0, 0];

fn sip_rotl(x: u64, n: u64) -> u64 { (x << n) | (x >> (64 - n)) }

fn sip_round(v: u64[4]&) {
    v[0] = v[0] + v[1]; v[1] = sip_rotl(v[1], 13) ^ v[0]; v[0] = sip_rotl(v[0], 32);
    v[2] = v[2] + v[3]; v[3] = sip_rotl(v[3], 16) ^ v[2];
    v[0] = v[0] + v[3]; v[3] = sip_rotl(v[3], 21) ^ v[0];
    v[2] = v[2] + v[1]; v[1] = sip_rotl(v[1], 17) ^ v[2]; v[2] = sip_rotl(v[2], 32);
}

fn h3_odcid_key(b: const u8[:]) -> u64 {
    let k0 = h3odcid_k[0];
    let k1 = h3odcid_k[1];
    var v: u64[4] = [k0 ^ 0x736f6d6570736575, k1 ^ 0x646f72616e646f6d, k0 ^ 0x6c7967656e657261, k1 ^ 0x7465646279746573];
    var i = 0;
    loop {
        // Each 8 bytes little-endian, the last with the length in its top byte.
        let n = min(b.len - i, 8);
        var m: u64 = 0;
        for j in n { m = m | (b[i + j] as u64) << (8 * j); }
        if n < 8 { m = m | (b.len as! u64) << 56; }
        v[3] = v[3] ^ m;
        sip_round(v);
        v[0] = v[0] ^ m;
        if n < 8 { break; }
        i += 8;
    }
    v[2] = v[2] ^ 0xff;
    for r in 3 { sip_round(v); }
    return v[0] ^ v[1] ^ v[2] ^ v[3];
}

// ---- Address validation (RFC 9000, section 8.1) ----
//
// An Initial may come from an address that isn't its sender's, and a
// connection holds tens of KB. So those whose client hasn't shown that it
// receives at its address go sooner (H3_PROVE_MS, long enough for a slow
// client's third PTO), and past h3_crowded a client shows it first, by a
// Retry, which costs this side nothing to have sent.

let H3_PROVE_MS = 10000;
let H3_TOKEN_MS = 10000;
let H3_UNPROVEN = 1024;
// A Retry's token: H3_TOKEN, the time in 8 bytes, the first Initial's
// Destination Connection ID, and the tag of these, the Retry's Source
// Connection ID, and the client's address.
let H3_TOKEN: u8 = 0x52;
let H3_TOKEN_HEAD = 9;

// Whether a new client must validate its address before it has a connection:
// also at the cap, where it takes another's place (h3_give_way), so that
// Initials from false addresses can't end the connections that are there.
fn h3_crowded() -> bool { h3open >= h3max_conns || h3unproven >= clamp(h3max_conns / 4, 1, H3_UNPROVEN) }

// roomy's state for the worker's QUIC connections: those that may give way at
// the cap, and whether the last scan kept every one, until h3_sweep.
var h3spare: Quiet[>..<] = [];
var h3known: bool        = false;

// When connection ci last moved, if it may give way at the cap, or NOT_QUIET:
// past its handshake, with every request over and its response acknowledged.
fn h3_quiet_at(ci: i64) -> i64 {
    let c .= h3conns[ci];
    guard c.live && c.state == H3_OPEN && c.shaken && c.waits == 0 && h3_all_spent(c) else { return NOT_QUIET; }
    return c.moved_at;
}

// Whether another connection fits, once h3spare's last gives way at the cap.
// With none quiet, a scan comes once a sweep at most, however many ask.
fn h3_room() -> bool {
    guard h3open >= h3max_conns else { return true; }
    var unread = false;
    return roomy(h3spare, h3known, unread, h3conns.len) { ci => h3_quiet_at(ci) };
}

fn h3_token_data(token: const u8[:], scid: const u8[:], peer: const UdpPeer&, out: u8[>..]&) {
    out.push(peer.len as! u8);
    out.append(peer.addr[..peer.len]);
    out.append(token);
    out.append(scid);
}

// What the Initial h's token says: 0 for none, as another server's is; 1
// for this worker's own, still valid for peer, with the first Initial's
// Destination Connection ID; or -1 for one that isn't. Such an Initial is
// dropped (section 8.1.3): a client takes one Retry, so no other would help
// it, and it gives up or connects again.
fn h3_token(h: const QHeader&, peer: const UdpPeer&, now: i64) -> i64, const u8[:] {
    let t = h.token;
    let end = t.len - 16;
    guard end >= H3_TOKEN_HEAD + 8 && end <= H3_TOKEN_HEAD + 20 && t[0] == H3_TOKEN else { return 0, t[..0]; }
    var data: u8[>..] = [];
    h3_token_data(t[..end], h.dcid, peer, data);
    guard tls::quic_token_ok(h3token_key, data, t[end..]) else { return -1, t[..0]; }
    let age = now - h3_cid_of(t[1..H3_TOKEN_HEAD]) as! i64;
    guard age >= 0 && age <= H3_TOKEN_MS else { return -1, t[..0]; }
    return 1, t[H3_TOKEN_HEAD..end];
}

// Answers the Initial h with a Retry (section 17.2.5), about 100 bytes, and
// keeps nothing. With no room it stays silent: the token would run out while
// the client waits, where its own Initials, sent again, find room later. w is
// scratch.
fn h3_retry(w: u8[>..]&, k: i64, h: const QHeader&, peer: const UdpPeer&, now: i64) {
    guard !h3stopping && h.dcid.len >= 8 && h3_room() else { return; }
    var scid: u8[..20] = [];
    let cid = h3_new_cid();
    guard cid != 0 && h3_tx_begin(k, peer) else { return; }
    h3_cid_bytes(cid, scid);
    var time: u8[..20] = [];
    h3_cid_bytes(now as! u64, time);
    var token: u8[>..] = [H3_TOKEN];
    token.append(time);
    token.append(h.dcid);
    var data: u8[>..] = [];
    h3_token_data(token, scid, peer, data);
    guard tls::quic_token_tag(h3token_key, data, token) else { return; }
    w.clear();
    quic_write_retry(w, h.scid, scid, token);
    guard tls::quic_retry_tag(h.dcid, w) else { return; }
    h3_tx_end(k, peer, w);
}

// The client of connection ci receives at its address: the handshake has
// the rest of its time.
fn h3_prove(ci: i64) {
    let c .= h3conns[ci];
    guard !c.validated else { return; }
    c.validated = true;
    h3unproven--;
    if !c.shaken { c.idle_at += H3_IDLE_MS - H3_PROVE_MS; }
}

// The transport parameters this side sends for a connection: odcid is the
// client's first Destination Connection ID, and retry the one it uses after
// a Retry, or "".
fn h3_params(odcid: const u8[:], cid: const u8[:], retry: const u8[:], out: u8[>..]&) {
    quic_param_bytes(out, QT_ORIGINAL_DCID, odcid);
    if retry.len > 0 { quic_param_bytes(out, QT_RETRY_SCID, retry); }
    quic_param_bytes(out, QT_INITIAL_SCID, cid);
    quic_param_int(out, QT_MAX_IDLE_TIMEOUT, H3_IDLE_MS);
    quic_param_int(out, QT_MAX_UDP_PAYLOAD_SIZE, H3_SLOT);
    quic_param_int(out, QT_INITIAL_MAX_DATA, H3_FIRST_CONN_WINDOW);
    quic_param_int(out, QT_INITIAL_MAX_STREAM_DATA_BIDI_REMOTE, H3_FIRST_STREAM_WINDOW);
    quic_param_int(out, QT_INITIAL_MAX_STREAM_DATA_UNI, H3_FIRST_STREAM_WINDOW);
    quic_param_int(out, QT_INITIAL_MAX_STREAMS_BIDI, H3_STREAMS);
    quic_param_int(out, QT_INITIAL_MAX_STREAMS_UNI, H3_UNI_STREAMS);
    quic_param_int(out, QT_MAX_ACK_DELAY, H3_MAX_ACK_DELAY);
    qv_put(out, QT_DISABLE_ACTIVE_MIGRATION);
    qv_put(out, 0);
}

// A connection for a client's first Initial, as h3.dcid and h3.scid name
// it: its index, or -1 when the worker stops, or it or TLS can't make one.
// Whether the worker has room is h3_datagram's to ask (h3_room). After a Retry, which validated peer, odcid is the Destination
// Connection ID from its token.
fn h3_accept(ctx: tls::Context, k: i64, h: const QHeader&, peer: const UdpPeer&, now: i64, odcid: const u8[:] = "") -> i64 {
    guard !h3stopping && h.dcid.len >= 8 else { return -1; }
    let cid = h3_new_cid();
    guard cid != 0 else { return -1; }
    var cid_bytes: u8[..20] = [];
    h3_cid_bytes(cid, cid_bytes);
    var params: u8[>..] = [];
    if odcid.len > 0 { h3_params(odcid, cid_bytes, h.dcid, params); } else { h3_params(h.dcid, cid_bytes, "", params); }
    let t = tls::quic_accept(ctx, h.dcid, params);
    guard tls::ok(t) else { return -1; }
    let ci = h3conns.alloc_index(H3Conn { sp: [H3Space { crypto_tx: H3Tx { .. }, crypto_rx: H3Rx { .. }, .. }; 3], .. });
    let c .= h3conns[ci];
    c.gen = h3_next_gen();
    c.live = true;
    c.listener = k as i32;
    c.peer = peer;
    quic_set_peer(ci, peer);
    c.t = t;
    c.cid = cid;
    for b in h.dcid { c.odcid.push(b); }
    for b in h.scid { c.client_scid.push(b); c.dcid.push(b); }
    c.odcid_key = h3_odcid_key(h.dcid);
    c.validated = odcid.len > 0;
    if !c.validated { h3unproven++; }
    c.idle_at = now + (if c.validated { H3_IDLE_MS } else { H3_PROVE_MS });
    c.moved_at = now;
    c.paced_at = now;
    // A ClientHello and the client's Handshake flight need a few KB, and an
    // Initial from any address can have this held until the idle timeout
    // (RFC 9000, section 7.5, asks for 4,096 bytes).
    for &s in c.sp { s.crypto_rx.max = 1 << 14; }
    h3by_cid.insert(cid, ci as i32);
    h3by_odcid.insert(c.odcid_key, ci as i32);
    h3open++;
    return ci;
}

// Frees connection ci and everything it holds.
fn h3_free(ci: i64) {
    let c .= h3conns[ci];
    guard c.live else { return; }
    for s in 3 { sent_drop_space(ci, s); }
    let open = c.streams;
    for k in open { strm_close(ci, k); }
    for &s in c.sp {
        tx_free(s.crypto_tx);
        rx_free(s.crypto_rx);
    }
    tls::free(c.t);
    if !c.validated { h3unproven--; }
    h3by_cid.remove(c.cid);
    let o = ::get(h3by_odcid, c.odcid_key);
    if o && o == ci as i32 { h3by_odcid.remove(c.odcid_key); }
    c.live = false;
    quic_set_peer(ci, UdpPeer { len: 0, addr: [0; 28] });
    c.t = tls::Conn { .. };
    h3conns.free(ci);
    h3open--;
}

// The connection a packet's Destination Connection ID names, or -1. ::get is
// the dictionary's, which http.client's get would hide.
fn h3_lookup(dcid: const u8[:], long: bool) -> i64 {
    if dcid.len == H3_CID_LEN {
        let k = ::get(h3by_cid, h3_cid_of(dcid));
        if k { return k; }
    }
    guard long else { return -1; }
    let o = ::get(h3by_odcid, h3_odcid_key(dcid));
    guard o else { return -1; }
    let ci: i64 = o;
    guard h3conns[ci].live && h3conns[ci].odcid == dcid else { return -1; }
    return ci;
}

// Ends connection ci with a CONNECTION_CLOSE of code (a transport one, or
// app's), and keeps it closing for three PTOs, answering what arrives with
// the close again (RFC 9000, section 10.2.1).
fn h3_close_conn(ci: i64, app: bool, code: i64, frame: i64, now: i64) {
    let c .= h3conns[ci];
    guard c.state == H3_OPEN else { return; }
    c.state = H3_CLOSING;
    c.owe_close = true;
    c.close_app = app;
    c.close_code = code;
    c.close_frame = frame;
    c.close_until = now + 3 * pto_ms(c, 2);
    h3_touch(ci);
}

fn h3_touch(ci: i64) {
    let c .= h3conns[ci];
    guard !c.touched else { return; }
    c.touched = true;
    if h3touched_n < h3touched.len { h3touched[h3touched_n] = ci as i32; } else { h3touched.push(ci as i32); }
    h3touched_n++;
}

// The timers' heap, by time, in h3timers[..h3timers_n].
fn h3_timer_push(t: H3Timer) {
    // Every packet moves its connection's timer, up to 30 s ahead, so those
    // passed over would come to far more than the connections.
    if h3timers_n >= 64 + 4 * h3open {
        let all = h3timers_n;
        h3timers_n = 0;
        for i in all {
            let x = h3timers[i];
            if h3_timer_stands(x) { h3_timer_add(x); }
        }
    }
    h3_timer_add(t);
}

// Whether t is still its connection's timer.
fn h3_timer_stands(t: H3Timer) -> bool {
    let c .= h3conns[t.conn];
    return c.live && c.gen == t.gen && c.timer_at == t.at;
}

fn h3_timer_add(t: H3Timer) {
    if h3timers_n < h3timers.len { h3timers[h3timers_n] = t; } else { h3timers.push(t); }
    var i = h3timers_n;
    h3timers_n++;
    while i > 0 {
        let up = (i - 1) / 2;
        guard h3timers[up].at > h3timers[i].at else { break; }
        let x = h3timers[up];
        h3timers[up] = h3timers[i];
        h3timers[i] = x;
        i = up;
    }
}

fn h3_timer_pop() -> H3Timer {
    let top = h3timers[0];
    h3timers_n--;
    h3timers[0] = h3timers[h3timers_n];
    var i = 0;
    loop {
        let l = 2 * i + 1;
        guard l < h3timers_n else { break; }
        let r = l + 1;
        let m = if r < h3timers_n && h3timers[r].at < h3timers[l].at { r } else { l };
        guard h3timers[m].at < h3timers[i].at else { break; }
        let x = h3timers[m];
        h3timers[m] = h3timers[i];
        h3timers[i] = x;
        i = m;
    }
    return top;
}

// ---- Loss recovery and congestion control (RFC 9002) ----

// The PTO's period for space s, without the backoff.
fn pto_ms(c: const H3Conn&, s: i64) -> i64 {
    var d = c.srtt + max(4 * c.rttvar, H3_GRANULARITY);
    if s == 2 { d += c.peer_params.max_ack_delay; }
    return d;
}

fn rtt_sample(c: H3Conn&, latest: i64, ack_delay: i64, now: i64) {
    c.latest_rtt = latest;
    if !c.has_rtt {
        c.has_rtt = true;
        c.min_rtt = latest;
        c.srtt = latest;
        c.rttvar = latest / 2;
        c.first_rtt_at = now;
        return;
    }
    c.min_rtt = min(c.min_rtt, latest);
    var adjusted = latest;
    let delay = if c.shaken { min(ack_delay, c.peer_params.max_ack_delay) } else { ack_delay };
    if latest >= c.min_rtt + delay { adjusted = latest - delay; }
    c.rttvar = (3 * c.rttvar + abs(c.srtt - adjusted)) / 4;
    c.srtt = (7 * c.srtt + adjusted) / 8;
}

// Appends sent packet p to the end of its space's list.
fn sent_add(ci: i64, s: i64, p: H3Sent) {
    let k = h3sent.alloc_index(p) as i32;
    h3sent_live++;
    let sp .= h3conns[ci].sp[s];
    if sp.tail >= 0 { h3sent[sp.tail].next = k; } else { sp.head = k; }
    sp.tail = k;
}

// Takes sent packet k, before it in prev, out of space s's list.
fn sent_unlink(ci: i64, s: i64, prev: i32, k: i32) {
    let sp .= h3conns[ci].sp[s];
    let next = h3sent[k].next;
    if prev >= 0 { h3sent[prev].next = next; } else { sp.head = next; }
    if sp.tail == k { sp.tail = prev; }
    let p .= h3sent[k];
    if p.refs_n > 0 { h3refs.free_slice(h3refs[p.refs_at..p.refs_at + p.refs_n]); }
    h3refs_live -= p.refs_n;
    p.refs_n = 0;
    h3sent.free(k);
    h3sent_live--;
}

// Discards space s's sent packets, as its keys go: they no longer count in
// flight (RFC 9002, section 6.4).
fn sent_drop_space(ci: i64, s: i64) {
    let c .= h3conns[ci];
    var k = c.sp[s].head;
    while k >= 0 {
        let next = h3sent[k].next;
        if h3sent[k].in_flight { c.in_flight -= h3sent[k].size; }
        sent_unlink(ci, s, -1, k);
        k = next;
    }
    c.sp[s].eliciting_in_flight = 0;
    c.sp[s].loss_time = 0;
}

// A sent packet's frames, acknowledged. Returns whether they held a request
// stream's bytes or its end.
fn refs_acked(ci: i64, s: i64, refs: const H3Ref[:]) -> bool {
    var moved = false;
    for r in refs {
        if r.kind == R_CRYPTO {
            tx_ack(h3conns[ci].sp[s].crypto_tx, r.off, r.off + r.len);
        } else if r.kind == R_STREAM {
            let st .= h3strms[r.stream];
            if st.conn == ci && st.gen == r.gen {
                if !tx_ack(st.tx, r.off, r.off + r.len) { strm_sends(r.stream); }
                if blocked_share >= 0 { tx_slim(st.tx); }
                if r.fin { st.tx.fin_acked = true; }
                if st.kind == K_REQUEST && (r.len > 0 || r.fin) {
                    moved = true;
                    st.stalled = -1;
                    if tx_done(st.tx) { strm_due(ci, r.stream); }
                }
            }
        } else if r.kind == R_RESET {
            let st .= h3strms[r.stream];
            if st.conn == ci && st.gen == r.gen {
                st.reset_acked = true;
                st.owe_reset = false;
                strm_due(ci, r.stream);
            }
        }
    }
    return moved;
}

// A sent packet's frames, lost: sent again, with current values where they
// carry one.
fn refs_lost(ci: i64, s: i64, refs: const H3Ref[:]) {
    let c .= h3conns[ci];
    for r in refs {
        if r.kind == R_CRYPTO {
            tx_lost(c.sp[s].crypto_tx, r.off, r.off + r.len);
            continue;
        }
        if r.kind == R_HANDSHAKE_DONE { c.owe_done = true; continue; }
        if r.kind == R_MAX_DATA { c.owe_max_data = true; continue; }
        if r.kind == R_MAX_STREAMS {
            if r.fin { c.owe_max_uni = true; } else { c.owe_max_streams = true; }
            continue;
        }
        let st .= h3strms[r.stream];
        guard st.conn == ci && st.gen == r.gen else { continue; }
        match r.kind {
            R_STREAM => {
                if !st.tx_stopped {
                    if r.len > 0 { tx_lost(st.tx, r.off, r.off + r.len); }
                    if r.fin && !st.tx.fin_acked { st.tx.fin_sent = false; }
                    strm_sends(r.stream);
                }
            },
            R_MAX_STREAM_DATA => { st.owe_max = true; strm_owes(r.stream); },
            R_RESET => { if !st.reset_acked { st.owe_reset = true; strm_owes(r.stream); } },
            // Once the client said how long the stream was, it has stopped.
            R_STOP => { if st.rx.fin < 0 { st.owe_stop = true; strm_owes(r.stream); } },
            _ => {},
        }
    }
}

// Space s's packets that RFC 9002's thresholds declare lost (section 6.1),
// with NewReno's response (section 7.3) and persistent congestion (7.6).
fn detect_lost(ci: i64, s: i64, now: i64) {
    let c .= h3conns[ci];
    let sp .= c.sp[s];
    sp.loss_time = 0;
    guard sp.largest_acked >= 0 else { return; }
    let delay = max((9 * max(c.latest_rtt, c.srtt)) / 8, H3_GRANULARITY);
    let lost_before = now - delay;
    var prev: i32 = -1;
    var k = sp.head;
    var any = false;
    var newest_lost: i64 = -1;
    var oldest_lost: i64 = 0x7fffffffffffffff;
    while k >= 0 {
        let p = h3sent[k];
        guard p.pn <= sp.largest_acked else { break; }
        if p.time <= lost_before || p.pn <= sp.largest_acked - H3_PACKET_THRESHOLD {
            if p.in_flight { c.in_flight -= p.size; }
            if p.eliciting {
                sp.eliciting_in_flight--;
                if !p.probe {
                    oldest_lost = min(oldest_lost, p.time);
                    newest_lost = max(newest_lost, p.time);
                }
            }
            if p.probe { probe_lost(c, now); }
            refs_lost(ci, s, sent_refs(p));
            any = any || (p.in_flight && !p.probe);
            let next = p.next;
            sent_unlink(ci, s, prev, k);
            k = next;
            continue;
        }
        let at = p.time + delay;
        sp.loss_time = if sp.loss_time == 0 { at } else { min(sp.loss_time, at) };
        prev = k;
        k = p.next;
    }
    guard any else { return; }
    if newest_lost > c.recovery_start {
        c.recovery_start = now;
        c.ssthresh = max(c.cwnd / 2, H3_MIN_WINDOW);
        c.cwnd = c.ssthresh;
    }
    let persistent = (c.srtt + max(4 * c.rttvar, H3_GRANULARITY) + c.peer_params.max_ack_delay) * 3;
    if c.has_rtt && oldest_lost > c.first_rtt_at && newest_lost - oldest_lost > persistent {
        c.cwnd = H3_MIN_WINDOW;
        c.recovery_start = now;
        // A path that stopped carrying the probed size (RFC 8899, section
        // 4.3), until a later probe finds it again.
        if c.dg_max > H3_DATAGRAM {
            c.dg_max = H3_DATAGRAM;
            c.probe_at = now + H3_PROBE_AGAIN_MS;
        }
    }
}

// A path MTU probe was lost: another goes, or after H3_PROBE_AGAIN_MS.
fn probe_lost(c: H3Conn&, now: i64) {
    c.probing = false;
    c.probes_lost++;
    if c.probes_lost >= H3_PROBE_TRIES {
        c.probes_lost = 0;
        c.probe_at = now + H3_PROBE_AGAIN_MS;
    }
}

// An ACK frame's ranges for space s, highest first, and its largest and
// delay: packets acknowledged leave flight, the RTT is sampled, NewReno
// grows, and the losses it reveals are detected. False for one that
// acknowledges a packet never sent, a PROTOCOL_VIOLATION.
fn on_ack(ci: i64, s: i64, ranges: const QRange[:], largest: i64, delay: i64, now: i64) -> bool {
    let c .= h3conns[ci];
    let sp .= c.sp[s];
    guard largest <= sp.largest_sent else { return false; }
    var newly_largest = false;
    var largest_time: i64 = 0;
    var largest_eliciting = false;
    var prev: i32 = -1;
    var k = sp.head;
    var acked_any = false;
    while k >= 0 {
        let p = h3sent[k];
        // The list is in packet number order: what follows wasn't acknowledged.
        guard p.pn <= largest else { break; }
        var hit = false;
        for g in ranges { if p.pn >= g.lo && p.pn <= g.hi { hit = true; } }
        if !hit {
            prev = k;
            k = p.next;
            continue;
        }
        acked_any = true;
        if p.pn == largest {
            newly_largest = true;
            largest_time = p.time;
            largest_eliciting = p.eliciting;
        }
        if p.in_flight {
            c.in_flight -= p.size;
            // NewReno grows outside recovery (section 7.3.2).
            if p.time > c.recovery_start {
                let more = if c.cwnd < c.ssthresh { p.size } else { c.dg_max * p.size / c.cwnd };
                c.cwnd = min(c.cwnd + more, h3window_max);
            }
        }
        // The probe's datagram, one packet, is the path's size now.
        if p.probe {
            c.probing = false;
            c.probes_lost = 0;
            c.dg_max = max(c.dg_max, p.size);
            c.probe_at = 0x7fffffffffffffff;
        }
        if p.eliciting { sp.eliciting_in_flight--; }
        if refs_acked(ci, s, sent_refs(p)) {
            c.moved_at = now;
            h3_paced(c, p.size, now);
        }
        let next = p.next;
        sent_unlink(ci, s, prev, k);
        k = next;
    }
    // An ACK-only packet has no record, but its number counts here, and shows
    // those before it lost as another's does. They leave the list, so that
    // the hundreds of ACKs a packet has room for don't each walk what's in flight.
    let raised = largest > sp.largest_acked;
    if raised { sp.largest_acked = largest; }
    guard acked_any else {
        if raised { detect_lost(ci, s, now); }
        return true;
    }
    if newly_largest && largest_eliciting {
        let exp = if s == 2 { c.peer_params.ack_delay_exponent } else { 0 };
        // Past 2^40 a delay exceeds any max_ack_delay at every exponent (at
        // most 20), and shifting more could wrap.
        let delay_ms = if s == 2 { (min(delay, 1 << 40) << exp) / 1000 } else { 0 };
        rtt_sample(c, max(now - largest_time, 0), delay_ms, now);
    }
    detect_lost(ci, s, now);
    // A client that still validates this side's address may be blocked by
    // the PTO's reset (section 6.2.1); a server's address needs no proof.
    c.pto_count = 0;
    return true;
}

// What connection c has outstanding: the bytes of its responses unsent or
// unacknowledged, and of its requests unread or kept. A request's gaps
// count, though h3_paced counts only what came: a stream's run reaches to
// its furthest byte, so this side holds their room.
fn h3_outstanding(c: const H3Conn&) -> i64 { c.queued + c.in_flight + c.rx_total - c.rx_read + c.kept }

// n bytes of a request or a response of connection c's moved. Its pace starts
// again once an eighth of what's outstanding has, and at least H3_PACE: one
// that takes a few bytes now and then counts as the one that takes none does,
// and what a client must move grows with what it has this side hold.
let H3_PACE: i64 = 16384;
fn h3_paced(c: H3Conn&, n: i64, now: i64) {
    c.paced += n;
    if c.paced >= max(H3_PACE, h3_outstanding(c) / 8) {
        c.paced = 0;
        c.paced_at = now;
    }
}

// Connection c's turn: next to nothing outstanding, it owes no pace yet.
fn h3_rested(c: H3Conn&, now: i64) {
    guard h3_outstanding(c) < H3_PACE else { return; }
    c.paced = 0;
    c.paced_at = now;
}

// The idle timeout, from the last packet received: the shorter of the two
// sides', and no less than three PTOs (RFC 9000, section 10.1).
fn h3_idle_ms(c: const H3Conn&) -> i64 {
    let theirs = c.peer_params.max_idle_timeout;
    return max(if theirs > 0 { min(H3_IDLE_MS, theirs) } else { H3_IDLE_MS }, 3 * pto_ms(c, 2));
}

// Whether request stream st's response has bytes or its end that the client
// hasn't acknowledged.
fn strm_owed(st: const H3Strm&) -> bool {
    return st.kind == K_REQUEST && !st.tx_stopped && (st.tx.base < st.tx.end || st.tx.fin && !st.tx.fin_acked);
}

// Whether connection c waits for its handlers alone: a request's exchange
// waits (later), and the client has acknowledged every response's bytes. As
// h2_waits does on h2, that leaves it to later's limit, for as long as the
// client answers PINGs (h3_ping_at).
fn h3_rests(c: const H3Conn&) -> bool {
    guard c.waits > 0 else { return false; }
    for k in c.streams { if strm_owed(h3strms[k]) { return false; } }
    return true;
}

// When a connection whose exchange waits sends a PING, with nothing else in
// flight: halfway to its idle timeout. The acknowledgment restarts both
// sides' (RFC 9000, section 10.1.2), and a client that's gone reaches it.
fn h3_ping_at(c: const H3Conn&) -> i64 { c.idle_at - h3_idle_ms(c) / 2 }

// The connection's timer: the earliest of its ACK delay, its loss detection
// (RFC 9002, section 6.2.1), its idle timeout, its streams', its closing,
// and the end of its previous key phase.
fn h3_deadline(ci: i64, now: i64) -> i64 {
    let c .= h3conns[ci];
    if c.state != H3_OPEN { return c.close_until; }
    var at = c.idle_at;
    if c.shaken {
        if c.waits > 0 && c.sp[2].eliciting_in_flight == 0 { at = min(at, h3_ping_at(c)); }
        // Its streams' time starts again as its rest ends.
        if h3_rests(c) { c.moved_at = now; } else { at = min(at, c.moved_at + H3_IDLE_MS); }
    }
    for s in 3 {
        let sp .= c.sp[s];
        if sp.ack_at > 0 { at = min(at, sp.ack_at); }
        if sp.loss_time > 0 { at = min(at, sp.loss_time); }
    }
    var pto: i64 = 0;
    // Before the client's address is validated, a server whose sending is
    // blocked by the anti-amplification limit arms no PTO.
    let blocked = !c.validated && c.tx_bytes >= 3 * c.rx_bytes;
    if !blocked {
        for s in 3 {
            let sp .= c.sp[s];
            if sp.eliciting_in_flight == 0 { continue; }
            if s == 2 && !c.shaken { continue; }
            let t = sp.last_eliciting + (pto_ms(c, s) << min(c.pto_count, 16));
            pto = if pto == 0 { t } else { min(pto, t) };
        }
    }
    if pto > 0 { at = min(at, pto); }
    if c.prev_until > 0 { at = min(at, c.prev_until); }
    return at;
}

// Lists connection ci's timer in the heap, if it moved.
fn h3_arm(ci: i64, now: i64) {
    let at = h3_deadline(ci, now);
    let c .= h3conns[ci];
    guard at != c.timer_at else { return; }
    c.timer_at = at;
    h3_timer_push(H3Timer { at: at, conn: ci as i32, gen: c.gen });
}

// Connection ci's timer is due: closes it past its end or its idle timeout,
// or with H3_NO_ERROR once no request stream has moved for H3_IDLE_MS, or
// detects losses, or sends probes for a PTO, or an ACK. Every packet
// restarts the idle timeout (RFC 9000, section 10.1), so PINGs alone would
// keep a stalled request, and what it holds, such as a gathered body's
// promise, forever. While an exchange waits, the streams whose response
// stalled are reset instead, as h2_stalled's are, and PINGs keep the
// connection (h3_ping_at).
fn h3_expire(ci: i64, now: i64) {
    let c .= h3conns[ci];
    if (c.state != H3_OPEN && now >= c.close_until) || (c.state == H3_OPEN && now >= c.idle_at) {
        c.dead = true;
        h3_touch(ci);
        return;
    }
    if c.state != H3_OPEN { return; }
    if c.shaken && c.waits > 0 && c.sp[2].eliciting_in_flight == 0 && now >= h3_ping_at(c) {
        c.sp[2].probes = max(c.sp[2].probes, 1);
    }
    if c.shaken && now >= c.moved_at + H3_IDLE_MS && !h3_rests(c) {
        if c.waits == 0 {
            h3_close_conn(ci, true, H3_NO_ERROR, 0, now);
            return;
        }
        c.moved_at = now;
        for k in c.streams {
            guard strm_owed(h3strms[k]) else { continue; }
            h3_stop_both(k, H3_REQUEST_CANCELLED);
            strm_readable(ci, k);
        }
    }
    if c.prev_until > 0 && now >= c.prev_until {
        tls::quic_drop(c.t, tls::QUIC_PREV);
        c.prev_until = 0;
    }
    var lost = false;
    for s in 3 {
        if c.sp[s].loss_time > 0 && now >= c.sp[s].loss_time {
            detect_lost(ci, s, now);
            lost = true;
        }
    }
    if !lost {
        // The PTO: probes in the space whose PTO came first, each with the
        // oldest data in flight sent again.
        var first = -1;
        var first_at: i64 = 0;
        for s in 3 {
            let sp .= c.sp[s];
            if sp.eliciting_in_flight == 0 || (s == 2 && !c.shaken) { continue; }
            let t = sp.last_eliciting + (pto_ms(c, s) << min(c.pto_count, 16));
            if t <= now && (first < 0 || t < first_at) {
                first = s;
                first_at = t;
            }
        }
        if first >= 0 {
            c.pto_count++;
            let sp .= c.sp[first];
            sp.probes = 2;
            let k = sp.head;
            if k >= 0 { refs_lost(ci, first, sent_refs(h3sent[k])); }
            // A handshake that's lost its flight sends all its CRYPTO again.
            if first < 2 { tx_lost(sp.crypto_tx, sp.crypto_tx.base, sp.crypto_tx.next); }
        }
    }
    h3_touch(ci);
}

// ---- Receiving ----

// The connections' generations, so a stream or sent packet of a freed one
// is told from its slot's next.
var h3gens: u32 = 0;
fn h3_next_gen() -> u32 {
    h3gens = h3gens + 1;
    return h3gens;
}

// The space a level's keys belong to.
fn h3_level_space(level: i64) -> i64 { if level == tls::QUIC_INITIAL { 0 } else if level == tls::QUIC_HANDSHAKE { 1 } else { 2 } }

// Queues what TLS has to send, as CRYPTO at its level.
fn h3_take_flight(ci: i64) {
    let c .= h3conns[ci];
    loop {
        var m: u8[>..] = [];
        let level = tls::quic_take(c.t, m);
        guard level >= 0 else { break; }
        tx_put(c.sp[h3_level_space(level)].crypto_tx, m);
    }
}

// The handshake's CRYPTO data at space s, as far as it arrived in order, fed
// to TLS (h3_crypto). Paused at the ClientHello, it waits for h3_hello.
fn h3_crypto_in(ci: i64, s: i64, now: i64) {
    let c .= h3conns[ci];
    let ready = rx_ready(c.sp[s].crypto_rx);
    guard ready.len > 0 && !c.hello else { return; }
    var bytes: u8[>..] = [];
    bytes.append(ready);
    rx_take(c.sp[s].crypto_rx, bytes.len);
    h3_crypto(ci, s, bytes, now);
}

// Asks the program's chooser about connection ci, which TLS paused once its
// ClientHello was whole, as tls_plain does over TCP, and goes on: with the
// context it was moved to, or to the CONNECTION_CLOSE of a refusal, whose
// alert is unrecognized_name.
fn h3_hello<C>(chooser: C&, ci: i64, now: i64) {
    let c .= h3conns[ci];
    c.hello = false;
    // The packet that brought it may have closed the connection too.
    guard c.state == H3_OPEN else { return; }
    if !tls_hello(chooser, c.t) { tls::refuse(c.t); }
    h3_crypto(ci, 0, "", now);
    if h3conns[ci].state == H3_OPEN { h3_crypto_in(ci, 0, now); }
}

// The handshake's next bytes at space s to TLS: its answer queued at its
// levels, the client's transport parameters read once its ClientHello is in,
// and the handshake's end taken.
fn h3_crypto(ci: i64, s: i64, bytes: const u8[:], now: i64) {
    let c .= h3conns[ci];
    let r = tls::quic_crypto(c.t, h3_space_key(s), bytes);
    if r == tls::HELLO {
        c.hello = true;
        return;
    }
    h3_take_flight(ci);
    if r == tls::FAILED {
        h3_close_conn(ci, false, QE_CRYPTO + tls::quic_alert(c.t), QF_CRYPTO, now);
        return;
    }
    if !c.params_read {
        let pp = tls::quic_peer_params(c.t);
        if pp.len > 0 {
            c.params_read = true;
            // The context may list protocols for TCP too, such as h2, or
            // answer an ACME challenge: any but h3 is
            // no_application_protocol (RFC 9001, section 8.1).
            guard tls::alpn(c.t) == "h3" else {
                h3_close_conn(ci, false, QE_CRYPTO + 120, QF_CRYPTO, now);
                return;
            }
            guard quic_read_params(pp, c.peer_params, c.client_scid) else {
                h3_close_conn(ci, false, QE_TRANSPORT_PARAMETER_ERROR, 0, now);
                return;
            }
            c.tx_max = c.peer_params.initial_max_data;
            if c.peer_params.max_idle_timeout > 0 {
                c.idle_at = min(c.idle_at, now + min(H3_IDLE_MS, c.peer_params.max_idle_timeout));
            }
        }
    }
    if r == 0 && !c.shaken { h3_shaken(ci, now); }
}

// The handshake is done, and so confirmed, at the server (RFC 9001, section
// 4.1.2): HANDSHAKE_DONE goes out, the Handshake keys go, and the control
// stream opens with this side's SETTINGS.
fn h3_shaken(ci: i64, now: i64) {
    let c .= h3conns[ci];
    c.shaken = true;
    c.moved_at = now;
    c.owe_done = true;
    tls::quic_drop(c.t, tls::QUIC_HANDSHAKE);
    sent_drop_space(ci, 1);
    c.sp[1].ack_at = 0;
    c.sp[1].unacked = 0;
    c.pto_count = 0;
    guard c.peer_params.initial_max_streams_uni >= 1 else {
        h3_close_conn(ci, true, H3_STREAM_CREATION_ERROR, 0, now);
        return;
    }
    let k = strm_alloc(ci, 3, K_CONTROL_OUT);
    let st .= h3strms[k];
    st.tx.max = h3conns[ci].peer_params.initial_max_stream_data_uni;
    h3conns[ci].control_out = k as i32;
    var b: u8[>..] = [];
    qv_put(b, H3S_CONTROL);
    var settings: u8[>..] = [];
    qv_put(settings, H3_SETTING_QPACK_CAPACITY);
    qv_put(settings, 0);
    qv_put(settings, H3_SETTING_QPACK_BLOCKED);
    qv_put(settings, 0);
    qv_put(b, H3F_SETTINGS);
    qv_put(b, settings.len);
    b.append(settings);
    tx_put(st.tx, b);
    h3conns[ci].queued += b.len;
    strm_sends(k);
}

// Opens the client's stream id, which isn't open: its index, or -1, with 0
// where it has closed, or a transport error code.
fn strm_open(ci: i64, id: i64) -> i64, i64 {
    let c .= h3conns[ci];
    let uni = id & 2 != 0;
    let n = id >> 2;
    let next = if uni { c.uni_next } else { c.bidi_next };
    // A stream below those opened has closed, its final size known, so that
    // what comes for it is counted already.
    guard n >= next else { return -1, 0; }
    guard n < (if uni { c.uni_max } else { c.bidi_max }) else { return -1, QE_STREAM_LIMIT_ERROR; }
    // Opening n opens those below it too (section 2.1).
    var k: i64 = -1;
    for j in next..n + 1 {
        k = strm_alloc(ci, j * 4 + (id & 3), if uni { K_UNI } else { K_REQUEST });
        let s .= h3strms[k];
        s.rx.max = H3_FIRST_STREAM_WINDOW;
        s.tx.max = if uni { 0 } else { h3conns[ci].peer_params.initial_max_stream_data_bidi_local };
    }
    let c2 .= h3conns[ci];
    if uni { c2.uni_next = n + 1; } else { c2.bidi_next = n + 1; }
    return k, 0;
}

// A STREAM frame's bytes for stream id: its stream opened as the client's
// limit allows, its final size and flow control checked (RFC 9000, sections
// 4 and 4.5), and its bytes kept for the HTTP/3 layer. A transport error
// code, 0, or H3_NO_ROOM, with nothing kept of the frame, where the stream
// has too many gaps. arrived counts the bytes kept that hadn't come before, and
// moves says whether they're a body's (H3Strm.in_body).
let H3_NO_ROOM = -1;
fn h3_stream_in(ci: i64, id: i64, off: i64, data: const u8[:], fin: bool, arrived: i64&, moves: bool&) -> i64 {
    let c .= h3conns[ci];
    // The server's own streams are send-only here; it opens no bidirectional
    // one.
    guard id & 1 == 0 else { return QE_STREAM_STATE_ERROR; }
    var k = strm_find(c, id);
    if k < 0 {
        let opened, e = strm_open(ci, id);
        guard opened >= 0 else { return e; }
        k = opened;
    }
    let c3 .= h3conns[ci];
    let st .= h3strms[k];
    let end = off + data.len;
    guard end <= QUIC_VARINT_MAX else { return QE_FRAME_ENCODING_ERROR; }
    if st.rx.fin >= 0 {
        guard end <= st.rx.fin && (!fin || end == st.rx.fin) else { return QE_FINAL_SIZE_ERROR; }
    }
    guard !fin || end >= st.rx.high else { return QE_FINAL_SIZE_ERROR; }
    let grew = max(end - st.rx.high, 0);
    guard c3.rx_total + grew <= c3.rx_max && end <= st.rx.max else { return QE_FLOW_CONTROL_ERROR; }
    guard st.rx_stopped || rx_put(st.rx, off, data, arrived) else { return H3_NO_ROOM; }
    moves = arrived > 0 && st.in_body;
    if fin { st.rx.fin = end; }
    c3.rx_total += grew;
    if st.rx_stopped {
        h3_drop_rest(ci, k, max(st.rx.high, end));
        // It may have waited for its final size alone.
        if fin { strm_due(ci, k); }
        return 0;
    }
    strm_readable(ci, k);
    return 0;
}

fn h3_stream_in(ci: i64, id: i64, off: i64, data: const u8[:], fin: bool) -> i64 {
    var arrived: i64 = 0;
    var moves = false;
    return h3_stream_in(ci, id, off, data, fin, arrived, moves);
}

// The window of a stream or a connection that has had taken bytes taken. A
// stream's run reaches to the furthest byte received, so the room a client
// may claim follows what it has sent. Twice that keeps ahead of a client's
// slow start, which doubles what it has in flight as it's acknowledged.
fn h3_window(first: i64, most: i64, taken: i64) -> i64 { min(most, first + 2 * taken) }

// Gives the client credit on connection c once half its window is spent.
fn h3_credit(c: H3Conn&) {
    let window = h3_window(H3_FIRST_CONN_WINDOW, H3_CONN_WINDOW, c.rx_taken);
    guard c.rx_max - c.rx_read < window / 2 else { return; }
    c.rx_max = c.rx_read + window;
    c.owe_max_data = true;
}

// Stream k's bytes up to upto, which the client has charged to the connection,
// won't be read: they count as read, once, so that its credit comes back.
fn h3_drop_rest(ci: i64, k: i64, upto: i64) {
    let c .= h3conns[ci];
    let r .= h3strms[k].rx;
    c.rx_read += upto - r.read;
    rx_skip(r, upto);
    h3_credit(c);
}

// Bytes the HTTP/3 layer took from stream k: credit goes back to the client
// once half a window is spent, on the stream and on the connection.
fn h3_consumed(ci: i64, k: i64, n: i64) {
    guard n > 0 else { return; }
    let c .= h3conns[ci];
    let st .= h3strms[k];
    c.rx_read += n;
    c.rx_taken += n;
    h3_credit(c);
    let window = h3_window(H3_FIRST_STREAM_WINDOW, H3_STREAM_WINDOW, st.rx.read);
    if st.rx.fin < 0 && st.rx.max - st.rx.read < window / 2 {
        st.rx.max = st.rx.read + window;
        st.owe_max = true;
        c.owe_streams = true;
    }
}

// A packet's frames (RFC 9000, section 19), in space s: whether any was
// ack-eliciting, and whether all were taken. One without room for a STREAM
// frame's gap isn't, from that frame on: it's not acknowledged, so the client
// sends its frames again, and those taken here change nothing twice. A frame
// that breaks the protocol closes the connection.
fn h3_frames(ci: i64, s: i64, b: const u8[:], now: i64) -> bool, bool {
    var r = QRd { at: 0, bad: false };
    var eliciting = false;

    fn fail(code: i64, frame: i64) {
        h3_close_conn(ci, false, code, frame, now);
        r.at = b.len;
    }

    // A packet has at least one frame (section 12.4).
    if b.len == 0 { fail(QE_PROTOCOL_VIOLATION, 0); }
    while r.at < b.len {
        let t = qv(b, r);
        guard !r.bad else {
            fail(QE_FRAME_ENCODING_ERROR, 0);
            break;
        }
        if t != QF_PADDING && t != QF_ACK && t != QF_ACK_ECN && t != QF_CONNECTION_CLOSE && t != QF_CONNECTION_CLOSE_APP {
            eliciting = true;
        }
        // Initial and Handshake packets carry only these (section 12.4).
        if s < 2 && t != QF_PADDING && t != QF_PING && t != QF_ACK && t != QF_ACK_ECN && t != QF_CRYPTO &&
           t != QF_CONNECTION_CLOSE {
            fail(QE_PROTOCOL_VIOLATION, t);
            break;
        }
        if t == QF_PADDING {
            while r.at < b.len && b[r.at] == 0 { r.at++; }
        } else if t == QF_PING {
        } else if t == QF_ACK || t == QF_ACK_ECN {
            var ranges: QRange[..64] = [];
            let largest, delay, ok = quic_read_ack(b, r, t == QF_ACK_ECN) { lo, hi =>
                if ranges.len < 64 { ranges.push(QRange { lo: lo, hi: hi }); }
            };
            guard ok else { fail(QE_FRAME_ENCODING_ERROR, t); break; }
            guard on_ack(ci, s, ranges, largest, delay, now) else { fail(QE_PROTOCOL_VIOLATION, t); break; }
        } else if t == QF_CRYPTO {
            let off = qv(b, r);
            let data = qtake(b, r, qv(b, r));
            guard !r.bad else { fail(QE_FRAME_ENCODING_ERROR, t); break; }
            guard rx_put(h3conns[ci].sp[s].crypto_rx, off, data) else { fail(QE_CRYPTO_BUFFER_EXCEEDED, t); break; }
            h3_crypto_in(ci, s, now);
        } else if t >= QF_STREAM && t <= 0x0f {
            let id = qv(b, r);
            let off = if t & 0x04 != 0 { qv(b, r) } else { 0 };
            let len = if t & 0x02 != 0 { qv(b, r) } else { b.len - r.at };
            let data = qtake(b, r, len);
            guard !r.bad else { fail(QE_FRAME_ENCODING_ERROR, t); break; }
            var arrived: i64 = 0;
            var moves = false;
            let e = h3_stream_in(ci, id, off, data, t & 0x01 != 0, arrived, moves);
            if e == H3_NO_ROOM { return eliciting, false; }
            guard e == 0 else { fail(e, t); break; }
            // A body's bytes that newly came move its stream: not those sent
            // again, nor how far ahead they are, nor what's thrown away. Where
            // the frame they're in isn't known yet, h3_request_in decides. All
            // of a request's count for the pace, which a trickle doesn't meet.
            if moves { h3conns[ci].moved_at = now; }
            if id & 2 == 0 && arrived > 0 { h3_paced(h3conns[ci], arrived, now); }
        } else if t == QF_RESET_STREAM {
            let id = qv(b, r);
            qv(b, r);
            let final = qv(b, r);
            guard !r.bad else { fail(QE_FRAME_ENCODING_ERROR, t); break; }
            let e = h3_reset_in(ci, id, final);
            guard e == 0 else { fail(e, t); break; }
        } else if t == QF_STOP_SENDING {
            let id = qv(b, r);
            let code = qv(b, r);
            guard !r.bad else { fail(QE_FRAME_ENCODING_ERROR, t); break; }
            let k = strm_find(h3conns[ci], id);
            // The client's unidirectional streams only send, and this side's
            // streams exist only once it opens them (sections 19.5 and 19.10).
            guard id & 3 != 2 && (k >= 0 || id & 1 == 0) else { fail(QE_STREAM_STATE_ERROR, t); break; }
            if k >= 0 && h3_stop_tx(k, code) { strm_readable(ci, k); }
        } else if t == QF_MAX_DATA {
            let v = qv(b, r);
            guard !r.bad else { fail(QE_FRAME_ENCODING_ERROR, t); break; }
            let c .= h3conns[ci];
            c.tx_max = max(c.tx_max, v);
        } else if t == QF_MAX_STREAM_DATA {
            let id = qv(b, r);
            let v = qv(b, r);
            guard !r.bad else { fail(QE_FRAME_ENCODING_ERROR, t); break; }
            let k = strm_find(h3conns[ci], id);
            guard id & 3 != 2 && (k >= 0 || id & 1 == 0) else { fail(QE_STREAM_STATE_ERROR, t); break; }
            if k >= 0 { h3strms[k].tx.max = max(h3strms[k].tx.max, v); }
        } else if t == QF_MAX_STREAMS_BIDI || t == QF_MAX_STREAMS_UNI {
            let v = qv(b, r);
            guard !r.bad && v <= 1 << 60 else { fail(QE_FRAME_ENCODING_ERROR, t); break; }
        } else if t == QF_DATA_BLOCKED || t == QF_STREAMS_BLOCKED_BIDI || t == QF_STREAMS_BLOCKED_UNI {
            let v = qv(b, r);
            guard !r.bad && (t == QF_DATA_BLOCKED || v <= 1 << 60) else { fail(QE_FRAME_ENCODING_ERROR, t); break; }
        } else if t == QF_STREAM_DATA_BLOCKED {
            qv(b, r);
            qv(b, r);
            guard !r.bad else { fail(QE_FRAME_ENCODING_ERROR, t); break; }
        } else if t == QF_NEW_CONNECTION_ID {
            let seq = qv(b, r);
            let retire = qv(b, r);
            let n = qbyte(b, r);
            let cid = qtake(b, r, n);
            qtake(b, r, 16);
            guard !r.bad && n >= 1 && n <= 20 && retire <= seq else { fail(QE_FRAME_ENCODING_ERROR, t); break; }
            let c .= h3conns[ci];
            // The client asks for the one in use to go: move to this one.
            if retire > c.dcid_seq && seq >= retire {
                c.owe_retire = c.dcid_seq;
                c.dcid_seq = seq;
                c.dcid.clear();
                for x in cid { c.dcid.push(x); }
            }
        } else if t == QF_RETIRE_CONNECTION_ID {
            let seq = qv(b, r);
            guard !r.bad && seq == 0 else { fail(QE_PROTOCOL_VIOLATION, t); break; }
        } else if t == QF_PATH_CHALLENGE {
            let data = qtake(b, r, 8);
            guard !r.bad else { fail(QE_FRAME_ENCODING_ERROR, t); break; }
            let c .= h3conns[ci];
            for x, i in data { c.path_data[i] = x; }
            c.owe_path = true;
        } else if t == QF_PATH_RESPONSE {
            qtake(b, r, 8);
            guard !r.bad else { fail(QE_FRAME_ENCODING_ERROR, t); break; }
        } else if t == QF_CONNECTION_CLOSE || t == QF_CONNECTION_CLOSE_APP {
            qv(b, r);
            if t == QF_CONNECTION_CLOSE { qv(b, r); }
            qtake(b, r, qv(b, r));
            guard !r.bad else { fail(QE_FRAME_ENCODING_ERROR, t); break; }
            // The client closed: drain for three PTOs, sending nothing
            // (section 10.2.2).
            let c .= h3conns[ci];
            c.state = H3_DRAINING;
            c.close_until = now + 3 * pto_ms(c, 2);
            break;
        } else if t == QF_NEW_TOKEN || t == QF_HANDSHAKE_DONE {
            // Only a server sends these.
            fail(QE_PROTOCOL_VIOLATION, t);
            break;
        } else {
            fail(QE_FRAME_ENCODING_ERROR, t);
            break;
        }
        guard h3conns[ci].state == H3_OPEN else { break; }
    }
    return eliciting, true;
}

// A client's RESET_STREAM: the rest of the request won't come. A transport
// error code, or 0.
fn h3_reset_in(ci: i64, id: i64, final: i64) -> i64 {
    guard id & 1 == 0 else { return QE_STREAM_STATE_ERROR; }
    var k = strm_find(h3conns[ci], id);
    if k < 0 {
        // It may come before its stream's bytes, or without them.
        let opened, e = strm_open(ci, id);
        guard opened >= 0 else { return e; }
        k = opened;
    }
    let c .= h3conns[ci];
    let st .= h3strms[k];
    guard final >= st.rx.high && (st.rx.fin < 0 || st.rx.fin == final) else { return QE_FINAL_SIZE_ERROR; }
    guard final <= st.rx.max else { return QE_FLOW_CONTROL_ERROR; }
    c.rx_total += final - st.rx.high;
    guard c.rx_total <= c.rx_max else { return QE_FLOW_CONTROL_ERROR; }
    h3_drop_rest(ci, k, final);
    st.rx.fin = final;
    st.rx_stopped = true;
    strm_readable(ci, k);
    return 0;
}

// One packet of a datagram, pkt, whose packet number starts at pn_at: its
// protection taken off, its number decoded, and its frames taken (RFC 9000,
// section 12; RFC 9001, section 5).
fn h3_packet(ci: i64, h: const QHeader&, pkt: u8[:], pn_at: i64, now: i64) {
    let c .= h3conns[ci];
    guard c.state != H3_DRAINING else { return; }
    if c.state == H3_CLOSING {
        // Answered with the close again, less often as more arrive.
        c.close_sends++;
        if c.close_sends & (c.close_sends - 1) == 0 {
            c.owe_close = true;
            h3_touch(ci);
        }
        return;
    }
    // 0-RTT is never accepted: its packets are dropped.
    let s = if !h.long { 2 } else if h.kind == QP_INITIAL { 0 } else if h.kind == QP_HANDSHAKE { 1 } else { -1 };
    guard s >= 0 else { return; }
    var key = h3_space_key(s);
    guard tls::quic_has(c.t, key) else { return; }
    let first = tls::quic_unprotect(c.t, key, pkt, pn_at);
    guard first >= 0 else { return; }
    let pn_len = (first & 3) + 1;
    var truncated: i64 = 0;
    for i in pn_len { truncated = (truncated << 8) | pkt[pn_at + i]; }
    let sp .= c.sp[s];
    let pn = quic_decode_pn(quic_ranges_largest(sp.recv), truncated, pn_len);
    let hdr = pn_at + pn_len;
    var updating = false;
    if s == 2 && ((first >> 2) & 1) as! u8 != c.phase {
        if pn < c.phase_first {
            // Of the previous phase, late.
            guard c.prev_until > 0 else { return; }
            key = tls::QUIC_PREV;
        } else {
            guard tls::quic_next(c.t) else { return; }
            key = tls::QUIC_NEXT;
            updating = true;
        }
    }
    let n = tls::quic_open(c.t, key, pkt, hdr, pn);
    if n < 0 {
        c.forged++;
        if c.forged >= H3_FORGERIES { h3_close_conn(ci, false, QE_AEAD_LIMIT_REACHED, 0, now); }
        return;
    }
    let reserved = if h.long { first & 0x0c } else { first & 0x18 };
    guard reserved == 0 else {
        h3_close_conn(ci, false, QE_PROTOCOL_VIOLATION, 0, now);
        return;
    }
    h3_rested(c, now);
    if updating {
        // The client updated its keys: this side follows (RFC 9001, section
        // 6.2), keeping the old phase's for late packets for three PTOs. A
        // client waits for an ACK in a phase before the next (section 6.1),
        // so that it can't have keys derived for every packet.
        guard c.phase_acked else {
            h3_close_conn(ci, false, QE_KEY_UPDATE_ERROR, 0, now);
            return;
        }
        tls::quic_rotate(c.t);
        c.phase = 1 - c.phase;
        c.phase_acked = false;
        c.phase_first = pn;
        c.prev_until = now + 3 * pto_ms(c, 2);
        c.sealed = 0;
    }
    let largest = quic_ranges_largest(sp.recv);
    guard quic_ranges_new(sp.recv, pn) else { return; }
    if s == 1 && tls::quic_has(c.t, tls::QUIC_INITIAL) {
        // A Handshake packet proves the client's address, and that it has
        // the Handshake keys, so the Initial ones go (RFC 9001, section 4.9.1).
        h3_prove(ci);
        tls::quic_drop(c.t, tls::QUIC_INITIAL);
        sent_drop_space(ci, 0);
        c.sp[0].ack_at = 0;
        c.sp[0].unacked = 0;
        c.pto_count = 0;
    }
    let eliciting, taken = h3_frames(ci, s, pkt[hdr..hdr + n], now);
    let c2 .= h3conns[ci];
    if taken {
        quic_ranges_add(c2.sp[s].recv, pn);
        if pn > largest { c2.sp[s].largest_at = now; }
    }
    // A handshake has its idle period from the accept, however it
    // progresses, as a TCP one has request_ms: anyone can make Initial
    // packets, whose keys come from the client's DCID.
    if c2.shaken { c2.idle_at = now + h3_idle_ms(c2); }
    // The packet that ended the handshake took its keys along (h3_shaken), and
    // HANDSHAKE_DONE answers it: an ACK owed there could never go, and its time
    // would keep the loop awake.
    if eliciting && taken && c2.state == H3_OPEN && (s == 2 || !c2.shaken) {
        let sp2 .= c2.sp[s];
        sp2.unacked++;
        // Initial and Handshake packets, every second packet, and one out of
        // order are acknowledged at once (RFC 9000, section 13.2.1); others
        // within max_ack_delay.
        if s < 2 || sp2.unacked >= 2 || pn < largest { sp2.ack_at = now; }
        else if sp2.ack_at == 0 { sp2.ack_at = now + H3_MAX_ACK_DELAY; }
    }
    h3_touch(ci);
}

// Answers a client that offers another version with the one this side
// speaks (RFC 9000, section 6).
fn h3_version_negotiation(h3tx: u8[>..]&, k: i64, h: const QHeader&, peer: const UdpPeer&) {
    guard h3_tx_begin(k, peer) else { return; }
    h3tx.clear();
    h3tx.push((0x80 | (rand_u64(h3rng) & 0x7f)) as! u8);
    for i in 4 { h3tx.push(0); }
    h3tx.push(h.scid.len as! u8);
    h3tx.append(h.scid);
    h3tx.push(h.dcid.len as! u8);
    h3tx.append(h.dcid);
    for i in 3 { h3tx.push(0); }
    h3tx.push(1);
    h3_tx_end(k, peer, h3tx);
}

// A datagram received on listener k from peer: each packet it coalesces
// (RFC 9000, section 12.2), the first Initial of a new connection accepted
// from t's context, and t's chooser asked at its ClientHello. h3tx is
// scratch for an answer to another version.
fn h3_datagram<C, S, H>(h3tx: u8[>..]&, t: TlsServerOf<C>&, q: H3ServerOf<S>&, k: i64, d: u8[:], peer: const UdpPeer&, now: i64) {
    var at = 0;
    var ci: i64 = -1;
    // Whether this datagram accepted ci. A new connection must enter the
    // managed lifecycle (a touch, which arms its timer) or be released before
    // admission finishes: a packet that fails authentication leaves it
    // untouched, and untouched connections are never armed, so the slot would
    // otherwise leak with no expiry.
    var fresh = false;
    var over = false;
    while at < d.len {
        let h, ok = quic_header(d, at, H3_CID_LEN);
        guard ok else { break; }
        if h.long && h.version != QUIC_V1 {
            if at == 0 && d.len >= 1200 && h.version != 0 { h3_version_negotiation(h3tx, k, h, peer); }
            break;
        }
        // A client's Initial comes in a datagram of at least 1,200 bytes
        // (section 14.1).
        guard !h.long || h.kind != QP_INITIAL || d.len >= 1200 else { break; }
        let found = h3_lookup(h.dcid, h.long);
        if ci < 0 {
            ci = found;
            if ci < 0 {
                guard h.long && h.kind == QP_INITIAL else { break; }
                let token, odcid = h3_token(h, peer, now);
                guard token >= 0 else { break; }
                if token == 0 && h3_crowded() {
                    h3_retry(h3tx, k, h, peer, now);
                    break;
                }
                if h3_was_shed(h.dcid) { break; }
                // Past the cap until its first packet shows a client that
                // can go on: only then does another give way.
                over = h3open >= h3max_conns;
                guard h3_room() else { break; }
                ci = h3_accept(t.ctx, k, h, peer, now, odcid);
                guard ci >= 0 else { break; }
                fresh = true;
            }
            let c .= h3conns[ci];
            // The client may not move: this side disabled migration.
            let n = peer.len as i64;
            guard c.peer.len == peer.len && n <= 28 && c.peer.addr[..n] == peer.addr[..n] && c.listener == k else { break; }
            c.rx_bytes += d.len;
        } else if found != ci {
            break;
        }
        let end = h.end;
        h3_packet(ci, h, d[at..end], h.pn_at - at, now);
        if h3conns[ci].hello { h3_hello(t.chooser, ci, now); }
        if fresh {
            // Consumed on the first packet: coalesced packets after it and
            // later datagrams get established-connection semantics.
            fresh = false;
            if h3conns[ci].live && !h3conns[ci].touched {
                h3_free(ci);
                break;
            }
            if over { h3_give_way(q, now, H); }
        }
        at = end;
        guard h3conns[ci].live else { break; }
    }
}

// ---- Sending ----

// Sends the datagrams queued, in one call where the kernel takes them all:
// those it doesn't take for want of room wait for the next. GSO goes off for
// good where the kernel can't segment. A datagram the kernel refuses for
// another reason, such as its destination, goes, as if lost: it would hold
// back every connection's behind it for good.
fn h3_send_now() {
    h3_seal_queued();
    while h3tx_count > 0 {
        var r = net_udp_send(h3tx_fd, h3q[..h3q_len], h3tx_sizes[..h3tx_count], h3tx_peers[..h3tx_count], h3gso);
        if (r == -EINVAL || r == -EIO) && h3gso {
            r = net_udp_send(h3tx_fd, h3q[..h3q_len], h3tx_sizes[..h3tx_count], h3tx_peers[..h3tx_count], false);
            if r > 0 { h3gso = false; }
        }
        guard r != 0 && r != -EAGAIN && r != -EINTR && r != -ENOBUFS else { return; }
        let taken: i64 = if r > 0 { r } else { 1 };
        if taken >= h3tx_count {
            h3q_len = 0;
            h3tx_count = 0;
            return;
        }
        // Keep the rest, at the front.
        var sent = 0;
        for i in taken { sent += h3tx_sizes[i]; }
        let rest = h3q_len - sent;
        for i in rest { h3q[i] = h3q[sent + i]; }
        h3q_len = rest;
        for i in h3tx_count - taken {
            h3tx_sizes[i] = h3tx_sizes[taken + i];
            h3tx_peers[i] = h3tx_peers[taken + i];
        }
        h3tx_count -= taken;
        // Some taken: the next call meets whatever stopped the kernel.
        if r > 0 { return; }
    }
}

// Room for a datagram on listener k's socket: false when the queue is full
// and the kernel takes none of it.
fn h3_tx_begin(k: i64, peer: const UdpPeer&) -> bool {
    let fd = h3fds[k];
    if h3tx_count > 0 && h3tx_fd != fd { h3_send_now(); }
    if h3tx_count == H3_TX_MAX { h3_send_now(); }
    guard h3tx_count < H3_TX_MAX && (h3tx_count == 0 || h3tx_fd == fd) else { return false; }
    h3tx_fd = fd;
    return true;
}

// Queues datagram dg, at most H3_DATAGRAM_MAX bytes, for peer, once
// h3_tx_begin made room.
fn h3_tx_end(k: i64, peer: const UdpPeer&, dg: const u8[:]) {
    if h3q.len < h3q_len + dg.len { push_n(h3q, 0, h3q_len + dg.len - h3q.len); }
    h3q[h3q_len..h3q_len + dg.len].move_from(dg);
    h3q_len += dg.len;
    h3tx_sizes[h3tx_count] = dg.len as i32;
    h3tx_peers[h3tx_count] = peer;
    h3tx_count++;
}

// A packet laid out in a datagram before it's sealed: its space, where it
// starts, where its Length and packet number are, the number, and where its
// payload ends, before the tag's 16 bytes.
struct H3Built {
    space:     i64,
    at:        i64,
    len_at:    i64,
    pn_at:     i64,
    pn_len:    i64,
    pn:        i64,
    end:       i64,
    eliciting: bool,
    padded:    bool,
    refs_at:   i64,
    refs_len:  i64,
}

// Appends n as a big-endian number of k bytes.
fn put_be(w: u8[>..]&, n: i64, k: i64) {
    for i in k { w.push((n >> (8 * (k - 1 - i))) as! u8); }
}

fn h3_ref(h3refs_now: H3Ref[>..]&, kind: u8, stream: i64, gen: u32, off: i64, len: i64, fin: bool) {
    h3refs_now.push(H3Ref { kind: kind, fin: fin, stream: stream as i32, gen: gen, off: off, len: len });
}

// Writes CRYPTO or STREAM frames for t into the packet, up to end: what was
// lost first, then what's never been sent. For a stream, id is its ID and
// credit what the connection's flow control lets it send new; for CRYPTO,
// id is -1. Returns the new bytes sent, and whether it wrote any frame.
fn h3_data_frames(h3tx: u8[>..]&, h3refs_now: H3Ref[>..]&, t: H3Tx&, id: i64, k: i64, gen: u32, end: i64,
                  credit: i64) -> i64, bool {
    var wrote = false;
    // Lost ranges first.
    while t.lost.s.len > 0 {
        let g = t.lost.s[0];
        let room = end - h3tx.len;
        let head = if id < 0 { 1 + qv_len(g.lo) + qv_len(room) } else { quic_stream_head_len(id, g.lo, room) };
        guard room > head else { return 0, wrote; }
        let n = min(g.hi - g.lo, room - head);
        let fin = id >= 0 && t.fin && g.lo + n == t.end;
        if id < 0 { quic_write_crypto_head(h3tx, g.lo, n); } else { quic_write_stream_head(h3tx, id, g.lo, n, fin); }
        h3tx.append(tx_bytes(t, g.lo, g.lo + n));
        h3_ref(h3refs_now, if id < 0 { R_CRYPTO } else { R_STREAM }, k, gen, g.lo, n, fin);
        if fin { t.fin_sent = true; }
        spans_remove(t.lost, g.lo, g.lo + n);
        wrote = true;
    }
    var fresh = 0;
    let limit = if id < 0 { t.end } else { min(min(t.end, t.max), t.next + credit) };
    while t.next < limit || (id >= 0 && t.fin && !t.fin_sent && t.next == t.end) {
        let room = end - h3tx.len;
        let head = if id < 0 { 1 + qv_len(t.next) + qv_len(room) } else { quic_stream_head_len(id, t.next, room) };
        guard room > head || (room == head && t.next == t.end) else { break; }
        let n = min(limit - t.next, room - head);
        let fin = id >= 0 && t.fin && t.next + n == t.end;
        if id < 0 { quic_write_crypto_head(h3tx, t.next, n); } else { quic_write_stream_head(h3tx, id, t.next, n, fin); }
        h3tx.append(tx_bytes(t, t.next, t.next + n));
        h3_ref(h3refs_now, if id < 0 { R_CRYPTO } else { R_STREAM }, k, gen, t.next, n, fin);
        if fin { t.fin_sent = true; }
        t.next += n;
        fresh += n;
        wrote = true;
        if n == 0 { break; }
    }
    return fresh, wrote;
}

// Lays out one packet of space s for connection ci at h3tx's end, in at
// most room bytes: an ACK, when one is owed, and what it has to send that
// its flow control, its congestion window, and the anti-amplification limit
// allow. False, with nothing written, when there's nothing to send.
fn h3_packet_out(h3tx: u8[>..]&, h3refs_now: H3Ref[>..]&, ci: i64, s: i64, room: i64, now: i64,
                 built: H3Built[..3]&) -> bool {
    let c .= h3conns[ci];
    let sp .= c.sp[s];
    let at = h3tx.len;
    let pn = sp.next_pn;
    let pn_len = quic_pn_len(pn, sp.largest_acked);
    var len_at: i64 = -1;
    if s < 2 {
        h3tx.push((0xc0 | ((if s == 0 { QP_INITIAL } else { QP_HANDSHAKE }) << 4) | (pn_len - 1)) as! u8);
        put_be(h3tx, QUIC_V1, 4);
        h3tx.push(c.dcid.len as! u8);
        h3tx.append(c.dcid);
        h3tx.push(H3_CID_LEN);
        put_be(h3tx, c.cid as! i64, H3_CID_LEN);
        if s == 0 { h3tx.push(0); }
        len_at = h3tx.len;
        h3tx.push(0x40);
        h3tx.push(0);
    } else {
        h3tx.push((0x40 | ((c.phase as i64) << 2) | (pn_len - 1)) as! u8);
        h3tx.append(c.dcid);
    }
    let pn_at = h3tx.len;
    put_be(h3tx, pn, pn_len);
    let payload = h3tx.len;
    let end = at + room - 16;
    guard end > payload + 8 else {
        h3tx.resize(at, 0);
        return false;
    }
    h3refs_now.clear();
    var acked = false;
    if sp.unacked > 0 && sp.recv.r.len > 0 {
        quic_write_ack(h3tx, sp.recv, max(now - sp.largest_at, 0) * 1000);
        acked = true;
        if s == 2 && quic_ranges_largest(sp.recv) >= c.phase_first { c.phase_acked = true; }
    }
    let ack_end = h3tx.len;
    // What's ack-eliciting goes within the congestion window, unless a PTO
    // asked for probes (RFC 9002, section 7).
    let window = if sp.probes > 0 { room } else { c.cwnd - c.in_flight };
    let eliciting_end = if window >= H3_DATAGRAM / 2 { end } else { payload };
    if s == 2 && h3tx.len < eliciting_end - 16 {
        if c.owe_done {
            h3tx.push(QF_HANDSHAKE_DONE);
            h3_ref(h3refs_now, R_HANDSHAKE_DONE, -1, 0, 0, 0, false);
            c.owe_done = false;
        }
        if c.owe_max_data {
            quic_write_frame1(h3tx, QF_MAX_DATA, c.rx_max);
            h3_ref(h3refs_now, R_MAX_DATA, -1, 0, 0, 0, false);
            c.owe_max_data = false;
        }
        if c.owe_max_streams {
            c.bidi_max = c.bidi_closed + H3_STREAMS;
            quic_write_frame1(h3tx, QF_MAX_STREAMS_BIDI, c.bidi_max);
            h3_ref(h3refs_now, R_MAX_STREAMS, -1, 0, 0, 0, false);
            c.owe_max_streams = false;
        }
        if c.owe_max_uni {
            quic_write_frame1(h3tx, QF_MAX_STREAMS_UNI, c.uni_max);
            h3_ref(h3refs_now, R_MAX_STREAMS, -1, 0, 0, 0, true);
            c.owe_max_uni = false;
        }
        if c.owe_path {
            h3tx.push(QF_PATH_RESPONSE);
            h3tx.append(c.path_data);
            c.owe_path = false;
        }
        if c.owe_retire >= 0 {
            quic_write_frame1(h3tx, QF_RETIRE_CONNECTION_ID, c.owe_retire);
            c.owe_retire = -1;
        }
        if c.owe_streams {
            c.owe_streams = false;
            for k in c.streams {
                let st .= h3strms[k];
                if h3tx.len >= eliciting_end - 32 {
                    c.owe_streams = true;
                    break;
                }
                var paid = false;
                if st.owe_max {
                    quic_write_frame2(h3tx, QF_MAX_STREAM_DATA, st.id, st.rx.max);
                    h3_ref(h3refs_now, R_MAX_STREAM_DATA, k, st.gen, 0, 0, false);
                    st.owe_max = false;
                    paid = true;
                }
                if st.owe_stop {
                    quic_write_frame2(h3tx, QF_STOP_SENDING, st.id, st.stop_code);
                    h3_ref(h3refs_now, R_STOP, k, st.gen, 0, 0, false);
                    st.owe_stop = false;
                    paid = true;
                }
                if st.owe_reset {
                    h3tx.push(QF_RESET_STREAM);
                    qv_put(h3tx, st.id);
                    qv_put(h3tx, st.reset_code);
                    qv_put(h3tx, st.tx.next);
                    h3_ref(h3refs_now, R_RESET, k, st.gen, 0, 0, false);
                    st.owe_reset = false;
                    paid = true;
                }
                // A request owed nothing more may close.
                if paid { strm_due(ci, k); }
            }
        }
    }
    // CRYPTO: the handshake's, and at 1-RTT the session tickets.
    if h3tx.len < eliciting_end - 16 && tx_pending(sp.crypto_tx) {
        h3_data_frames(h3tx, h3refs_now, sp.crypto_tx, -1, s, 0, eliciting_end, 0);
    }
    // The streams' data, each in turn.
    if s == 2 && c.shaken {
        let n = c.sending.len;
        var j = 0;
        var done = false;
        while j < n && h3tx.len < eliciting_end - 16 {
            let k: i64 = c.sending[(c.turn + j) % n];
            j++;
            let st .= h3strms[k];
            if st.tx_stopped || !tx_pending(st.tx) {
                done = true;
                continue;
            }
            let fresh, wrote = h3_data_frames(h3tx, h3refs_now, st.tx, st.id, k, st.gen, eliciting_end,
                                              c.tx_max - c.tx_total);
            c.tx_total += fresh;
            c.queued -= fresh;
            // Room for MORE.
            if fresh > 0 && !st.tx.fin && st.kind == K_REQUEST { strm_due(ci, k); }
            if !tx_pending(st.tx) { done = true; }
        }
        if n > 0 { c.turn = (c.turn + 1) % n; }
        // Those with nothing left to send leave the list, once one is seen:
        // a stream stops having bytes to send only here, or when it stops,
        // which a later turn sees.
        if done {
            var w = 0;
            for i in n {
                let k: i64 = c.sending[i];
                let st .= h3strms[k];
                if !st.tx_stopped && tx_pending(st.tx) {
                    c.sending[w] = k as i32;
                    w++;
                } else {
                    st.listed = false;
                }
            }
            while c.sending.len > w { c.sending.pop(); }
        }
    }
    var eliciting = h3tx.len > ack_end;
    if !eliciting && sp.probes > 0 && h3tx.len < end {
        h3tx.push(QF_PING);
        eliciting = true;
    }
    // Nothing, or an ACK that isn't due yet: no packet.
    if !eliciting && (!acked || sp.ack_at == 0 || sp.ack_at > now) {
        h3tx.resize(at, 0);
        return false;
    }
    // The header protection's sample needs the packet number and payload to
    // make 4 bytes (RFC 9001, section 5.4.2).
    while h3tx.len - pn_at < 4 { h3tx.push(QF_PADDING); }
    let payload_end = h3tx.len;
    for i in 16 { h3tx.push(0); }
    if acked {
        sp.unacked = 0;
        sp.ack_at = 0;
    }
    if eliciting && sp.probes > 0 { sp.probes--; }
    sp.next_pn++;
    let refs_at = h3refs_now.len;
    built.push(H3Built { space: s, at: at, len_at: len_at, pn_at: pn_at, pn_len: pn_len, pn: pn, end: payload_end,
                         eliciting: eliciting, padded: false, refs_at: 0, refs_len: refs_at });
    return true;
}

// Seals the packets laid out in a datagram and records them as sent: false
// when one didn't seal, and the datagram mustn't go. Its packets are recorded
// even so, and loss detection finds them lost.
fn h3_seal(h3tx: u8[>..]&, ci: i64, built: H3Built[..3]&, refs: const H3Ref[:], now: i64) -> bool {
    h3_record(h3tx, ci, built, refs, now);
    var sealed = true;
    for b in built {
        sealed = tls::quic_seal(h3conns[ci].t, h3_space_key(b.space), h3tx[b.at..b.end + 16], b.pn_at - b.at + b.pn_len,
                                b.pn_len, b.pn) && sealed;
    }
    return sealed;
}

// Seals the packets queued since the last call, all of one connection's
// flush, in one call; when they don't seal, takes their datagrams off the
// queue, which must not have sent any of them.
fn h3_seal_queued() {
    guard h3seal_n > 0 else { return; }
    if !tls::quic_seal_all(h3seal_conn, h3q[..h3q_len], h3seal[..h3seal_n]) {
        h3q_len = h3seal_q;
        h3tx_count = h3seal_count;
    }
    h3seal_n = 0;
}

// Fills in the Length fields of the packets laid out in a datagram, and
// records them as sent.
fn h3_record(h3tx: u8[>..]&, ci: i64, built: H3Built[..3]&, refs: const H3Ref[:], now: i64) {
    let c .= h3conns[ci];
    var used = 0;
    for b in built {
        let size = b.end + 16 - b.at;
        if b.len_at >= 0 { qv_put2_at(h3tx, b.len_at, b.end + 16 - b.pn_at); }
        let sp .= c.sp[b.space];
        sp.largest_sent = b.pn;
        if b.space == 2 { c.sealed++; }
        let in_flight = b.eliciting || b.padded;
        // An ACK-only packet has nothing to send again or count in flight,
        // and a client needn't acknowledge it (RFC 9000, section 13.2.1), so
        // a record of it could stay for the connection's life.
        if !in_flight && b.refs_len == 0 { continue; }
        var at: i64 = 0;
        if b.refs_len > 0 {
            let r = h3refs.alloc_slice(b.refs_len);
            h3refs_live += b.refs_len;
            r.move_from(refs[used..used + b.refs_len]);
            at = h3refs.index_of(r[0]);
        }
        used += b.refs_len;
        sent_add(ci, b.space, H3Sent { conn: ci as i32, gen: c.gen, pn: b.pn, time: now, size: size,
                                        eliciting: b.eliciting, in_flight: in_flight, refs_at: at, refs_n: b.refs_len });
        if b.eliciting {
            sp.last_eliciting = now;
            sp.eliciting_in_flight++;
        }
        if in_flight { c.in_flight += size; }
    }
}

// Lays out and queues one datagram of connection ci, in h3tx, with its
// packets' frames in refs: false when it has nothing to send now.
fn h3_datagram_out(h3tx: u8[>..]&, h3refs_now: H3Ref[>..]&, refs: H3Ref[>..]&, ci: i64, now: i64) -> bool {
    let c .= h3conns[ci];
    guard h3_tx_begin(c.listener, c.peer) else { return false; }
    h3tx.clear();
    refs.clear();
    let start = 0;
    var room = c.dg_max;
    // Until the client's address is validated, at most three times what it
    // sent (RFC 9000, section 8.1).
    if !c.validated { room = min(room, 3 * c.rx_bytes - c.tx_bytes); }
    guard room >= 64 else { return false; }
    var built: H3Built[..3] = [];
    for s in 3 {
        let used = h3tx.len - start;
        if room - used < 64 { break; }
        if !tls::quic_can_seal(c.t, h3_space_key(s)) { continue; }
        let before = built.len;
        if h3_packet_out(h3tx, h3refs_now, ci, s, room - used, now, built) {
            built[before].refs_at = refs.len;
            refs.append(h3refs_now);
        }
    }
    guard built.len > 0 else { return false; }
    // A datagram with an ack-eliciting Initial is padded to 1,200 bytes
    // (RFC 9000, section 14.1), in its last packet before the tag.
    var initial = false;
    for b in built { initial = initial || (b.space == 0 && b.eliciting); }
    let size = h3tx.len - start;
    if initial && size < H3_DATAGRAM {
        let extra = H3_DATAGRAM - size;
        let last .= built[built.len - 1];
        for i in extra { h3tx.push(0); }
        last.end += extra;
        last.padded = true;
    }
    // Queued unsealed: h3_seal_queued seals the flush's packets together,
    // before anything is sent.
    h3_record(h3tx, ci, built, refs, now);
    if h3seal_n == 0 {
        h3seal_conn = c.t;
        h3seal_q = h3q_len;
        h3seal_count = h3tx_count;
    }
    for b in built {
        if h3seal.len == h3seal_n { h3seal.push(tls::QuicPacket { .. }); }
        h3seal[h3seal_n] = tls::QuicPacket { at: h3q_len + b.at, len: b.end + 16 - b.at,
                                             hdr_len: b.pn_at - b.at + b.pn_len, pn_len: b.pn_len, pn: b.pn,
                                             key: h3_space_key(b.space) };
        h3seal_n++;
    }
    h3conns[ci].tx_bytes += h3tx.len;
    h3_tx_end(c.listener, c.peer, h3tx);
    // The AEAD's limit closes the connection rather than wait on a key
    // update (RFC 9001, section 6.6).
    if h3conns[ci].sealed >= H3_AEAD_PACKETS { h3_close_conn(ci, false, QE_AEAD_LIMIT_REACHED, 0, now); }
    return true;
}

// The CONNECTION_CLOSE of a connection that's closing, at each level it has
// keys for: an application's close goes as a transport APPLICATION_ERROR
// (0x0c) outside 1-RTT (RFC 9000, section 10.2.3).
fn h3_close_out(h3tx: u8[>..]&, ci: i64, now: i64) {
    let c .= h3conns[ci];
    guard h3_tx_begin(c.listener, c.peer) else { return; }
    h3tx.clear();
    var built: H3Built[..3] = [];
    for s in 3 {
        if !tls::quic_can_seal(c.t, h3_space_key(s)) { continue; }
        if s == 2 && !c.shaken { continue; }
        let sp .= c.sp[s];
        let at = h3tx.len;
        let pn = sp.next_pn;
        let pn_len = quic_pn_len(pn, sp.largest_acked);
        var len_at: i64 = -1;
        if s < 2 {
            h3tx.push((0xc0 | ((if s == 0 { QP_INITIAL } else { QP_HANDSHAKE }) << 4) | (pn_len - 1)) as! u8);
            put_be(h3tx, QUIC_V1, 4);
            h3tx.push(c.dcid.len as! u8);
            h3tx.append(c.dcid);
            h3tx.push(H3_CID_LEN);
            put_be(h3tx, c.cid as! i64, H3_CID_LEN);
            if s == 0 { h3tx.push(0); }
            len_at = h3tx.len;
            h3tx.push(0x40);
            h3tx.push(0);
        } else {
            h3tx.push((0x40 | ((c.phase as i64) << 2) | (pn_len - 1)) as! u8);
            h3tx.append(c.dcid);
        }
        let pn_at = h3tx.len;
        put_be(h3tx, pn, pn_len);
        let app = c.close_app && s == 2;
        let code = if c.close_app && s < 2 { 0x0c } else { c.close_code };
        quic_write_close(h3tx, app, code, c.close_frame);
        while h3tx.len - pn_at < 4 { h3tx.push(QF_PADDING); }
        let payload_end = h3tx.len;
        for i in 16 { h3tx.push(0); }
        sp.next_pn++;
        built.push(H3Built { space: s, at: at, len_at: len_at, pn_at: pn_at, pn_len: pn_len, pn: pn, end: payload_end,
                             eliciting: false, padded: false, refs_at: 0, refs_len: 0 });
    }
    guard built.len > 0 else { return; }
    for b in built {
        if b.len_at >= 0 { qv_put2_at(h3tx, b.len_at, b.end + 16 - b.pn_at); }
        guard tls::quic_seal(c.t, h3_space_key(b.space), h3tx[b.at..b.end + 16], b.pn_at - b.at + b.pn_len, b.pn_len,
                             b.pn) else { return; }
    }
    h3_tx_end(c.listener, c.peer, h3tx);
}

// Sends connection ci's path MTU probe, if one is due: a datagram of the
// size it probes for, one 1-RTT packet of a PING and padding, within the
// congestion window. It goes alone, not through the queue: the socket sets
// DF (IP_PMTUDISC_PROBE), so the kernel refuses it on a path with a smaller
// MTU, and a GSO run with it would fail whole. Refused or not, it counts as
// sent, and loss detection finds it lost.
fn h3_probe_out(h3tx: u8[>..]&, ci: i64, now: i64) {
    let c .= h3conns[ci];
    guard c.shaken && !c.probing && now >= c.probe_at else { return; }
    let size = min(H3_DATAGRAM_MAX, c.peer_params.max_udp_payload_size);
    guard size > c.dg_max else {
        c.probe_at = 0x7fffffffffffffff;
        return;
    }
    guard c.cwnd - c.in_flight >= size else { return; }
    h3tx.clear();
    let sp .= c.sp[2];
    let pn = sp.next_pn;
    let pn_len = quic_pn_len(pn, sp.largest_acked);
    h3tx.push((0x40 | ((c.phase as i64) << 2) | (pn_len - 1)) as! u8);
    h3tx.append(c.dcid);
    let pn_at = h3tx.len;
    put_be(h3tx, pn, pn_len);
    h3tx.push(QF_PING);
    while h3tx.len < size - 16 { h3tx.push(QF_PADDING); }
    let end = h3tx.len;
    for i in 16 { h3tx.push(0); }
    sp.next_pn++;
    var built: H3Built[..3] = [];
    built.push(H3Built { space: 2, at: 0, len_at: -1, pn_at: pn_at, pn_len: pn_len, pn: pn, end: end,
                         eliciting: true, padded: false, refs_at: 0, refs_len: 0 });
    var refs: H3Ref[>..] = [];
    let sealed = h3_seal(h3tx, ci, built, refs, now);
    h3sent[c.sp[2].tail].probe = true;
    c.probing = true;
    guard sealed else { return; }
    c.tx_bytes += h3tx.len;
    let sizes: i32[1]     = [h3tx.len as i32];
    let peers: UdpPeer[1] = [c.peer];
    net_udp_send(h3fds[c.listener], h3tx, sizes, peers, false);
}

// Sends what connection ci has, as many datagrams as it takes, each laid out
// in dg, with its packets' frames in refs, and its path MTU probe.
fn h3_flush(ci: i64, now: i64) {
    var dg:       u8[>..]    = [];
    var refs_now: H3Ref[>..] = [];
    var refs:     H3Ref[>..] = [];
    let c .= h3conns[ci];
    if c.state == H3_DRAINING { return; }
    if c.state == H3_CLOSING {
        if c.owe_close {
            c.owe_close = false;
            h3_close_out(dg, ci, now);
        }
        return;
    }
    h3_probe_out(dg, ci, now);
    for i in 256 {
        guard h3conns[ci].live && h3conns[ci].state == H3_OPEN && h3_datagram_out(dg, refs_now, refs, ci, now) else {
            break;
        }
    }
    h3_seal_queued();
    let c2 .= h3conns[ci];
    if c2.live && c2.state == H3_CLOSING && c2.owe_close {
        c2.owe_close = false;
        h3_close_out(dg, ci, now);
    }
}

// ---- HTTP/3 ----

// A request stream's HTTP/3 state and its exchange, by the stream's index in
// h3strms: the frame being read, the request kept while its body gathers,
// as h2 gathers one, and the response's head while begin keeps it open.
struct H3Ex<S> {
    data_left:    i64   = 0,
    skip_left:    i64   = 0,
    headers:      bool  = false,
    trailed:      bool  = false, // its trailers came, which may be empty
    called:       bool  = false,
    over:         bool  = false, // the handler has had the request's end
    gathering:    bool  = false,
    length:       i64   = -1,
    received:     i64   = 0,
    method_len:   i64   = 0,
    target_len:   i64   = 0,
    rq:           H3Run = H3Run { .. },
    held:         H3Run = H3Run { .. },
    held_at:      i64   = 0,     // how much of held went as BODY
    trailers:     H3Run = H3Run { .. },
    head:         H3Run = H3Run { .. },
    headers_sent: bool  = false,
    ended:        bool  = false,
    x:            Exchange<S>,
}

// A worker's HTTP/3: each request stream's exchange, by its stream's index.
struct H3ServerOf<S> { ex: H3Ex<S>[>..] }

// A worker's HTTP/3 server, for a loop whose handler's state starts as fresh.
// Its connections are the TlsServer's beside it, whose context, or the one
// its chooser moves a connection to, must list "h3".
fn h3_server<S>(fresh: S) -> H3ServerOf<S> { H3ServerOf<S> { .. } }

// The server of serve(cfg, t, q) and serve_epoll(cfg, t, q), whose handler
// takes the whole request.
type H3Server = H3ServerOf<bool>;

fn h3_server() -> H3Server { h3_server(false) }

fn h3_ex<S>(q: H3ServerOf<S>&, k: i64) -> H3Ex<S>& {
    while q.ex.len <= k { q.ex.push(H3Ex<S> { .. }); }
    return q.ex[k];
}

// Appends the QPACK field section of the HTTP/1.1 response head at text's
// front, once it's whole, as h2_head_block does for HPACK: the fields' names
// lowercased in text itself, and HTTP/1.1's connection fields dropped
// (RFC 9114, section 4.2). Returns the head's length with its blank line, or
// -1 while it isn't whole.
fn h3_head_block(fb: u8[>..]&, text: u8[:]) -> i64 {
    var start = 0;
    var at = 0;
    var line_end: i64 = -1;
    loop {
        let nl = position(text[at..], '\n');
        guard nl >= 0 else { return -1; }
        let e = at + nl;
        at = e + 1;
        guard e > start && text[e - 1] == '\r' else { continue; }
        if e - 1 == start { break; }
        if line_end < 0 { line_end = e - 1; }
        start = at;
    }
    let size = at;
    let memo = size <= H3_MEMO;
    if memo {
        for k in H3_MEMOS {
            let m = k * H3_MEMO;
            if size == h3memo_head_len[k] && text[..size] == h3memo_head[m..m + size] {
                fb.append(h3memo_block[m..m + h3memo_block_len[k]]);
                return size;
            }
        }
    }
    let slot = h3memo_next;
    let m = slot * H3_MEMO;
    // Before the names are lowercased in text.
    if memo {
        if h3memo_head.len == 0 {
            push_n(h3memo_head, 0, H3_MEMOS * H3_MEMO);
            push_n(h3memo_block, 0, H3_MEMOS * H3_MEMO);
        }
        h3memo_head[m..m + size].move_from(text[..size]);
        h3memo_head_len[slot] = 0;
    }
    let base = fb.len;
    qpack_begin(fb);
    let line = if line_end > 0 { text[..line_end] } else { text[..0] };
    var status: i32 = 500;
    if line.len >= 12 && ascii::is_digit(line[9]) && ascii::is_digit(line[10]) && ascii::is_digit(line[11]) {
        let d0: i32 = line[9] - '0';
        let d1: i32 = line[10] - '0';
        let d2: i32 = line[11] - '0';
        status = d0 * 100 + d1 * 10 + d2;
    }
    qpack_status(fb, status);
    h3_field_lines(fb, text, line.len + 2, size);
    let n = fb.len - base;
    if memo && n <= H3_MEMO {
        h3memo_block[m..m + n].move_from(fb[base..]);
        h3memo_block_len[slot] = n;
        h3memo_head_len[slot] = size;
        h3memo_next = (slot + 1) % H3_MEMOS;
    }
    return size;
}

// Appends the QPACK of the field lines of text[pos0..size], which ends with a
// blank line: the names lowercased in text itself, and HTTP/1.1's connection
// fields dropped.
fn h3_field_lines(fb: u8[>..]&, text: u8[:], pos0: i64, size: i64) {
    var pos = pos0;
    while pos < size - 2 {
        let cr = pos + find(text[pos..], "\r\n");
        let l = text[pos..cr];
        pos = cr + 2;
        let colon = position(l, ':');
        if colon <= 0 { continue; }
        let name = l[..colon];
        for &ch in name { if ch >= 'A' && ch <= 'Z' { ch += 32; } }
        if name == "connection" || name == "keep-alive" || name == "proxy-connection" ||
           name == "transfer-encoding" || name == "upgrade" { continue; }
        qpack_encode(fb, name, trim(l[colon + 1..]));
    }
}

// Queues an HTTP/3 frame of kind with payload on stream k.
fn h3_queue_frame(k: i64, kind: i64, payload: const u8[:]) {
    var head: u8[>..] = [];
    qv_put(head, kind);
    qv_put(head, payload.len);
    tx_put(h3strms[k].tx, head);
    tx_put(h3strms[k].tx, payload);
    h3conns[h3strms[k].conn].queued += head.len + payload.len;
    strm_sends(k);
}

// Queues HEADERS for the HTTP/1.1 head at text's front, and DATA for what
// follows it, once the head is whole: false while it isn't.
fn h3_emit_head(k: i64, text: u8[:]) -> bool {
    var fb: u8[>..] = [];
    let size = h3_head_block(fb, text);
    guard size >= 0 else { return false; }
    h3_queue_frame(k, H3F_HEADERS, fb);
    if text.len > size { h3_queue_frame(k, H3F_DATA, text[size..]); }
    return true;
}

// Turns what the handler wrote for stream k into frames: the HTTP/1.1 head
// into HEADERS once it's whole, the rest into DATA, and the trailers end
// leaves after the body into HEADERS, with the stream's end once the
// response has ended.
fn h3_emit<S>(q: H3ServerOf<S>&, k: i64, all: u8[:]) {
    let e .= q.ex[k];
    let st .= h3strms[k];
    var bytes = all;
    var tail = all[..0];
    match e.x.stream.framing {
        Trailers t => {
            e.x.stream.framing = Framing.Close;
            bytes = all[..t.at];
            tail = all[t.at..];
        },
        _ => {},
    }
    guard !e.ended && !st.tx_stopped else { return; }
    // Ended by http::cut: reset, so the client doesn't take what went for
    // the whole response (RFC 9114, section 4.1.1). The handler ended the
    // exchange itself, so it's owed no CLOSED, as h3_reset's would be.
    if e.x.stream.framing == Framing.Cut {
        h3_stop_both(k, H3_REQUEST_CANCELLED);
        e.ended = true;
        return;
    }
    if !e.headers_sent {
        if e.head.cap > 0 {
            run_append(e.head, bytes);
            guard h3_emit_head(k, run_bytes(e.head)) else { return; }
            run_drop(e.head);
        } else if !h3_emit_head(k, bytes) {
            // begin's head, open until the first send.
            e.head = run_of(bytes);
            return;
        }
        e.headers_sent = true;
    } else if bytes.len > 0 && !e.x.head {
        h3_queue_frame(k, H3F_DATA, bytes);
    }
    if tail.len > 0 {
        var fb: u8[>..] = [];
        qpack_begin(fb);
        h3_field_lines(fb, tail, 0, tail.len);
        h3_queue_frame(k, H3F_HEADERS, fb);
    }
    if !e.x.stream.open {
        st.tx.fin = true;
        e.ended = true;
        strm_sends(k);
    }
}

// Reply.fd on connection ci, for peer (quic_peers): below -1, since a request
// on a UDP socket has no socket of its own.
fn h3_reply_fd(ci: i64) -> i32 { (-2 - ci) as! i32 }

// Calls H for ev on stream k's exchange, and turns what it wrote into
// frames. Returns whether it wrote anything.
fn h3_call<S, H>(q: H3ServerOf<S>&, ci: i64, k: i64, ev: Event, common: const u8[:]) -> bool {
    let e .= q.ex[k];
    let was_open = e.x.stream.open;
    e.x.stream.moved = false;
    var out: u8[>..] = [];
    H(ev, &e.x.state, Reply { buf: out, common: common, keep_alive: e.x.keep_alive, minor: H2_MINOR,
                              head: e.x.head, stream: e.x.stream, fd: h3_reply_fd(ci) });
    let any = out.len > 0;
    // A whole answer ends a wait, whose timer another exchange's wait in this
    // pass can then have.
    if (any || was_open) && e.x.stream.waiting && !e.x.stream.open { h2_unwait(e.x.stream); }
    retire(e.x.stream);
    strm_waits(k, e.x.stream.waiting);
    if !e.x.answered && !e.x.stream.open && (any || was_open) { e.x.answered = true; }
    if any || (was_open && !e.x.stream.open) { h3_emit(q, k, out); }
    // The handler dropped the rest of the body (drop_input): none of it comes,
    // nor END, and the client is told to stop at once. RFC 9114, section 4.1,
    // lets that go before the response, which the client must take whole.
    if e.x.stream.dropped && !e.x.skip {
        e.x.skip = true;
        e.over = true;
        h3conns[ci].kept -= e.held.cap;
        run_drop(e.held);
        h3_stop_request(k);
    }
    if !e.x.keep_alive { h3conns[ci].goaway_owed = true; }
    return any;
}

// Drops the runs stream k's exchange e keeps.
fn h3_unkeep<S>(k: i64, e: H3Ex<S>&) {
    h3conns[h3strms[k].conn].kept -= e.rq.cap + e.held.cap + e.trailers.cap;
    run_drop(e.rq);
    run_drop(e.held);
    run_drop(e.trailers);
    run_drop(e.head);
}

// Calls H with CLOSED for stream k's exchange, if it was owed another call,
// with status, the refusal the loop writes in the handler's place, or 0, and
// gives back what it held.
fn h3_abandon<S, H>(q: H3ServerOf<S>&, k: i64, status: i32) {
    let e .= q.ex[k];
    let x .= e.x;
    let owed = e.called && (x.stream.open || x.stream.waiting || !x.answered);
    h2_unwait(x.stream);
    retire(x.stream);
    strm_waits(k, false);
    if owed {
        var sink: u8[>..] = [];
        let none = Request { .. };
        x.stream.timer = Handle { slot: OVER, gen: 0 };
        H(Event { kind: CLOSED, req: none, data: "", whole: false, trailers: "", status: status }, &x.state,
          Reply { buf: sink, common: "", keep_alive: x.keep_alive, minor: H2_MINOR, head: x.head, stream: x.stream,
                  fd: h3_reply_fd(h3strms[k].conn) });
    }
    h3_unkeep(k, e);
    q.ex[k] = H3Ex<S> { .. };
}

// Answers stream k with a refusal of status, if nothing of its response went
// yet, and stops the rest of its request.
fn h3_refuse<S, H>(q: H3ServerOf<S>&, k: i64, status: i32, common: const u8[:]) {
    let e .= q.ex[k];
    guard !e.x.answered && !e.x.stream.open && !e.headers_sent else { return; }
    h3_abandon(q, k, status, H);
    let e2 .= q.ex[k];
    e2.called = true;
    e2.x.answered = true;
    var out: u8[>..] = [];
    refuse(out, status, common);
    h3_emit(q, k, out);
    h3_stop_request(k);
}

// Stops the rest of stream k's request, which the response doesn't need.
fn h3_stop_request(k: i64) {
    let st .= h3strms[k];
    guard !st.rx_stopped && (st.rx.fin < 0 || st.rx.read < st.rx.fin) else { return; }
    h3_stop_rx(k, H3_NO_ERROR);
}

// Takes no more of stream k, whose client is owed STOP_SENDING with code.
// What came of it and wasn't read is dropped: where the client's end came too,
// nothing later would give its credit back.
fn h3_stop_rx(k: i64, code: i64) {
    let st .= h3strms[k];
    st.rx_stopped = true;
    st.owe_stop = true;
    st.stop_code = code;
    h3_drop_rest(st.conn, k, st.rx.high);
    strm_owes(k);
}

// Resets stream k with code: a malformed request (RFC 9114, section 4.1.2),
// or one refused.
fn h3_reset<S, H>(q: H3ServerOf<S>&, k: i64, code: i64) {
    h3_abandon(q, k, 0, H);
    h3_stop_both(k, code);
    q.ex[k].ended = true;
}

// h3_reset of a request for what its client did: its own reset, or an error.
// One not yet answered in full spends of the budget for resets, against the
// 2023 rapid reset attack, which on h2 opened streams past any limit by
// resetting each (RFC 9114, section 10.5). A client that leaves a page resets
// up to H3_STREAMS at once, a quarter of the burst.
fn h3_fault<S, H>(q: H3ServerOf<S>&, k: i64, code: i64, now: i64) {
    let ci: i64 = h3strms[k].conn;
    if !h3_ex(q, k).ended {
        let c .= h3conns[ci];
        c.resets_until = max(c.resets_until, now) + H3_RESET_MS;
        if c.resets_until - now > H2_RESET_BURST * H3_RESET_MS { h3_close_conn(ci, true, H3_EXCESSIVE_LOAD, 0, now); }
    }
    h3_reset(q, k, code, H);
}

// Owes RESET_STREAM and STOP_SENDING with code for stream k, as far as each
// side isn't stopped already.
fn h3_stop_both(k: i64, code: i64) {
    let st .= h3strms[k];
    h3_stop_tx(k, code);
    if !st.rx_stopped { h3_stop_rx(k, code); }
}

// Sends no more of stream k's response, whose client is owed RESET_STREAM
// with code: false, with nothing done, where it was stopped already, or the
// client has all of it.
fn h3_stop_tx(k: i64, code: i64) -> bool {
    let st .= h3strms[k];
    guard !st.tx_stopped && !tx_done(st.tx) else { return false; }
    st.tx_stopped = true;
    st.owe_reset = true;
    st.reset_code = code;
    st.tx.lost.s.clear();
    strm_owes(k);
    return true;
}

// The request kept while its body gathered. A body without a content-length
// is chunked, as HTTP/1.1 marks a body whose length is known only at its end.
fn h3_kept_request<S>(e: H3Ex<S>&) -> Request {
    let m = e.method_len;
    let t = m + e.target_len;
    let rq = run_bytes(e.rq);
    return Request { method: rq[..m], target: rq[m..t], minor: 1, keep_alive: true,
                     body: max(e.length, 0), chunked: e.length < 0, fields: rq[t..], .. };
}

// After a call that leaves the exchange owing an answer: one that did
// nothing, and doesn't wait, gets 500, as HTTP/1.1's does.
fn h3_owe_answer<S, H>(q: H3ServerOf<S>&, k: i64, common: const u8[:]) {
    let e .= q.ex[k];
    if !e.x.answered && !e.x.stream.open && !e.x.stream.waiting { h3_refuse(q, k, 500, common, H); }
}

// Whether e's exchange waits with its body held back: unless its wait takes
// it (take_input), as h2_holds says.
fn h3_holds<S>(e: H3Ex<S>&) -> bool { e.x.stream.waiting && e.x.stream.wait_ms >= 0 }

// Goes on with stream k's exchange, whose wait ended, with ev, its WAKE,
// REPLY, or TIMEOUT. What it held of the body, and MORE, come in the
// connection's turn.
fn h3_resume<S, H>(q: H3ServerOf<S>&, k: i64, ev: Event, common: const u8[:], now: i64) {
    let ci: i64 = h3strms[k].conn;
    // A socket still armed for the wait would wake the next one.
    net_disarm(q.ex[k].x.stream.later.key);
    if h3_rests(h3conns[ci]) { h3conns[ci].moved_at = now; }
    h3_rested(h3conns[ci], now);
    h3_call(q, ci, k, ev, common, H);
    if q.ex[k].over {
        h3_owe_answer(q, k, common, H);
        strm_due(ci, k);
    } else {
        // A response that ended before the request, as in h3_body.
        if q.ex[k].ended { h3_stop_request(k); }
        strm_readable(ci, k);
    }
    h3_touch(ci);
}

// A whole field section for stream k: the request (RFC 9114, section 4.3.1),
// checked as h2 checks one, or its trailers.
fn h3_field_section<S, H>(q: H3ServerOf<S>&, ci: i64, k: i64, fb: const u8[:], ended: bool, cfg: const Config&,
                         fresh: const S&, common: const u8[:], now: i64) {
    let trailers = q.ex[k].headers;
    var fields: u8[>..] = [];
    var pseudo: u8[>..] = [];
    var cookie: u8[>..] = [];
    var huff:   u8[>..] = [];
    var bad = false;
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
    let mo .= h3fields_memo;
    if !trailers && mo.section.len > 0 && fb.len == mo.section.len && mo.size <= cfg.max_head && fb == mo.section {
        fields.append(mo.fields);
        pseudo.append(mo.pseudo);
        size = mo.size;
        m0 = mo.m0; m1 = mo.m1;
        p0 = mo.p0; p1 = mo.p1;
        a0 = mo.a0; a1 = mo.a1;
        scheme = mo.scheme;
        web = mo.web;
        host = mo.host;
        length = mo.length;
        unmet = mo.unmet;
    } else {
        // One byte of the section can stand for a static entry's 70, so
        // nothing is kept past max_head.
        let ok = qpack_decode(fb, huff) { name, value =>
            size += name.len + value.len + 32;
            if !bad && size <= cfg.max_head {
                if name.len > 0 && name[0] == ':' {
                    if regular || trailers { bad = true; }
                    else if name == ":method" && m0 < 0 {
                        m0 = pseudo.len; pseudo.append(value); m1 = pseudo.len;
                    } else if name == ":path" && p0 < 0 {
                        p0 = pseudo.len; pseudo.append(value); p1 = pseudo.len;
                    } else if name == ":authority" && a0 < 0 {
                        a0 = pseudo.len; pseudo.append(value); a1 = pseudo.len;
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
                        if cookie.len > 0 { cookie.append("; "); }
                        cookie.append(value);
                    } else {
                        if name == "host" {
                            // One Host, the same as :authority (section
                            // 4.3.1), which comes before it.
                            if host || a0 >= 0 && !same_name(value, pseudo[a0..a1]) || !is_host(value) { bad = true; }
                            host = true;
                        }
                        if name == "expect" {
                            if eq_fold(value, "100-continue") { expect = true; } else { unmet = true; }
                        }
                        if name == "content-length" {
                            let n, nok = parse_int(value);
                            if !nok || !digits_only(value) || (length >= 0 && n != length) { bad = true; }
                            length = n;
                        }
                        fields.append(name);
                        fields.append(": ");
                        fields.append(value);
                        fields.append("\r\n");
                    }
                }
            }
        };
        guard ok else {
            h3_close_conn(ci, true, QPACK_DECOMPRESSION_FAILED, 0, now);
            return;
        }
        if cookie.len > 0 {
            fields.append("cookie: ");
            fields.append(cookie);
            fields.append("\r\n");
        }
        if !trailers && !bad && !expect && size <= cfg.max_head && fb.len <= H3_FIELDS_MEMO &&
           fields.len <= 2 * H3_FIELDS_MEMO && pseudo.len <= 2 * H3_FIELDS_MEMO {
            mo.section.clear();
            mo.section.append(fb);
            mo.fields.clear();
            mo.fields.append(fields);
            mo.pseudo.clear();
            mo.pseudo.append(pseudo);
            mo.size = size;
            mo.m0 = m0; mo.m1 = m1;
            mo.p0 = p0; mo.p1 = p1;
            mo.a0 = a0; mo.a1 = a1;
            mo.scheme = scheme;
            mo.web = web;
            mo.host = host;
            mo.length = length;
            mo.unmet = unmet;
        }
    }
    if trailers {
        guard !bad && size <= cfg.max_head else {
            h3_fault(q, k, H3_MESSAGE_ERROR, now, H);
            return;
        }
        // The handler gets them at the request's end, which may come later.
        let e .= q.ex[k];
        e.trailed = true;
        e.trailers = run_of(fields[..]);
        h3conns[h3strms[k].conn].kept += e.trailers.cap;
        return;
    }
    let connect = m0 >= 0 && pseudo[m0..m1] == "CONNECT";
    // An http or https request names its authority, in :authority or Host
    // (section 4.3.1).
    if web && a0 < 0 && !host { bad = true; }
    // No body follows (section 4.1.2). A remembered head is checked too, since
    // its section doesn't say whether one does.
    if ended && length > 0 { bad = true; }
    if m0 < 0 || (connect && (a0 < 0 || scheme || p0 >= 0)) || (!connect && (!scheme || p0 < 0 || p1 == p0)) {
        bad = true;
    } else if !connect && !h2_request_ok(pseudo[m0..m1], pseudo[p0..p1]) {
        bad = true;
    }
    // A head past max_head was kept only in part, and gets 431 below.
    if bad && size <= cfg.max_head {
        h3_fault(q, k, H3_MESSAGE_ERROR, now, H);
        return;
    }
    // Past the slots a later key has room for (h3_live_keys).
    guard k < h3_keys else {
        h3_reset(q, k, H3_REQUEST_REJECTED, H);
        return;
    }
    let e .= q.ex[k];
    e.headers = true;
    e.called = false;
    e.x = Exchange<S> { state: fresh, .. };
    e.x.keep_alive = true;
    e.x.minor = H2_MINOR;
    e.x.since = now;
    e.x.began = now;
    e.x.stream.direct = false;
    e.x.stream.later = MailAddress {
        box: wake_box, key: if wake_box.slot >= 0 { later_draw(h3_first + k) } else { later_base(h3_first + k) },
    };
    e.length = length;
    if size > cfg.max_head { h3_refuse(q, k, 431, common, H); return; }
    // Valid (section 4.4), but this server makes no tunnels.
    if connect { h3_refuse(q, k, 501, common, H); return; }
    if p1 - p0 > cfg.max_line { h3_refuse(q, k, 414, common, H); return; }
    if length > cfg.max_body { h3_refuse(q, k, 413, common, H); return; }
    if unmet { h3_refuse(q, k, 417, common, H); return; }
    if a0 >= 0 && !host {
        fields.append("host: ");
        fields.append(pseudo[a0..a1]);
        fields.append("\r\n");
    }
    let method = pseudo[m0..m1];
    let target = pseudo[p0..p1];
    e.x.head = method == "HEAD";
    if ended {
        e.called = true;
        e.over = true;
        let req = Request { method: method, target: target, minor: 1, keep_alive: true, fields: fields, .. };
        h3_call(q, ci, k, Event { kind: REQUEST, req: req, data: "", whole: true, trailers: "" }, common, H);
        h3_owe_answer(q, k, common, H);
        return;
    }
    e.gathering = true;
    e.method_len = method.len;
    e.target_len = target.len;
    e.rq = run_new(method.len + target.len + fields.len);
    h3conns[h3strms[k].conn].kept += e.rq.cap;
    let rq = run_bytes(e.rq);
    rq[..method.len].move_from(method);
    rq[method.len..method.len + target.len].move_from(target);
    rq[method.len + target.len..].move_from(fields[..]);
    guard cfg.head_first else { return; }
    // The handler may refuse before any of the body. One that didn't gets it,
    // which the client may hold back until it's told to go on.
    h3_begin_body(q, ci, k, common, H);
    let e2 .= q.ex[k];
    guard expect && !e2.ended && !e2.over && !e2.x.answered && !e2.x.stream.open else { return; }
    var go_on: u8[>..] = [];
    qpack_begin(go_on);
    qpack_status(go_on, 100);
    h3_queue_frame(k, H3F_HEADERS, go_on);
}

// Whether the handler still takes the body: not once its response has ended,
// whole or cut, as HTTP/1.1 drops the rest of a body then.
fn h3_takes_body<S>(e: H3Ex<S>&) -> bool { return !(e.ended || e.x.answered && !e.x.stream.open); }

// A piece of stream k's body.
fn h3_body<S, H>(q: H3ServerOf<S>&, ci: i64, k: i64, piece: const u8[:], cfg: const Config&,
                 common: const u8[:], now: i64) {
    let gone = Request { .. };
    let e .= q.ex[k];
    e.received += piece.len;
    if e.length >= 0 && e.received > e.length {
        h3_fault(q, k, H3_MESSAGE_ERROR, now, H);
        return;
    }
    guard h3_takes_body(e) else { return; }
    if e.received > cfg.max_body {
        // Once its response has begun, 413 can't go out: the stream is reset,
        // so the handler isn't left with a body cut short.
        if e.x.stream.open || e.headers_sent { h3_fault(q, k, H3_REQUEST_CANCELLED, now, H); }
        else { h3_refuse(q, k, 413, common, H); }
        return;
    }
    if e.gathering {
        run_append(e.held, piece);
        h3conns[ci].kept += piece.len;
        return;
    }
    h3_call(q, ci, k, Event { kind: BODY, req: gone, data: piece, whole: false, trailers: "" }, common, H);
    h3_body_called(q, k, common, H);
}

// After a call at which the body goes on. A response that ended before the
// request needs none of the rest, as h2's local_end resets the stream (RFC
// 9114, section 4.1); one that dropped it (drop_input) owes an answer.
fn h3_body_called<S, H>(q: H3ServerOf<S>&, k: i64, common: const u8[:]) {
    let e .= q.ex[k];
    if e.ended { h3_stop_request(k); }
    else if e.over { h3_owe_answer(q, k, common, H); }
}

// Whether n more bytes make e's body too long to gather: past max_head, or
// half the stream's window. One that's longer than it said, or than max_body,
// is refused first (h3_body).
fn h3_outgrows<S>(e: H3Ex<S>&, n: i64, cfg: const Config&) -> bool {
    return e.held.cap + n > min(cfg.max_head, H3_STREAM_WINDOW / 2) && e.received + n <= cfg.max_body &&
           (e.length < 0 || e.received + n <= e.length);
}

// Calls H for a body too long to gather: REQUEST, and in later turns of
// h3_request_in's loop what was gathered, as the first BODY.
fn h3_begin_body<S, H>(q: H3ServerOf<S>&, ci: i64, k: i64, common: const u8[:]) {
    let e .= q.ex[k];
    e.gathering = false;
    e.called = true;
    let req = h3_kept_request(e);
    h3_call(q, ci, k, Event { kind: REQUEST, req: req, data: "", whole: false, trailers: "" }, common, H);
    h3_body_called(q, k, common, H);
}

// The next piece of what was gathered, as BODY. The last gives its run back,
// as a response that ended does.
fn h3_gathered<S, H>(q: H3ServerOf<S>&, ci: i64, k: i64, common: const u8[:]) {
    let gone = Request { .. };
    if h3_takes_body(q.ex[k]) {
        let e .= q.ex[k];
        let at = e.held_at;
        let to = min(at + H3_BODY_MAX, e.held.cap);
        e.held_at = to;
        h3_call(q, ci, k, Event { kind: BODY, req: gone, data: run_bytes(e.held)[at..to], whole: false, trailers: "" }, common, H);
    }
    let e .= q.ex[k];
    if e.held_at >= e.held.cap || !h3_takes_body(e) {
        h3conns[ci].kept -= e.held.cap;
        run_drop(e.held);
    }
    h3_body_called(q, k, common, H);
}

// The client's end of stream k's request: REQUEST with the body gathered,
// or END, and the content-length checked (RFC 9114, section 4.1.2).
fn h3_request_end<S, H>(q: H3ServerOf<S>&, ci: i64, k: i64, common: const u8[:], now: i64) {
    let gone = Request { .. };
    let e .= q.ex[k];
    guard !e.over && (!e.ended || !e.x.answered) else { return; }
    if !e.headers {
        // A request stream that ended without its HEADERS.
        h3_fault(q, k, H3_REQUEST_INCOMPLETE, now, H);
        return;
    }
    if e.length >= 0 && e.received != e.length {
        h3_fault(q, k, H3_MESSAGE_ERROR, now, H);
        return;
    }
    e.over = true;
    if e.gathering {
        e.gathering = false;
        e.called = true;
        let req = h3_kept_request(e);
        h3_call(q, ci, k, Event { kind: REQUEST, req: req, data: run_bytes(e.held), whole: true, trailers: run_bytes(e.trailers) }, common, H);
        let e2 .= q.ex[k];
        h3conns[ci].kept -= e2.held.cap;
        run_drop(e2.held);
        h3_owe_answer(q, k, common, H);
        return;
    }
    if e.called && !e.x.answered || e.x.stream.open {
        h3_call(q, ci, k, Event { kind: END, req: gone, data: "", whole: false, trailers: run_bytes(e.trailers) }, common, H);
        h3_owe_answer(q, k, common, H);
    }
}

// What stream k, a request, received: its frames (RFC 9114, section 7), the
// HEADERS to the handler and DATA as the body. While its exchange waits
// without taking the body, what arrives stays in the stream's window, unread.
//
// As on h2, a frame that comes in pieces moves the stream (moved_at) only
// once it's whole, and an unknown one never does; a DATA frame's payload does
// as it comes. h3_frames counts the bytes that come while in_body is set, and
// this counts what the others turn out to be, never the same ones again.
fn h3_request_in<S, H>(q: H3ServerOf<S>&, ci: i64, k: i64, cfg: const Config&, fresh: const S&,
                       common: const u8[:], now: i64) {
    let st .= h3strms[k];
    if st.rx_stopped || st.tx_stopped {
        // Reset by the client, or its response stopped: the exchange is over.
        // A dropped body (drop_input) is reset because this side asked.
        if !h3_ex(q, k).ended && (st.tx_stopped || !q.ex[k].x.skip) { h3_fault(q, k, H3_REQUEST_CANCELLED, now, H); }
        return;
    }
    // A request after GOAWAY, or while the worker stops, is rejected
    // (section 5.2).
    if h3conns[ci].goaway_sent && !h3_ex(q, k).headers {
        h3_fault(q, k, H3_REQUEST_REJECTED, now, H);
        return;
    }
    h3_ex(q, k);
    let counted = st.in_body;
    loop {
        let st2 .= h3strms[k];
        guard !st2.rx_stopped && h3conns[ci].state == H3_OPEN else { return; }
        let bytes = rx_ready(st2.rx);
        let e .= q.ex[k];
        if h3_holds(e) {
            st2.in_body = true;
            return;
        }
        if e.called && e.held.cap > 0 {
            h3_gathered(q, ci, k, common, H);
            continue;
        }
        if e.data_left > 0 && bytes.len > 0 {
            var n = min(e.data_left, bytes.len);
            if e.gathering && h3_outgrows(e, n, cfg) {
                h3_begin_body(q, ci, k, common, H);
                continue;
            }
            if !e.gathering { n = min(n, H3_BODY_MAX); }
            var piece: u8[>..] = [];
            piece.append(bytes[..n]);
            rx_take(h3strms[k].rx, n);
            h3_consumed(ci, k, n);
            e.data_left -= n;
            h3_body(q, ci, k, piece, cfg, common, now, H);
            continue;
        }
        if e.skip_left > 0 && bytes.len > 0 {
            let n = min(e.skip_left, bytes.len);
            rx_take(h3strms[k].rx, n);
            h3_consumed(ci, k, n);
            e.skip_left -= n;
            continue;
        }
        if bytes.len == 0 { break; }
        var r = QRd { at: 0, bad: false };
        let kind = qv(bytes, r);
        let len = qv(bytes, r);
        guard !r.bad else { break; }
        // DATA comes after the request's HEADERS, and neither comes after the
        // trailers (section 4.1).
        if kind == H3F_DATA && !e.headers || (kind == H3F_DATA || kind == H3F_HEADERS) && e.trailed {
            h3_close_conn(ci, true, H3_FRAME_UNEXPECTED, 0, now);
            return;
        }
        if kind == H3F_DATA {
            rx_take(h3strms[k].rx, r.at);
            h3_consumed(ci, k, r.at);
            e.data_left = len;
            if !counted && len > 0 && bytes.len > r.at { h3conns[ci].moved_at = now; }
            continue;
        }
        if kind == H3F_HEADERS {
            guard len <= 2 * cfg.max_head + 1024 else {
                h3_close_conn(ci, true, H3_EXCESSIVE_LOAD, 0, now);
                return;
            }
            guard bytes.len - r.at >= len else { break; }
            var fb: u8[>..] = [];
            fb.append(bytes[r.at..r.at + len]);
            rx_take(h3strms[k].rx, r.at + len);
            h3_consumed(ci, k, r.at + len);
            if !counted { h3conns[ci].moved_at = now; }
            let st3 .= h3strms[k];
            let ended = st3.rx.fin >= 0 && st3.rx.read == st3.rx.fin;
            h3_field_section(q, ci, k, fb, ended, cfg, fresh, common, now, H);
            continue;
        }
        if kind == H3F_CANCEL_PUSH || kind == H3F_SETTINGS || kind == H3F_PUSH_PROMISE || kind == H3F_GOAWAY ||
           kind == H3F_MAX_PUSH_ID || kind == 0x02 || kind == 0x06 || kind == 0x08 || kind == 0x09 {
            h3_close_conn(ci, true, H3_FRAME_UNEXPECTED, 0, now);
            return;
        }
        // An unknown frame is skipped (section 9).
        rx_take(h3strms[k].rx, r.at);
        h3_consumed(ci, k, r.at);
        q.ex[k].skip_left = len;
    }
    let st4 .= h3strms[k];
    st4.in_body = q.ex[k].data_left > 0;
    if st4.rx.fin >= 0 && st4.rx.read == st4.rx.fin && !st4.rx_stopped {
        let e .= q.ex[k];
        if e.data_left > 0 || e.skip_left > 0 {
            h3_fault(q, k, H3_FRAME_ERROR, now, H);
            return;
        }
        if rx_ready(st4.rx).len == 0 && !e.ended {
            st4.rx_stopped = true;
            h3_request_end(q, ci, k, common, now, H);
        }
    }
}

// A client's control stream (RFC 9114, section 6.2.1): its SETTINGS first,
// then GOAWAY and the frames it may carry.
fn h3_control_in(ci: i64, k: i64, now: i64) {
    loop {
        let st .= h3strms[k];
        let bytes = rx_ready(st.rx);
        if bytes.len == 0 { break; }
        var r = QRd { at: 0, bad: false };
        let kind = qv(bytes, r);
        let len = qv(bytes, r);
        guard !r.bad else { break; }
        guard len <= 65536 else {
            h3_close_conn(ci, true, H3_EXCESSIVE_LOAD, 0, now);
            return;
        }
        guard bytes.len - r.at >= len else { break; }
        let body = bytes[r.at..r.at + len];
        let c .= h3conns[ci];
        if !c.settings_seen {
            guard kind == H3F_SETTINGS else {
                h3_close_conn(ci, true, H3_MISSING_SETTINGS, 0, now);
                return;
            }
            c.settings_seen = true;
            var s = QRd { at: 0, bad: false };
            var code = 0;
            // Each identifier comes once (section 7.2.4.1): those under 64,
            // which hold every one defined, in a bitmask, and the rest,
            // reserved ones such as GREASE, sorted once the frame is read.
            var small = 0;
            var large: i64[>..] = [];
            while s.at < body.len && code == 0 {
                let id = qv(body, s);
                qv(body, s);
                // A frame cut short is H3_FRAME_ERROR (section 7.1), and
                // HTTP/2's settings have no place here (section 7.2.4.1).
                if s.bad { code = H3_FRAME_ERROR; }
                else if id >= 0x02 && id <= 0x05 { code = H3_SETTINGS_ERROR; }
                else if id >= 64 { large.push(id); }
                else if small & (1 << id) != 0 { code = H3_SETTINGS_ERROR; }
                else { small |= 1 << id; }
            }
            if code == 0 && large.len > 1 {
                sort(large);
                for i in 1..large.len {
                    if large[i] == large[i - 1] { code = H3_SETTINGS_ERROR; }
                }
            }
            guard code == 0 else {
                h3_close_conn(ci, true, code, 0, now);
                return;
            }
        } else if kind == H3F_SETTINGS || kind == H3F_DATA || kind == H3F_HEADERS || kind == H3F_PUSH_PROMISE ||
                  kind == 0x02 || kind == 0x06 || kind == 0x08 || kind == 0x09 {
            h3_close_conn(ci, true, H3_FRAME_UNEXPECTED, 0, now);
            return;
        } else if kind == H3F_CANCEL_PUSH {
            // This side promises no push.
            h3_close_conn(ci, true, H3_ID_ERROR, 0, now);
            return;
        } else if kind == H3F_MAX_PUSH_ID || kind == H3F_GOAWAY {
            var p = QRd { at: 0, bad: false };
            let id = qv(body, p);
            guard !p.bad && p.at == body.len else {
                h3_close_conn(ci, true, H3_FRAME_ERROR, 0, now);
                return;
            }
            let up = kind == H3F_MAX_PUSH_ID;
            guard if up { id >= c.push_max } else { id <= c.goaway_in } else {
                h3_close_conn(ci, true, H3_ID_ERROR, 0, now);
                return;
            }
            if up { c.push_max = id; } else { c.goaway_in = id; }
        }
        rx_take(h3strms[k].rx, r.at + len);
        h3_consumed(ci, k, r.at + len);
    }
}

// What the client's unidirectional stream k received: its type first
// (section 6.2), then as that type says. Its critical streams may not close.
fn h3_uni_in(ci: i64, k: i64, now: i64) {
    let st .= h3strms[k];
    if st.kind == K_UNI {
        let bytes = rx_ready(st.rx);
        var r = QRd { at: 0, bad: false };
        let kind = qv(bytes, r);
        if r.bad { return; }
        rx_take(st.rx, r.at);
        h3_consumed(ci, k, r.at);
        let c .= h3conns[ci];
        if kind == H3S_CONTROL {
            guard c.control_in < 0 else { h3_close_conn(ci, true, H3_STREAM_CREATION_ERROR, 0, now); return; }
            c.control_in = k as i32;
            st.kind = K_CONTROL_IN;
        } else if kind == H3S_ENCODER {
            guard c.encoder_in < 0 else { h3_close_conn(ci, true, H3_STREAM_CREATION_ERROR, 0, now); return; }
            c.encoder_in = k as i32;
            st.kind = K_ENCODER_IN;
        } else if kind == H3S_DECODER {
            guard c.decoder_in < 0 else { h3_close_conn(ci, true, H3_STREAM_CREATION_ERROR, 0, now); return; }
            c.decoder_in = k as i32;
            st.kind = K_DECODER_IN;
        } else if kind == H3S_PUSH {
            // Only a server pushes.
            h3_close_conn(ci, true, H3_STREAM_CREATION_ERROR, 0, now);
            return;
        } else {
            st.kind = K_IGNORED_IN;
        }
    }
    let st2 .= h3strms[k];
    if st2.kind == K_CONTROL_IN {
        h3_control_in(ci, k, now);
    } else if st2.kind == K_ENCODER_IN {
        // The encoder may set the table's capacity to 0, what this side
        // allows, and nothing more (RFC 9204, section 4.3). A capacity is
        // judged once its integer is whole, so that a stream that ends inside
        // one is closed, not in error; 0x20 alone is a capacity of 0.
        loop {
            let bytes = rx_ready(h3strms[k].rx);
            if bytes.len == 0 { break; }
            guard bytes[0] & 0xe0 == 0x20 else {
                h3_close_conn(ci, true, QPACK_ENCODER_STREAM_ERROR, 0, now);
                return;
            }
            var n = 1;
            if bytes[0] == 0x3f {
                while n < bytes.len && bytes[n] >= 0x80 { n++; }
                n++;
            }
            if n > bytes.len { break; }
            guard bytes[0] == 0x20 else {
                h3_close_conn(ci, true, QPACK_ENCODER_STREAM_ERROR, 0, now);
                return;
            }
            rx_take(h3strms[k].rx, n);
            h3_consumed(ci, k, n);
        }
    } else if st2.kind == K_DECODER_IN {
        // This side never inserts, so the decoder may only cancel streams:
        // a Section Acknowledgment or Insert Count Increment acknowledges
        // what was never sent (RFC 9204, sections 4.4.1 and 4.4.3).
        loop {
            let bytes = rx_ready(h3strms[k].rx);
            if bytes.len == 0 { break; }
            guard bytes[0] & 0xc0 == 0x40 else {
                h3_close_conn(ci, true, QPACK_DECODER_STREAM_ERROR, 0, now);
                return;
            }
            let id, p = hpack_read_int(bytes, 0, 6);
            if p < 0 { break; }
            rx_take(h3strms[k].rx, p);
            h3_consumed(ci, k, p);
        }
    } else if st2.kind != K_UNI {
        // An unknown stream's bytes are dropped.
        let n = rx_ready(st2.rx).len;
        rx_take(h3strms[k].rx, n);
        h3_consumed(ci, k, n);
    }
    let st3 .= h3strms[k];
    let critical = st3.kind == K_CONTROL_IN || st3.kind == K_ENCODER_IN || st3.kind == K_DECODER_IN;
    if critical && (st3.rx_stopped || st3.rx.fin >= 0) {
        h3_close_conn(ci, true, H3_CLOSED_CRITICAL_STREAM, 0, now);
    }
}

// Whether request stream k is done each way, its exchange over: then it
// closes, once the client has said so too (h3_ended).
fn h3_finished<S>(q: H3ServerOf<S>&, k: i64) -> bool {
    let st .= h3strms[k];
    let rx_done = st.rx_stopped || (st.rx.fin >= 0 && st.rx.read >= st.rx.fin);
    let tx_over = if st.tx_stopped { !st.owe_reset } else { tx_done(st.tx) };
    let open = q.ex.len > k && (q.ex[k].x.stream.open || q.ex[k].x.stream.waiting);
    return rx_done && tx_over && !open && !st.owe_stop && !st.owe_max;
}

// Gives back what request stream k held, finished, and closes it once its
// final size is known, and the client has this side's RESET_STREAM, if one
// went, which is sent again while it may be lost: whether it closed. The
// client has charged the size to the connection (RFC 9000, section 4.5), some
// of it perhaps lost for good, and owes it to a STOP_SENDING, as its end or a
// RESET_STREAM (section 3.5). One that sends or acknowledges neither keeps
// the stream as one of its H3_STREAMS.
fn h3_ended<S>(q: H3ServerOf<S>&, ci: i64, k: i64) -> bool {
    let st .= h3strms[k];
    let over = st.rx.fin >= 0 && (!st.tx_stopped || st.reset_acked);
    if q.ex.len > k {
        let e .= q.ex[k];
        h3_unkeep(k, e);
        q.ex[k] = H3Ex<S> { ended: !over, .. };
    }
    if over {
        strm_close(ci, k);
        return true;
    }
    // What a stopped response never sent; next is its final size, which a
    // RESET_STREAM sent again repeats.
    h3conns[ci].queued -= max(st.tx.end - st.tx.next, 0);
    st.tx.end = min(st.tx.end, st.tx.next);
    run_drop(st.tx.data);
    st.spent = true;
    return false;
}

// Whether request stream k's response, begun with begin, takes MORE: its
// request read or dropped, and room on its stream.
fn h3_wants_more<S>(q: H3ServerOf<S>&, k: i64) -> bool {
    guard q.ex.len > k else { return false; }
    let e .= q.ex[k];
    let st .= h3strms[k];
    return e.called && e.x.stream.open && !e.x.stream.waiting && !e.ended && !st.tx_stopped &&
           st.tx.end - st.tx.next < H3_SEND_AHEAD && (e.x.skip || st.rx.fin >= 0 && st.rx.read >= st.rx.fin);
}

// The HTTP/3 layer's turn on connection ci, after its datagrams, over its
// ready list: each stream read, then MORE for each response begun with begin
// while its stream has room, and the streams done closed.
fn h3_serve_conn<S, H>(q: H3ServerOf<S>&, ci: i64, cfg: const Config&, fresh: const S&,
                       common: const u8[:], now: i64) {
    let gone = Request { .. };
    h3_rested(h3conns[ci], now);
    var r = 0;
    while r < h3conns[ci].ready.len {
        guard h3conns[ci].live && h3conns[ci].state == H3_OPEN else { return; }
        let k: i64 = h3conns[ci].ready[r];
        r++;
        let st .= h3strms[k];
        if st.conn != ci || !st.readable { continue; }
        // A new request waits, readable, while the connection's queue is
        // full; a turn after its bytes go out takes it. Past its head, what
        // comes meanwhile is its body.
        if st.kind == K_REQUEST && h3conns[ci].queued > H3_QUEUED && (q.ex.len <= k || !q.ex[k].called) {
            if q.ex.len > k && q.ex[k].headers { st.in_body = true; }
            continue;
        }
        st.readable = false;
        if st.kind == K_REQUEST { h3_request_in(q, ci, k, cfg, fresh, common, now, H); }
        else if st.kind != K_CONTROL_OUT { h3_uni_in(ci, k, now); }
    }
    guard h3conns[ci].live && h3conns[ci].state == H3_OPEN else { return; }
    // A stream stays listed while it waits to be read, or would take MORE
    // again: the next turn calls it again, as one with room is called at
    // every turn, while the connection's queue has room too. Those called go
    // behind those that found it full, so that each has its turn.
    r = 0;
    var w = 0;
    var called: i32[..H3_LIVE] = [];
    while r < h3conns[ci].ready.len {
        let k: i64 = h3conns[ci].ready[r];
        r++;
        let st .= h3strms[k];
        if st.conn != ci { continue; }
        st.due = false;
        var more = false;
        if st.kind == K_REQUEST {
            if h3_wants_more(q, k) && h3conns[ci].queued < h3queue {
                more = true;
                let wrote = h3_call(q, ci, k, Event { kind: MORE, req: gone, data: "", whole: false, trailers: "" },
                                    common, H);
                let e2 .= q.ex[k];
                // A MORE that neither sends, ends, nor waits would be called
                // forever.
                if !wrote && !e2.x.stream.moved && e2.x.stream.open && !e2.x.stream.waiting {
                    h3_reset(q, k, H3_INTERNAL_ERROR, H);
                }
            }
            if h3_finished(q, k) && h3_ended(q, ci, k) { continue; }
        }
        let st2 .= h3strms[k];
        if !st2.due && (st2.readable || (st2.kind == K_REQUEST && h3_wants_more(q, k))) {
            st2.due = true;
            if more { called.push(k as i32); }
            else {
                h3conns[ci].ready[w] = k as i32;
                w++;
            }
        }
    }
    // What a call made due besides is past r already, or among those kept.
    while h3conns[ci].ready.len > w { h3conns[ci].ready.pop(); }
    for k in called { h3conns[ci].ready.push(k); }
    let c .= h3conns[ci];
    // GOAWAY, once a handler ended its connection or the worker stops
    // (section 5.2): the streams already opened finish.
    if (c.goaway_owed || h3stopping) && !c.goaway_sent && c.control_out >= 0 {
        c.goaway_sent = true;
        var b: u8[>..] = [];
        qv_put(b, c.bidi_next * 4);
        h3_queue_frame(c.control_out, H3F_GOAWAY, b);
    }
    let c2 .= h3conns[ci];
    if c2.goaway_sent && (h3stopping || c2.goaway_owed) && tx_done_or_empty(c2) && h3_all_spent(c2) {
        h3_close_conn(ci, true, H3_NO_ERROR, 0, now);
    }
}

// Resets, with CLOSED to the handler it owes one, each response whose client
// has held it for write_ms with nothing of it acknowledged, whatever moves
// beside it: moved_at, the connection's, keeps none of them (h2_stalled). At
// most 8 a sweep on each connection. A response is held while
//
// - bytes of it wait for the client's flow control, the stream's or the
//   connection's; or
// - what went of it isn't acknowledged, for as long as the client moves
//   others: one that's silent has H3_IDLE_MS (h3_expire).
//
// One with nothing sent that waits for the congestion window isn't: the
// streams take turns at it (h3_packet_out). Nor is one that owes nothing,
// because its exchange waits or its MORE does (H3_QUEUED, h3queue). A sweep
// that comes late, as after a long call, counts for no more than two.
fn h3_sweep<S, H>(q: H3ServerOf<S>&, cfg: const Config&, now: i64) {
    h3known = false;
    let most: i64 = 2 * H3_SWEEP_MS;
    for ci in h3conns.len {
        let c .= h3conns[ci];
        guard c.live && c.state == H3_OPEN && c.shaken else { continue; }
        let passed = if c.swept_at < 0 { 0 } else { min(now - c.swept_at, most) };
        // An outage before the move that ended it isn't time the client moved.
        let moving = clamp(c.moved_at - c.swept_to, 0, passed);
        c.swept_at = now;
        c.swept_to = c.moved_at;
        var left = 8;
        let order = c.streams;
        for k in order {
            let st .= h3strms[k];
            guard strm_owed(st) else {
                st.stalled = -1;
                continue;
            }
            let t .= st.tx;
            let shut = t.next < t.end && (t.next >= t.max || c.tx_total >= c.tx_max);
            guard shut || t.base < t.next || t.fin_sent else { continue; }
            // The time starts at the sweep that first finds it held: what
            // passed before may have been its wait for the congestion window.
            if st.stalled < 0 {
                st.stalled = 0;
                continue;
            }
            st.stalled += if shut { passed } else { moving };
            if st.stalled >= cfg.write_ms && left > 0 {
                h3_reset(q, k, H3_REQUEST_CANCELLED, H);
                h3_touch(ci);
                left--;
            }
        }
    }
}

// Whether every request of connection c is over. One that waits only for the
// client's word on its stream doesn't hold the connection open.
fn h3_all_spent(c: const H3Conn&) -> bool {
    for k in c.streams { if h3strms[k].kind == K_REQUEST && !h3strms[k].spent { return false; } }
    return true;
}

// Whether connection ci's control stream has nothing left to send.
fn tx_done_or_empty(c: const H3Conn&) -> bool {
    guard c.control_out >= 0 else { return true; }
    let t .= h3strms[c.control_out].tx;
    return t.base >= t.end;
}

// ---- The memory budget ----
//
// Under Config.memory_budget, what HTTP/3 holds counts against the worker's
// share (budget.goose) with the TCP connections blocked on their clients:
// what this module's pools have in memory, in bytes, where TCP counts
// BLOCKED_RESERVE for each, and in bytes what h2 holds for its clients'
// windows. When they come to more than the share, the side
// with more than half of it gives way, and on each side the one whose client
// has gone longest without moving. HTTP/3 keeps h3_part for its long runs, as
// TCP keeps a charge.

// How long without its pace (h3_paced) makes a connection stalled: past a few
// round trips and a PTO or two.
let H3_STALL_MS: i64 = 2000;
// What goose-tls and OpenSSL keep for a QUIC connection, and its places in
// h3by_cid and h3by_odcid: 11 KB, measured on Linux arm64.
let H3_TLS_BYTES: i64 = 12288;
// What a connection holds that makes it one to end, unless all hold less.
let H3_HOLDS: i64 = 65536;
// What the kernel gave the worker's UDP sockets for their buffers.
var h3udp: i64 = 0;

// An eighth of the share: the most that the streams come to, the short runs,
// and what's noted of packets and gaps, each of which keeps its most for good,
// as the connections do, which may come to two; and what the long runs may
// always have.
fn h3_part() -> i64 { blocked_share / 8 }

// Sizes this worker's HTTP/3 for its share, or for none.
fn h3_budget(cfg: const Config&) {
    let under = blocked_share >= 0;
    let part = h3_part();
    let conn = bytes_of([H3Conn { sp: [H3Space { crypto_tx: H3Tx { .. }, crypto_rx: H3Rx { .. }, .. }; 3], .. }]).len;
    h3window_max = if under { clamp(part, H3_HOLDS, H3_MAX_WINDOW) } else { H3_MAX_WINDOW };
    h3queue = if under { clamp(part / 2, H3_HOLDS, H3_QUEUE_MAX) } else { H3_QUEUE_MAX };
    h3max_conns = if under { clamp(2 * part / (conn + H3_TLS_BYTES), 1, cfg.max_conns) } else { cfg.max_conns };
    long_gives(if under { part / 2 } else { -1 });
}

// The size of one of n elements of all together.
fn h3_each(all: i64, n: i64) -> i64 { all / max(n, 1) }

// What a stream takes beside its runs: its transport, and its exchange.
fn h3_strm_bytes<S>(q: const H3ServerOf<S>&) -> i64 {
    return h3_each(bytes_of(h3strms).len, h3strms.len) + h3_each(bytes_of(q.ex).len, q.ex.len);
}

fn h3_note_bytes(sent: i64, refs: i64, apart: i64) -> i64 {
    return sent * h3_each(bytes_of(h3sent).len, h3sent.len) + refs * h3_each(bytes_of(h3refs).len, h3refs.len) +
           apart * h3_each(bytes_of(h3apart).len, h3apart.len);
}

// What HTTP/3 has in memory but for its long runs. What's free in these pools
// stays in memory.
fn h3_fixed<S>(q: const H3ServerOf<S>&) -> i64 {
    return h3udp + h3rx.len + h3q.len + bytes_of(h3seal).len + bytes_of(h3timers).len +
           h3memo_head.len + h3memo_block.len +
           bytes_of(h3conns).len + h3conns.len * H3_TLS_BYTES +
           h3strms.len * h3_strm_bytes(q) + h3_note_bytes(h3sent.len, h3refs.len, h3apart.len) + h3short.len;
}

// Whether one of the kinds that keep their most is past its part.
fn h3_crammed<S>(q: const H3ServerOf<S>&) -> bool {
    let part = h3_part();
    return h3short_live > part || h3strms_live * h3_strm_bytes(q) > part ||
           h3_note_bytes(h3sent_live, h3refs_live, h3apart_live) > part;
}

// Whether HTTP/3's long runs and slack more, with all else it holds and TCP's
// charges, are past the share. A margin comes on top, half a part or the
// pool's length if that's less, for the free room the pool keeps, even while
// none of it is free: ending a connection makes as much room as its runs took.
fn h3_past<S>(q: const H3ServerOf<S>&, slack: i64) -> bool {
    return blocked_held + h3_fixed(q) + h3long_live + min(h3long.len, h3_part() / 2) + slack > blocked_share;
}

// Whether all that is in memory is past the share: where the system takes no
// pages back, the long runs' whole pool, which ending a connection doesn't
// shorten.
fn h3_full<S>(q: const H3ServerOf<S>&) -> bool { blocked_held + h3_fixed(q) + long_held() > blocked_share }

// What connection ci holds.
fn h3_holding<S>(q: const H3ServerOf<S>&, ci: i64) -> i64 {
    let c .= h3conns[ci];
    var sum = c.kept + c.streams.len * h3_strm_bytes(q);
    for s in 3 {
        sum += c.sp[s].crypto_tx.data.cap + c.sp[s].crypto_rx.data.cap + c.sp[s].crypto_rx.apart.cap * 16;
        var sent = 0;
        var refs = 0;
        var k = c.sp[s].head;
        while k >= 0 {
            sent++;
            refs += h3sent[k].refs_n;
            k = h3sent[k].next;
        }
        sum += h3_note_bytes(sent, refs, 0);
    }
    for k in c.streams {
        let st .= h3strms[k];
        sum += st.tx.data.cap + st.rx.data.cap + st.rx.apart.cap * 16;
        if k < q.ex.len { sum += q.ex[k].head.cap; }
    }
    return sum;
}

// Counts what each connection holds, for h3_stillest: the sum, and how many
// they are.
fn h3_holdings<S>(q: const H3ServerOf<S>&) -> i64, i64 {
    var sum: i64 = 0;
    var n = 0;
    for ci in h3conns.len {
        guard h3conns[ci].live else { continue; }
        h3conns[ci].holds = h3_holding(q, ci);
        sum += h3conns[ci].holds;
        n++;
    }
    return sum, n;
}

// The connection that has gone longest without its pace, of those that hold
// enough, or -1. The only one that does stays, however much that is, as a
// lone TCP charge does: it may be one large response. With lone, it's given too.
fn h3_stillest(enough: i64, lone: bool) -> i64 {
    var found: i64 = -1;
    var n = 0;
    for ci in h3conns.len {
        let c .= h3conns[ci];
        guard c.live && c.holds >= enough else { continue; }
        n++;
        if found < 0 || c.paced_at < h3conns[found].paced_at { found = ci; }
    }
    return if n > 1 || lone { found } else { -1 };
}

// The first Connection IDs of the connections ended for the budget or a new
// client: an Initial of one's that comes late would open another
// (h3_datagram).
var h3shed:    u64[64] = [0; 64];
var h3shed_at: i64     = 0;

// Ends connection ci to free what it holds at once: told so, with code, it
// answers nothing after, where a close would keep it for three PTOs.
fn h3_shed<S, H>(q: H3ServerOf<S>&, ci: i64, now: i64, code: i64 = H3_EXCESSIVE_LOAD) {
    let shaken = h3conns[ci].shaken;
    h3_close_conn(ci, shaken, if shaken { code } else { QE_CONNECTION_REFUSED }, 0, now);
    h3_flush(ci, now);
    h3shed[h3shed_at] = h3conns[ci].odcid_key;
    h3shed_at = (h3shed_at + 1) % h3shed.len;
    h3_kill(q, ci, H);
}

fn h3_was_shed(dcid: const u8[:]) -> bool { contains(h3shed, h3_odcid_key(dcid)) }

// Ends the connection quiet longest, which h3_room just found, for a new
// client whose address is proven, as give_way does over TCP.
fn h3_give_way<S, H>(q: H3ServerOf<S>&, now: i64) { h3_shed(q, h3spare[h3spare.len - 1].i, now, H3_NO_ERROR, H); }

// When h3_make_room last counted and found none to end, and the bytes of the
// runs in use then.
var h3stuck_at:   i64 = -1;
var h3stuck_live: i64 = 0;

// Whether h3_make_room has anything to do.
fn h3_over<C, S>(p: H3Pair<C, S>&) -> bool {
    return blocked_share >= 0 && (h3_past(p.h, 0) || h3_crammed(p.h) || h3_full(p.h));
}

// Ends connections until what HTTP/3 holds and TCP's charges fit the share,
// or until a TCP connection is to go instead, which is true. tcp_at is when
// the TCP connection that would last moved, or -1 for none. The side with more
// than half the share gives way, but a stalled connection goes before one that
// moves on either. TCP keeps BLOCKED_RESERVE, one blocked socket's charge,
// however many connections it's for: a lone h2 connection that holds more may
// go. Once a stalled one goes, more do, to leave a sixteenth
// free, so that a flood isn't counted again for each packet. With marked, the
// TCP connection is one the handler marked (trust), as they all are then, and
// goes only once HTTP/3 has none to end.
fn h3_make_room<S, H>(q: H3ServerOf<S>&, tcp_at: i64, now: i64, marked: bool = false) -> bool {
    guard blocked_share >= 0 else { return false; }
    let slack = blocked_share / 16;
    let tcp = tcp_at >= 0 && blocked_held > BLOCKED_RESERVE;
    let ours = 2 * blocked_held < blocked_share;
    guard h3_past(q, 0) || h3_crammed(q) else { return tcp && !ours && !marked && h3_full(q); }
    // Counted a moment ago, with none to end.
    if tcp_at < 0 && h3stuck_at == now && h3long_live + h3short_live < h3stuck_live + slack / 2 { return false; }
    // What the connections hold together, and how many they are: counted once,
    // and less each one that's ended.
    var sum: i64 = 0;
    var n:   i64 = -1;
    loop {
        let crammed = h3_crammed(q);
        let past = h3_past(q, 0);
        var ci: i64 = -1;
        if crammed || marked || h3long_live > h3_part() {
            if n < 0 { sum, n = h3_holdings(q); }
            // One to end holds H3_HOLDS, or the mean where that's less.
            ci = h3_stillest(min(H3_HOLDS, sum / max(n, 1)), marked);
        }
        let still = ci >= 0 && now - h3conns[ci].paced_at >= H3_STALL_MS;
        // A TCP connection may be the one to go, which the loop knows, unless
        // HTTP/3 alone is past the share.
        if past && !crammed && tcp_at < 0 && blocked_held > BLOCKED_RESERVE && !(ours && still) &&
           !h3_past(q, -blocked_held) { return false; }
        if past && !crammed && tcp {
            let tcp_still = now - tcp_at >= H3_STALL_MS;
            if ci < 0 { return !ours; }
            if !marked && (if ours { tcp_still && !still } else { tcp_still || !still }) { return true; }
        }
        if ci < 0 {
            h3stuck_at = now;
            h3stuck_live = h3long_live + h3short_live;
            return false;
        }
        guard past || crammed || still && h3_past(q, slack) else { return false; }
        sum -= h3conns[ci].holds;
        n--;
        h3_shed(q, ci, now, H);
    }
}

fn h3_make_room<C, S, H>(p: H3Pair<C, S>&, tcp_at: i64, now: i64, marked: bool = false) -> bool { h3_make_room(p.h, tcp_at, now, marked, H) }

// ---- The loops' side ----

// The TLS of a loop's TCP listeners and the HTTP/3 of its UDP ones, which
// the loop takes in place of a TlsServer.
struct H3Pair<C, S> { t: TlsServerOf<C>&, h: H3ServerOf<S>& }

// serve_epoll(cfg, fresh, t), with the listeners with h3 serving it with q.
fn serve_epoll<S, C, H>(cfg: Config, fresh: S, t: TlsServerOf<C>&, q: H3ServerOf<S>&) -> Error {
    var p = H3Pair<C, S> { t: t, h: q };
    return epoll_loop(cfg, fresh, p, H);
}

// serve_epoll(cfg, t), with the listeners with h3 serving it with q.
fn serve_epoll<H>(cfg: Config, t: TlsServer&, q: H3Server&) -> Error {
    var p = H3Pair<OneContext, bool> { t: t, h: q };
    guard !cfg.head_first else { return Error { call: "head_first", code: EINVAL }; }
    return epoll_loop(cfg, false, p) { ev, st, out => whole(ev, out, H); };
}

// serve(cfg, fresh, t), with the listeners with h3 serving it with q. On
// io_uring and its emulation; IOCP has no socket readiness (net_arm), and
// fails with ENOSYS on an h3 listener.
fn serve<S, C, H>(cfg: Config, fresh: S, t: TlsServerOf<C>&, q: H3ServerOf<S>&) -> Error {
    var p = H3Pair<C, S> { t: t, h: q };
    return ring_loop(cfg, fresh, p, H);
}

fn serve<H>(cfg: Config, t: TlsServer&, q: H3Server&) -> Error {
    var p = H3Pair<OneContext, bool> { t: t, h: q };
    guard !cfg.head_first else { return Error { call: "head_first", code: EINVAL }; }
    return ring_loop(cfg, false, p) { ev, st, out => whole(ev, out, H); };
}

// The TCP listeners' TLS, as http.tls serves it.
fn tls_serves<C, S>(p: H3Pair<C, S>&) -> bool { tls_serves(p.t) }
fn tls_open<C, S>(p: H3Pair<C, S>&) -> i32 { tls_open(p.t) }
fn tls_ready<C, S>(p: H3Pair<C, S>&, k: i32) -> bool { tls_ready(p.t, k) }
fn tls_quiet<C, S>(p: H3Pair<C, S>&, k: i32) -> bool { tls_quiet(p.t, k) }
fn tls_h2<C, S>(p: H3Pair<C, S>&, k: i32) -> bool { tls_h2(p.t, k) }
fn tls_recv<C, S>(p: H3Pair<C, S>&, k: i32, fd: i32, buf: u8[:]) -> i64, bool {
    let n, empty = tls_recv(p.t, k, fd, buf);
    return n, empty;
}
fn tls_take<C, S>(p: H3Pair<C, S>&, k: i32, bytes: const u8[:], out: u8[>..]&) -> bool { tls_take(p.t, k, bytes, out) }
fn tls_seal<C, S>(p: H3Pair<C, S>&, k: i32, w: u8[>..]&, from: i64, last: bool) -> bool { tls_seal(p.t, k, w, from, last) }
fn tls_seal_to<C, S>(p: H3Pair<C, S>&, k: i32, data: const u8[:], out: u8[>..]&, last: bool) -> bool {
    tls_seal_to(p.t, k, data, out, last)
}
fn tls_close<C, S>(p: H3Pair<C, S>&, k: i32, fd: i32, clean: bool) { tls_close(p.t, k, fd, clean); }

fn h3_serves<C, S>(p: H3Pair<C, S>&) -> bool { true }

// Opens listener k's UDP socket, or takes the one open_listeners opened, and
// watches it. The first opens the worker's QUIC.
fn h3_listen<C, S>(p: H3Pair<C, S>&, cfg: const Config&, k: i64) -> Error {
    if h3fds.len == 0 {
        h3rng = rng { random_seed() };
        h3odcid_k = [random_seed(), random_seed()];
        guard random_bytes(h3token_key) else { return Error { call: "random", code: EINVAL }; }
        h3unproven = 0;
        h3_budget(cfg);
        h3stopping = false;
    }
    while h3fds.len <= k { h3fds.push(-1); }
    var addr: u8[>..] = [];
    let flags, ok = listen_address(cfg, true, addr);
    guard ok else { return Error { call: "address", code: EINVAL }; }
    let port = listener_port(cfg, k);
    let fd = net_udp_open(addr, port, flags);
    guard fd >= 0 else { return Error { call: "udp", code: -fd, port: port }; }
    if blocked_share >= 0 { h3udp += net_udp_buffers(fd, clamp(blocked_share / 32, H3_HOLDS, 4 << 20) as i32); }
    h3fds[k] = fd;
    let r = net_arm(fd, EPOLLIN, h3_key(k));
    guard r == 0 else {
        net_close(fd);
        h3fds[k] = -1;
        return Error { call: "h3", code: -r };
    }
    return Error { call: "", code: 0 };
}

// The listener whose UDP socket key is armed for, or -1.
fn h3_listener<C, S>(p: H3Pair<C, S>&, key: u64) -> i64 {
    guard key <= H3_KEY_BASE && key > H3_KEY_BASE - (MAX_LISTENERS + 1) as u64 else { return -1; }
    let k = (H3_KEY_BASE - key) as i64;
    return if k < h3fds.len && h3fds[k] >= 0 { k } else { -1 };
}

// Every connection touched since the last pass: the HTTP/3 layer's turn,
// then what each has to send, and its timer.
fn h3_pass<S, H>(q: H3ServerOf<S>&, cfg: const Config&, fresh: const S&, common: const u8[:], now: i64) {
    var i = 0;
    while i < h3touched_n {
        let ci: i64 = h3touched[i];
        i++;
        guard h3conns[ci].live else { continue; }
        if h3conns[ci].dead {
            h3_kill(q, ci, H);
            continue;
        }
        h3_serve_conn(q, ci, cfg, fresh, common, now, H);
        if h3conns[ci].live { h3_flush(ci, now); }
        // Closing or draining, it answers nothing more: its exchanges hear so
        // now, rather than as it's freed, three PTOs on.
        if h3conns[ci].live && h3conns[ci].state != H3_OPEN { h3_drop_streams(q, ci, H); }
        h3_make_room(q, -1, now, H);
    }
    for j in h3touched_n {
        let ci: i64 = h3touched[j];
        if h3conns[ci].live {
            h3conns[ci].touched = false;
            h3_arm(ci, now);
        }
    }
    h3touched_n = 0;
    h3_send_now();
}

// Listener k's socket is readable: its datagrams, a batch at a time, up to
// eight batches before the loop's other work; then its watch again, which
// fires at once if more wait.
fn h3_ready<C, S, H>(p: H3Pair<C, S>&, k: i64, cfg: const Config&, fresh: const S&, common: const u8[:], now: i64) {
    let fd = h3fds[k];
    guard fd >= 0 else { return; }
    if h3rx.len == 0 { push_n(h3rx, 0, H3_BATCH * H3_SLOT); }
    var vn: u8[>..] = [];
    for round in 8 {
        let n = net_udp_recv(fd, h3rx, H3_SLOT, h3rx_sizes, h3rx_peers);
        if n == -EINTR { continue; }
        guard n > 0 else { break; }
        for i in n {
            let size: i64 = h3rx_sizes[i];
            if size > 0 { h3_datagram(vn, p.t, p.h, k, h3rx[i * H3_SLOT..i * H3_SLOT + size], h3rx_peers[i], now, H); }
        }
        h3_pass(p.h, cfg, fresh, common, now, H);
        if n < H3_BATCH { break; }
    }
    net_arm(fd, EPOLLIN, h3_key(k));
}

// Milliseconds until the worker's QUIC needs the loop again, up to limit: at
// once while datagrams wait to be sent, or a connection its turn, as after
// h3_stop.
fn h3_wait<C, S>(p: H3Pair<C, S>&, now: i64, limit: i32) -> i32 {
    if h3tx_count > 0 || h3touched_n > 0 { return 0; }
    while h3timers_n > 0 {
        let t = h3timers[0];
        if h3_timer_stands(t) { return min(max(t.at - now, 0), limit as i64) as i32; }
        h3_timer_pop();
    }
    return limit;
}

// The timers due, and the datagrams still to send.
fn h3_tick<C, S, H>(p: H3Pair<C, S>&, cfg: const Config&, fresh: const S&, common: const u8[:], now: i64) {
    while h3timers_n > 0 && h3timers[0].at <= now {
        let t = h3_timer_pop();
        let ci: i64 = t.conn;
        let c .= h3conns[ci];
        guard c.live && c.gen == t.gen && c.timer_at == t.at else { continue; }
        c.timer_at = 0;
        h3_expire(ci, now);
        if h3conns[ci].live { h3_touch(ci); }
    }
    if now >= h3sweep_at {
        h3sweep_at = now + H3_SWEEP_MS;
        h3_sweep(p.h, cfg, now, H);
    }
    if h3touched_n > 0 { h3_pass(p.h, cfg, fresh, common, now, H); }
    h3_send_now();
}

// The request stream whose exchange key is, or -1 for a key of HTTP/1.1's or
// h2's.
fn h3_key_index(key: u64) -> i64 { max(later_slot(key) - h3_first, -1) }

// A message to key: false when it isn't an HTTP/3 exchange's. One that
// waits for it gets its WAKE or REPLY, and what it answers goes out in this
// pass (h3_tick); its timer stays booked through the call, for wait_on.
fn h3_delivered<C, S, H>(p: H3Pair<C, S>&, key: u64, tag: i32, bytes: const u8[:], common: const u8[:], now: i64) -> bool {
    let k = h3_key_index(key);
    guard k >= 0 else { return false; }
    guard k < p.h.ex.len && h3_serving(k) else { return true; }
    let s .= p.h.ex[k].x.stream;
    let kind = mail_kind(s, key);
    guard kind != NO_EVENT else { return true; }
    s.waiting = false;
    let none = Request { .. };
    h3_resume(p.h, k, Event { kind: kind, req: none, data: bytes, whole: false, trailers: "", tag: tag }, common, now, H);
    return true;
}

// The exchange of key, which waited, is owed TIMEOUT, unless a WAKE ended its
// wait first: false when it isn't an HTTP/3 exchange's.
fn h3_timed_out<C, S, H>(p: H3Pair<C, S>&, key: u64, common: const u8[:], now: i64) -> bool {
    let k = h3_key_index(key);
    guard k >= 0 else { return false; }
    guard k < p.h.ex.len && p.h.ex[k].x.stream.later.key == key else { return true; }
    let s .= p.h.ex[k].x.stream;
    s.timer = Handle { .. };
    guard s.waiting && h3_serving(k) else { return true; }
    s.waiting = false;
    retire(s);
    let none = Request { .. };
    h3_resume(p.h, k, Event { kind: TIMEOUT, req: none, data: "", whole: false, trailers: "" }, common, now, H);
    return true;
}

// Whether stream k's connection still answers.
fn h3_serving(k: i64) -> bool {
    let ci = h3strms[k].conn;
    return ci >= 0 && h3conns[ci].live && h3conns[ci].state == H3_OPEN;
}

// The worker stops: each connection is sent GOAWAY, and closes once its
// requests are done; those not yet past their handshake close now.
fn h3_stop<C, S>(p: H3Pair<C, S>&, now: i64) {
    h3stopping = true;
    for ci in h3conns.len {
        let c .= h3conns[ci];
        guard c.live else { continue; }
        if !c.shaken { h3_close_conn(ci, false, QE_NO_ERROR, 0, now); }
        h3_touch(ci);
    }
}

fn h3_count<C, S>(p: H3Pair<C, S>&) -> i64 { h3open }

// Closes connection ci's streams, after CLOSED to each exchange owed a call.
fn h3_drop_streams<S, H>(q: H3ServerOf<S>&, ci: i64) {
    let open = h3conns[ci].streams;
    for k in open {
        if h3strms[k].kind == K_REQUEST && q.ex.len > k { h3_abandon(q, k, 0, H); }
        strm_close(ci, k);
    }
}

// Frees connection ci, after CLOSED to each exchange owed a call.
fn h3_kill<S, H>(q: H3ServerOf<S>&, ci: i64) {
    h3_drop_streams(q, ci, H);
    h3_free(ci);
}

// The loop returns: every connection goes, told so as far as the socket takes
// it, and the sockets close.
fn h3_end<C, S, H>(p: H3Pair<C, S>&) {
    let now = net_clock_ms();
    for ci in h3conns.len {
        guard h3conns[ci].live else { continue; }
        h3_close_conn(ci, h3conns[ci].shaken, if h3conns[ci].shaken { H3_NO_ERROR } else { QE_NO_ERROR }, 0, now);
        h3_flush(ci, now);
        h3_kill(p.h, ci, H);
    }
    h3_send_now();
    for fd in h3fds {
        if fd >= 0 {
            // io_uring's poll would hold the port past the ring's end, for a
            // moment in which a successor's open_listeners finds it taken.
            net_unarm(fd);
            net_close(fd);
        }
    }
    // The next serve on this thread sets HTTP/3 up again (h3_listen).
    h3fds.clear();
    h3sweep_at = 0;
    h3spare.clear();
    h3known = false;
    h3udp = 0;
    h3q_len = 0;
    h3tx_count = 0;
    h3timers_n = 0;
    h3touched_n = 0;
}
