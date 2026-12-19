// HPACK, HTTP/2's header compression (RFC 7541), on bytes alone: integers and
// strings, the static table, a dynamic table with its size updates, Huffman
// decoding and encoding, and a whole field block decoded or a field encoded.
// Nothing here makes a system call or needs another of the package's files. A
// program that imports it declares nothing more than http:
//
//   import http from "github.com/kaitk/goose-http@<tag>";
//   import http.hpack;
//
// One HpackTable per direction of a connection: the decoder's, which the
// peer's encoder fills, and the encoder's, which this side's fills. A table
// that took entries holds a run of its thread's hpack_runs, which
// hpack_free gives back. A copy of a table shares its run, so a table has one
// owner: it is used on the thread that made it, passed by reference, and
// freed before its owner is replaced or dropped. The names and values that
// hpack_entry returns and hpack_decode's block takes may point into the run,
// and hold only until the table next changes.
//
//   var scratch: u8[>..] = [];
//   let ok = http::hpack_decode(dec, fb, scratch) { name, value => ... };
//   http::hpack_begin(enc, out);
//   http::hpack_encode(enc, out, ":status", "200");
//   http::hpack_free(dec);
namespace http;

import std;

// The most a table holds (§4.1): SETTINGS_HEADER_TABLE_SIZE's initial value,
// and the most this side advertises or takes from a peer.
let HPACK_TABLE_SIZE = 4096;
// What each entry adds to its name and value (§4.1), and so the most entries
// a table of HPACK_TABLE_SIZE holds.
let HPACK_ENTRY_OVERHEAD = 32;
let HPACK_MAX_ENTRIES = 128;
// The most the entries' bytes take: twice what they hold, so that the live
// ones move to the front at most once per as many bytes added.
let HPACK_TABLE_BYTES = 8192;
// A table's first run: room for 8 entries and 256 bytes of names and values,
// which a client's request fields and a server's response fields take.
let HPACK_FIRST_ENTRIES = 8;
let HPACK_FIRST_BYTES = 256;
// An entry in a run: where its name starts in the bytes, and the name's and
// the value's lengths, each a u16, low byte first.
let HPACK_ENTRY_SIZE = 6;
let HPACK_STATIC_COUNT = 61;
// The largest integer a block may carry (§5.1 sets none). A length or an
// index beyond it can't fit in a frame anyway.
let HPACK_MAX_INT = 0x7fffffff;

// How hpack_encode writes a field that isn't in a table whole (§6.2):
// with incremental indexing, so that a later block can name it by index;
// without; or never indexed, which an intermediary must keep, for values such
// as cookies and credentials.
let HPACK_INDEX = 0;
let HPACK_NO_INDEX = 1;
let HPACK_NEVER_INDEX = 2;

// A dynamic table (§2.3.2, §4), in run: a ring of ents entries, the oldest
// at first, then bytes bytes of their names and values in the order they
// were added, the oldest at start. The run grows by doubling as the entries
// need, so a table pays for what it holds.
struct HpackTable {
    // The table's maximum size (§4.2), which a size update sets, and the most
    // an update may set: SETTINGS_HEADER_TABLE_SIZE, this side's for a
    // decoder, the peer's for an encoder.
    max:   i64 = HPACK_TABLE_SIZE,
    limit: i64 = HPACK_TABLE_SIZE,
    size:  i64 = 0,
    // An encoder's max changed since its last block, so hpack_begin writes a
    // size update; low is the smallest it went to in between (§4.2).
    update: bool = false,
    low:    i64  = HPACK_TABLE_SIZE,
    // Counts the changes to the entries, to max, and to the size updates
    // owed: while it holds, the same fields code to the same bytes, so a
    // block that left it as it was may be reused.
    changes: i64 = 0,
    first:   i64 = 0,
    count:   i64 = 0,
    start:   i64 = 0,
    end:     i64 = 0,
    ents:    i64 = 0,
    bytes:   i64 = 0,
    run:     u8[:],
}

// The runs of this thread's tables.
reusable[] var hpack_runs: u8[>..] = [];

struct HpackStatic { name: const u8[:], value: const u8[:] }

// The static table (Appendix A), from index 1.
let HPACK_STATIC: HpackStatic[HPACK_STATIC_COUNT] = [
    HpackStatic { ":authority", "" },
    HpackStatic { ":method", "GET" },
    HpackStatic { ":method", "POST" },
    HpackStatic { ":path", "/" },
    HpackStatic { ":path", "/index.html" },
    HpackStatic { ":scheme", "http" },
    HpackStatic { ":scheme", "https" },
    HpackStatic { ":status", "200" },
    HpackStatic { ":status", "204" },
    HpackStatic { ":status", "206" },
    HpackStatic { ":status", "304" },
    HpackStatic { ":status", "400" },
    HpackStatic { ":status", "404" },
    HpackStatic { ":status", "500" },
    HpackStatic { "accept-charset", "" },
    HpackStatic { "accept-encoding", "gzip, deflate" },
    HpackStatic { "accept-language", "" },
    HpackStatic { "accept-ranges", "" },
    HpackStatic { "accept", "" },
    HpackStatic { "access-control-allow-origin", "" },
    HpackStatic { "age", "" },
    HpackStatic { "allow", "" },
    HpackStatic { "authorization", "" },
    HpackStatic { "cache-control", "" },
    HpackStatic { "content-disposition", "" },
    HpackStatic { "content-encoding", "" },
    HpackStatic { "content-language", "" },
    HpackStatic { "content-length", "" },
    HpackStatic { "content-location", "" },
    HpackStatic { "content-range", "" },
    HpackStatic { "content-type", "" },
    HpackStatic { "cookie", "" },
    HpackStatic { "date", "" },
    HpackStatic { "etag", "" },
    HpackStatic { "expect", "" },
    HpackStatic { "expires", "" },
    HpackStatic { "from", "" },
    HpackStatic { "host", "" },
    HpackStatic { "if-match", "" },
    HpackStatic { "if-modified-since", "" },
    HpackStatic { "if-none-match", "" },
    HpackStatic { "if-range", "" },
    HpackStatic { "if-unmodified-since", "" },
    HpackStatic { "last-modified", "" },
    HpackStatic { "link", "" },
    HpackStatic { "location", "" },
    HpackStatic { "max-forwards", "" },
    HpackStatic { "proxy-authenticate", "" },
    HpackStatic { "proxy-authorization", "" },
    HpackStatic { "range", "" },
    HpackStatic { "referer", "" },
    HpackStatic { "refresh", "" },
    HpackStatic { "retry-after", "" },
    HpackStatic { "server", "" },
    HpackStatic { "set-cookie", "" },
    HpackStatic { "strict-transport-security", "" },
    HpackStatic { "transfer-encoding", "" },
    HpackStatic { "user-agent", "" },
    HpackStatic { "vary", "" },
    HpackStatic { "via", "" },
    HpackStatic { "www-authenticate", "" },
];

// A table for a decoder that advertised SETTINGS_HEADER_TABLE_SIZE limit, or
// an encoder whose peer did, up to HPACK_TABLE_SIZE.
fn hpack_table(limit: i64 = HPACK_TABLE_SIZE) -> HpackTable {
    let l = clamp(limit, 0, HPACK_TABLE_SIZE);
    return HpackTable { max: l, limit: l, .. };
}

// The name and value of dynamic entry i, from 1, the newest (§2.3.3). They
// point into t, and stay only until t next changes.
fn hpack_entry(t: const HpackTable&, i: i64) -> const u8[:], const u8[:] {
    let e = (t.first + t.count - i) % t.ents * HPACK_ENTRY_SIZE;
    let at = t.ents * HPACK_ENTRY_SIZE + hpack_u16(t.run, e);
    let mid = at + hpack_u16(t.run, e + 2);
    return t.run[at..mid], t.run[mid..mid + hpack_u16(t.run, e + 4)];
}

inline fn hpack_u16(run: const u8[:], at: i64) -> i64 {
    return run[at] | ((run[at + 1] as i64) << 8);
}

inline fn hpack_set_u16(run: u8[:], at: i64, v: i64) {
    run[at] = (v & 0xff) as! u8;
    run[at + 1] = (v >> 8) as! u8;
}

// Drops the oldest entry.
fn hpack_evict(t: HpackTable&) {
    let e = t.first * HPACK_ENTRY_SIZE;
    t.size -= HPACK_ENTRY_OVERHEAD + hpack_u16(t.run, e + 2) + hpack_u16(t.run, e + 4);
    t.first = (t.first + 1) % t.ents;
    t.count--;
    if t.count == 0 {
        t.start = 0;
        t.end = 0;
    } else {
        t.start = hpack_u16(t.run, t.first * HPACK_ENTRY_SIZE);
    }
}

// Gives t's run back to hpack_runs, which empties t, as its connection ends.
fn hpack_free(t: HpackTable&) {
    if t.run.len > 0 { hpack_runs.free_slice(t.run); }
    t.run = t.run[..0];
    t.changes++;
    t.ents = 0;
    t.bytes = 0;
    t.first = 0;
    t.count = 0;
    t.size = 0;
    t.start = 0;
    t.end = 0;
}

// Sets the table's maximum size, evicting the oldest entries that no longer
// fit (§4.3).
fn hpack_resize(t: HpackTable&, max: i64) {
    t.changes++;
    t.max = max;
    while t.size > t.max { hpack_evict(t); }
}

// Adds name and value as the newest entry, evicting what it needs room from
// (§4.4). An entry larger than the table empties it and isn't added. The
// name may be one of t's own entries' (named), which the eviction or the move
// to the front can overwrite, so it's copied first then.
fn hpack_add(t: HpackTable&, name: const u8[:], value: const u8[:], named: bool) {
    if named {
        var held: u8[..HPACK_TABLE_SIZE] = [];
        held.append(name);
        hpack_put(t, held, value);
    } else {
        hpack_put(t, name, value);
    }
}

fn hpack_put(t: HpackTable&, name: const u8[:], value: const u8[:]) {
    t.changes++;
    let need = HPACK_ENTRY_OVERHEAD + name.len + value.len;
    if need > t.max {
        while t.count > 0 { hpack_evict(t); }
        return;
    }
    while t.size + need > t.max { hpack_evict(t); }
    let bytes = name.len + value.len;
    if t.count == t.ents || t.end + bytes > t.bytes { hpack_room(t, bytes); }
    let at = t.end;
    let d = t.ents * HPACK_ENTRY_SIZE + at;
    t.run[d..d + name.len].move_from(name);
    t.run[d + name.len..d + bytes].move_from(value);
    t.end = at + bytes;
    let e = (t.first + t.count) % t.ents * HPACK_ENTRY_SIZE;
    hpack_set_u16(t.run, e, at);
    hpack_set_u16(t.run, e + 2, name.len);
    hpack_set_u16(t.run, e + 4, value.len);
    t.count++;
    t.size += need;
}

// Makes room for one more entry of bytes: moves the live entries' bytes to
// the front where that leaves them half the bytes or less, so they move at
// most once per as many bytes added; else, or where the entries are full,
// moves them to a run of hpack_runs with twice the bytes or entries.
fn hpack_room(t: HpackTable&, bytes: i64) {
    let live = t.end - t.start;
    var nb = t.bytes;
    if t.end + bytes > nb && 2 * (live + bytes) > nb {
        nb = clamp(max(2 * nb, 2 * (live + bytes)), HPACK_FIRST_BYTES, HPACK_TABLE_BYTES);
    }
    let ne = if t.count == t.ents { clamp(2 * t.ents, HPACK_FIRST_ENTRIES, HPACK_MAX_ENTRIES) } else { t.ents };
    let d = t.ents * HPACK_ENTRY_SIZE;
    if nb == t.bytes && ne == t.ents {
        t.run[d..d + live].move_from(t.run[d + t.start..d + t.end]);
        for k in t.count {
            let e = (t.first + k) % t.ents * HPACK_ENTRY_SIZE;
            hpack_set_u16(t.run, e, hpack_u16(t.run, e) - t.start);
        }
    } else {
        // The new run is taken before the old one goes back, which it could
        // otherwise overlap.
        var run = hpack_runs.alloc_slice(ne * HPACK_ENTRY_SIZE + nb);
        let nd = ne * HPACK_ENTRY_SIZE;
        run[nd..nd + live].move_from(t.run[d + t.start..d + t.end]);
        for k in t.count {
            let e = (t.first + k) % t.ents * HPACK_ENTRY_SIZE;
            let f = k * HPACK_ENTRY_SIZE;
            hpack_set_u16(run, f, hpack_u16(t.run, e) - t.start);
            run[f + 2..f + HPACK_ENTRY_SIZE].move_from(t.run[e + 2..e + HPACK_ENTRY_SIZE]);
        }
        if t.run.len > 0 { hpack_runs.free_slice(t.run); }
        t.run = run;
        t.ents = ne;
        t.bytes = nb;
        t.first = 0;
    }
    t.start = 0;
    t.end = live;
}

// Appends value as an integer with an n-bit prefix (§5.1), the bits above
// the prefix in the first byte taken from flags.
fn hpack_int(out: u8[>..]&, flags: u8, n: i64, value: i64) {
    let cap = (1 << n) - 1;
    if value < cap {
        out.push(flags | value as! u8);
        return;
    }
    out.push(flags | cap as! u8);
    var v = value - cap;
    while v >= 128 {
        out.push((v % 128 + 128) as! u8);
        v = v / 128;
    }
    out.push(v as! u8);
}

// The integer with an n-bit prefix at buf[pos], and the position after it;
// -1 for the position where it's truncated or exceeds HPACK_MAX_INT.
fn hpack_read_int(buf: const u8[:], pos: i64, n: i64) -> i64, i64 {
    guard pos < buf.len else { return 0, -1; }
    let cap = (1 << n) - 1;
    var v: i64 = buf[pos] & cap;
    var p = pos + 1;
    if v < cap { return v, p; }
    var shift = 0;
    loop {
        guard p < buf.len && shift <= 28 else { return 0, -1; }
        let b = buf[p];
        p++;
        v += ((b & 0x7f) as i64) << shift;
        guard v <= HPACK_MAX_INT else { return 0, -1; }
        if b < 128 { return v, p; }
        shift += 7;
    }
}

// The length of s Huffman-coded (§5.2), in bytes.
fn hpack_huffman_len(s: const u8[:]) -> i64 {
    var bits = 0;
    for c in s { bits += HPACK_HUFF_LENS[c]; }
    return (bits + 7) / 8;
}

// Appends s Huffman-coded, padded with the most significant bits of EOS.
fn hpack_huffman(out: u8[>..]&, s: const u8[:]) {
    var acc: u64 = 0;
    var bits = 0;
    for c in s {
        let len = HPACK_HUFF_LENS[c];
        acc = (acc << len) | HPACK_HUFF_CODES[c];
        bits += len;
        while bits >= 8 {
            bits -= 8;
            out.push((acc >> bits) as! u8);
        }
    }
    if bits > 0 {
        out.push(((acc << (8 - bits)) | (0xff >> bits)) as! u8);
    }
}

// Huffman decoding goes four bits at a time through a table built from the
// code (after nghttp2's): a state is a node of the code's tree, and each of
// its 16 steps says where four more bits lead, and the symbol they finish, if
// any. No code is shorter than 5 bits, so a step finishes at most one.
struct HpackStep { next: u8, sym: u8, flags: u8 }

// The step finishes sym; ends where the input may end, at the root or within
// at most 7 bits of EOS's leading ones (§5.2); or reaches EOS, an error.
let HPACK_EMIT:   u8 = 1;
let HPACK_ACCEPT: u8 = 2;
let HPACK_FAIL:   u8 = 4;

fn hpack_huffman_steps() -> HpackStep[4096] {
    // The tree: node k's children at kids[2k] and kids[2k + 1], a node's
    // index, or -1 - sym for a leaf. 257 leaves make 256 nodes.
    var kids = [0; 512];
    var accept = [false; 256];
    var nodes = 1;
    accept[0] = true;
    for sym in 257 {
        let len:  i64 = HPACK_HUFF_LENS[sym];
        let code: i64 = HPACK_HUFF_CODES[sym];
        var node = 0;
        var ones = true;
        for d in len {
            let bit = (code >> (len - 1 - d)) & 1;
            ones = ones && bit == 1;
            let slot = node * 2 + bit;
            if d == len - 1 {
                kids[slot] = -1 - sym;
            } else {
                if kids[slot] == 0 {
                    kids[slot] = nodes;
                    accept[nodes] = ones && d < 7;
                    nodes++;
                }
                node = kids[slot];
            }
        }
    }
    assert(nodes == 256);
    var steps: HpackStep[4096] = [HpackStep { 0, 0, 0 }; 4096];
    for state in 256 {
        for nib in 16 {
            var node = state;
            var step = HpackStep { 0, 0, 0 };
            for b in 4 {
                let k = kids[node * 2 + ((nib >> (3 - b)) & 1)];
                if k >= 0 {
                    node = k;
                } else if k == -257 {
                    step.flags |= HPACK_FAIL;
                    node = 0;
                } else {
                    step.flags |= HPACK_EMIT;
                    step.sym = (-1 - k) as u8;
                    node = 0;
                }
            }
            step.next = node as u8;
            if accept[node] { step.flags |= HPACK_ACCEPT; }
            steps[state * 16 + nib] = step;
        }
    }
    return steps;
}

// Appends the Huffman-coded s decoded; false where it holds EOS or ends
// other than in at most 7 bits of padding.
fn hpack_unhuffman(out: u8[>..]&, s: const u8[:]) -> bool {
    if hpack_steps.len == 0 { hpack_steps.append(hpack_huffman_steps()); }
    var state = 0;
    var flags = HPACK_ACCEPT;
    for c in s {
        let hi = hpack_steps[state * 16 + (c >> 4)];
        if hi.flags & HPACK_EMIT != 0 { out.push(hi.sym); }
        let lo = hpack_steps[(hi.next as i64) * 16 + (c & 15)];
        if lo.flags & HPACK_EMIT != 0 { out.push(lo.sym); }
        guard (hi.flags | lo.flags) & HPACK_FAIL == 0 else { return false; }
        state = lo.next;
        flags = lo.flags;
    }
    return flags & HPACK_ACCEPT != 0;
}

// Appends s as a string literal (§5.2), Huffman-coded unless that's longer,
// as RFC 7541's examples are.
fn hpack_string(out: u8[>..]&, s: const u8[:]) {
    let h = hpack_huffman_len(s);
    if h <= s.len {
        hpack_int(out, 0x80, 7, h);
        hpack_huffman(out, s);
    } else {
        hpack_int(out, 0, 7, s.len);
        out.append(s);
    }
}

// Decodes a field block (RFC 9113 §4.3), the fragments of a HEADERS frame
// and its CONTINUATIONs joined, through t, calling F(name, value) for each
// field in order. Names and values point into fb, t, the static table, or
// scratch, which takes the Huffman-coded strings, and stay only until the call
// returns. Returns false for a COMPRESSION_ERROR, after which t is no longer
// in step with the peer's encoder, so the connection must end.
fn hpack_decode<F>(t: HpackTable&, fb: const u8[:], scratch: u8[>..]&) -> bool {
    var pos = 0;
    var fields = false;

    // The string literal at pos, or false.
    fn string() -> const u8[:], bool {
        guard pos < fb.len else { return "", false; }
        let huff = fb[pos] >= 0x80;
        let len, p = hpack_read_int(fb, pos, 7);
        guard p >= 0 && len <= fb.len - p else { return "", false; }
        pos = p + len;
        let raw = fb[p..pos];
        if !huff { return raw, true; }
        let mark = scratch.len;
        guard hpack_unhuffman(scratch, raw) else { return "", false; }
        return scratch[mark..], true;
    }

    // Entry i of the static and dynamic tables' index space (§2.3.3).
    fn entry(i: i64) -> const u8[:], const u8[:], bool {
        if i >= 1 && i <= HPACK_STATIC_COUNT {
            let s = HPACK_STATIC[i - 1];
            return s.name, s.value, true;
        }
        guard i > HPACK_STATIC_COUNT && i <= HPACK_STATIC_COUNT + t.count else { return "", "", false; }
        let n, v = hpack_entry(t, i - HPACK_STATIC_COUNT);
        return n, v, true;
    }

    // The value of a literal named name, and the field to t where add says.
    fn literal(name: const u8[:], add: bool, named: bool) -> bool {
        let value, ok = string();
        guard ok else { return false; }
        F(name, value);
        fields = true;
        if add { hpack_add(t, name, value, named); }
        return true;
    }

    while pos < fb.len {
        let b = fb[pos];
        if b >= 0x80 {
            // An indexed field (§6.1).
            let i, p = hpack_read_int(fb, pos, 7);
            guard p >= 0 else { return false; }
            pos = p;
            let n, v, ok = entry(i);
            guard ok else { return false; }
            F(n, v);
            fields = true;
        } else if b >= 0x40 || b < 0x20 {
            // A literal (§6.2): with incremental indexing under a 6-bit
            // index, else without or never indexed under a 4-bit one.
            let add = b >= 0x40;
            let i, p = hpack_read_int(fb, pos, if add { 6 } else { 4 });
            guard p >= 0 else { return false; }
            pos = p;
            if i > 0 {
                let n, v, ok = entry(i);
                guard ok && literal(n, add, i > HPACK_STATIC_COUNT) else { return false; }
            } else {
                let n, ok = string();
                guard ok && literal(n, add, false) else { return false; }
            }
        } else {
            // A dynamic table size update (§6.3), only before the block's
            // first field (§4.2), and no larger than the limit.
            guard !fields else { return false; }
            let max, p = hpack_read_int(fb, pos, 5);
            guard p >= 0 && max <= t.limit else { return false; }
            pos = p;
            hpack_resize(t, max);
        }
    }
    return true;
}

// Sets the most the peer lets an encoder's table take, from its
// SETTINGS_HEADER_TABLE_SIZE, up to HPACK_TABLE_SIZE, and sizes the table to
// it, which the next block's hpack_begin signals.
fn hpack_limit(t: HpackTable&, limit: i64) {
    t.limit = clamp(limit, 0, HPACK_TABLE_SIZE);
    guard t.limit != t.max;
    t.low = min(t.low, t.limit);
    hpack_resize(t, t.limit);
    t.update = true;
}

// Starts an encoder's header block: writes the size updates owed since the
// last one (§4.2), the smallest size first, then the current one.
fn hpack_begin(t: HpackTable&, out: u8[>..]&) {
    guard t.update;
    if t.low < t.max { hpack_int(out, 0x20, 5, t.low); }
    hpack_int(out, 0x20, 5, t.max);
    t.changes++;
    t.update = false;
    t.low = HPACK_TABLE_SIZE;
}

// Index of the entry with name and value, and of the first with name alone,
// in the static and dynamic tables' index space; 0 where there's none.
fn hpack_find(t: const HpackTable&, name: const u8[:], value: const u8[:]) -> i64, i64 {
    var named = 0;
    let first = hpack_static_name(name);
    if first > 0 {
        named = first;
        // A name's entries in the static table are next to each other.
        for k in first - 1..HPACK_STATIC_COUNT {
            let s = HPACK_STATIC[k];
            guard s.name == name else { break; }
            if s.value == value { return k + 1, named; }
        }
    }
    for i in 1..t.count + 1 {
        let e = (t.first + t.count - i) % t.ents * HPACK_ENTRY_SIZE;
        guard hpack_u16(t.run, e + 2) == name.len else { continue; }
        let n, v = hpack_entry(t, i);
        if n == name {
            if v == value { return HPACK_STATIC_COUNT + i, named; }
            if named == 0 { named = HPACK_STATIC_COUNT + i; }
        }
    }
    return 0, named;
}

// The static table's first index of each name, by a hash of the name's length
// and three of its bytes, probed linearly; 0 ends a probe. A flat table, since
// a thread may use only flat globals (spec §11.2), so not a dictionary of
// slices; 512 bytes beside each worker's copy of the globals.
let HPACK_NAME_SLOTS = 512;
let HPACK_NAMES = hpack_names();

fn hpack_name_hash(name: const u8[:]) -> i64 {
    guard name.len > 0 else { return 0; }
    return (name.len * 131 + (name[0] as i64) * 31 + (name[name.len - 1] as i64) * 7 + name[name.len / 2]) %
           HPACK_NAME_SLOTS;
}

fn hpack_names() -> u8[HPACK_NAME_SLOTS] {
    var slots: u8[HPACK_NAME_SLOTS] = [0; HPACK_NAME_SLOTS];
    for k in HPACK_STATIC_COUNT {
        if k > 0 && HPACK_STATIC[k - 1].name == HPACK_STATIC[k].name { continue; }
        var at = hpack_name_hash(HPACK_STATIC[k].name);
        while slots[at] != 0 { at = (at + 1) % HPACK_NAME_SLOTS; }
        slots[at] = (k + 1) as u8;
    }
    return slots;
}

// The static table's first index of name, or 0.
fn hpack_static_name(name: const u8[:]) -> i64 {
    var at = hpack_name_hash(name);
    loop {
        let k: i64 = HPACK_NAMES[at];
        guard k > 0 else { return 0; }
        if HPACK_STATIC[k - 1].name == name { return k; }
        at = (at + 1) % HPACK_NAME_SLOTS;
    }
}

// Appends the field name: value through the encoder's table t: as an index
// where a table holds it whole, else as a literal written as how says (one
// of HPACK_INDEX, HPACK_NO_INDEX, HPACK_NEVER_INDEX), naming the name by index
// where a table holds it. A name must be lowercase (RFC 9113 §8.2.1).
fn hpack_encode(t: HpackTable&, out: u8[>..]&, name: const u8[:], value: const u8[:],
                how: i64 = HPACK_INDEX) {
    let whole, named = hpack_find(t, name, value);
    if whole > 0 && how != HPACK_NEVER_INDEX {
        hpack_int(out, 0x80, 7, whole);
        return;
    }
    let add = how == HPACK_INDEX;
    if add {
        hpack_int(out, 0x40, 6, named);
    } else {
        hpack_int(out, if how == HPACK_NEVER_INDEX { 0x10 } else { 0 }, 4, named);
    }
    if named == 0 { hpack_string(out, name); }
    hpack_string(out, value);
    if add { hpack_add(t, name, value, false); }
}

// Huffman code of each byte, and EOS at 256, right-aligned (Appendix B),
// and its length in bits.
let HPACK_HUFF_CODES: u32[257] = [
    0x1ff8, 0x7fffd8, 0xfffffe2, 0xfffffe3, 0xfffffe4, 0xfffffe5, 0xfffffe6, 0xfffffe7,
    0xfffffe8, 0xffffea, 0x3ffffffc, 0xfffffe9, 0xfffffea, 0x3ffffffd, 0xfffffeb, 0xfffffec,
    0xfffffed, 0xfffffee, 0xfffffef, 0xffffff0, 0xffffff1, 0xffffff2, 0x3ffffffe, 0xffffff3,
    0xffffff4, 0xffffff5, 0xffffff6, 0xffffff7, 0xffffff8, 0xffffff9, 0xffffffa, 0xffffffb,
    0x14, 0x3f8, 0x3f9, 0xffa, 0x1ff9, 0x15, 0xf8, 0x7fa,
    0x3fa, 0x3fb, 0xf9, 0x7fb, 0xfa, 0x16, 0x17, 0x18,
    0x0, 0x1, 0x2, 0x19, 0x1a, 0x1b, 0x1c, 0x1d,
    0x1e, 0x1f, 0x5c, 0xfb, 0x7ffc, 0x20, 0xffb, 0x3fc,
    0x1ffa, 0x21, 0x5d, 0x5e, 0x5f, 0x60, 0x61, 0x62,
    0x63, 0x64, 0x65, 0x66, 0x67, 0x68, 0x69, 0x6a,
    0x6b, 0x6c, 0x6d, 0x6e, 0x6f, 0x70, 0x71, 0x72,
    0xfc, 0x73, 0xfd, 0x1ffb, 0x7fff0, 0x1ffc, 0x3ffc, 0x22,
    0x7ffd, 0x3, 0x23, 0x4, 0x24, 0x5, 0x25, 0x26,
    0x27, 0x6, 0x74, 0x75, 0x28, 0x29, 0x2a, 0x7,
    0x2b, 0x76, 0x2c, 0x8, 0x9, 0x2d, 0x77, 0x78,
    0x79, 0x7a, 0x7b, 0x7ffe, 0x7fc, 0x3ffd, 0x1ffd, 0xffffffc,
    0xfffe6, 0x3fffd2, 0xfffe7, 0xfffe8, 0x3fffd3, 0x3fffd4, 0x3fffd5, 0x7fffd9,
    0x3fffd6, 0x7fffda, 0x7fffdb, 0x7fffdc, 0x7fffdd, 0x7fffde, 0xffffeb, 0x7fffdf,
    0xffffec, 0xffffed, 0x3fffd7, 0x7fffe0, 0xffffee, 0x7fffe1, 0x7fffe2, 0x7fffe3,
    0x7fffe4, 0x1fffdc, 0x3fffd8, 0x7fffe5, 0x3fffd9, 0x7fffe6, 0x7fffe7, 0xffffef,
    0x3fffda, 0x1fffdd, 0xfffe9, 0x3fffdb, 0x3fffdc, 0x7fffe8, 0x7fffe9, 0x1fffde,
    0x7fffea, 0x3fffdd, 0x3fffde, 0xfffff0, 0x1fffdf, 0x3fffdf, 0x7fffeb, 0x7fffec,
    0x1fffe0, 0x1fffe1, 0x3fffe0, 0x1fffe2, 0x7fffed, 0x3fffe1, 0x7fffee, 0x7fffef,
    0xfffea, 0x3fffe2, 0x3fffe3, 0x3fffe4, 0x7ffff0, 0x3fffe5, 0x3fffe6, 0x7ffff1,
    0x3ffffe0, 0x3ffffe1, 0xfffeb, 0x7fff1, 0x3fffe7, 0x7ffff2, 0x3fffe8, 0x1ffffec,
    0x3ffffe2, 0x3ffffe3, 0x3ffffe4, 0x7ffffde, 0x7ffffdf, 0x3ffffe5, 0xfffff1, 0x1ffffed,
    0x7fff2, 0x1fffe3, 0x3ffffe6, 0x7ffffe0, 0x7ffffe1, 0x3ffffe7, 0x7ffffe2, 0xfffff2,
    0x1fffe4, 0x1fffe5, 0x3ffffe8, 0x3ffffe9, 0xffffffd, 0x7ffffe3, 0x7ffffe4, 0x7ffffe5,
    0xfffec, 0xfffff3, 0xfffed, 0x1fffe6, 0x3fffe9, 0x1fffe7, 0x1fffe8, 0x7ffff3,
    0x3fffea, 0x3fffeb, 0x1ffffee, 0x1ffffef, 0xfffff4, 0xfffff5, 0x3ffffea, 0x7ffff4,
    0x3ffffeb, 0x7ffffe6, 0x3ffffec, 0x3ffffed, 0x7ffffe7, 0x7ffffe8, 0x7ffffe9, 0x7ffffea,
    0x7ffffeb, 0xffffffe, 0x7ffffec, 0x7ffffed, 0x7ffffee, 0x7ffffef, 0x7fffff0, 0x3ffffee,
    0x3fffffff,
];
let HPACK_HUFF_LENS: u8[257] = [
    13, 23, 28, 28, 28, 28, 28, 28, 28, 24, 30, 28, 28, 30, 28, 28,
    28, 28, 28, 28, 28, 28, 30, 28, 28, 28, 28, 28, 28, 28, 28, 28,
    6, 10, 10, 12, 13, 6, 8, 11, 10, 10, 8, 11, 8, 6, 6, 6,
    5, 5, 5, 6, 6, 6, 6, 6, 6, 6, 7, 8, 15, 6, 12, 10,
    13, 6, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7,
    7, 7, 7, 7, 7, 7, 7, 7, 8, 7, 8, 13, 19, 13, 14, 6,
    15, 5, 6, 5, 6, 5, 6, 6, 6, 5, 7, 7, 6, 6, 6, 5,
    6, 7, 6, 5, 5, 6, 7, 7, 7, 7, 7, 15, 11, 14, 13, 28,
    20, 22, 20, 20, 22, 22, 22, 23, 22, 23, 23, 23, 23, 23, 24, 23,
    24, 24, 22, 23, 24, 23, 23, 23, 23, 21, 22, 23, 22, 23, 23, 24,
    22, 21, 20, 22, 22, 23, 23, 21, 23, 22, 22, 24, 21, 22, 23, 23,
    21, 21, 22, 21, 23, 22, 23, 23, 20, 22, 22, 22, 23, 22, 22, 23,
    26, 26, 20, 19, 22, 23, 22, 25, 26, 26, 26, 27, 27, 26, 24, 25,
    19, 21, 26, 27, 27, 26, 27, 24, 21, 21, 26, 26, 28, 27, 27, 27,
    20, 24, 20, 21, 22, 21, 21, 23, 22, 22, 25, 25, 24, 24, 26, 23,
    26, 27, 26, 26, 27, 27, 27, 27, 27, 28, 27, 27, 27, 27, 27, 26,
    30,
];

// The decoding steps, built at a thread's first use (hpack_unhuffman).
var hpack_steps: HpackStep[>..] = [];
