// Files as response bodies. A body with a Content-Length goes to the loop,
// which sends it without copying (send_file): serve_epoll with sendfile, and
// serve's ring with splice, TransmitFile, or sendfile. Others are read in
// pieces with pread, as h2o reads them by default. A handler opens a file at REQUEST, answers with
// serve_file, and sends the body with send_file at each MORE, with the
// FileBody in its state:
//
//   if ev.kind == http::REQUEST {
//       let f, status = http::open_file(path);
//       if status != 200 { http::respond(out, status, "text/plain", ""); }
//       else { http::serve_file(ev.req, out, f, http::content_type_of(path), st.file); }
//   } else if ev.kind == http::MORE {
//       if !http::send_file(out, st.file) { http::end(out); }
//   } else if ev.kind == http::CLOSED {
//       http::close_body(st.file);
//   }
//
// open_precompressed in place of open_file serves a .br, .zst, or .gz copy
// made beforehand, by the request's Accept-Encoding; content_type_of still
// takes the original's name.
namespace http;

import std;
import dictionary;
import message;
import media;
import shared;
import sys;

// A file open_file opened: its handle, size in bytes, and modification time
// in seconds since the epoch. open_precompressed also sets the content coding
// it holds, "" for none, and vary, since its choice depends on the request's
// Accept-Encoding.
struct File { fd: i64 = -1, size: i64 = 0, modified: i64 = 0, coding: const u8[:] = "", vary: bool = false }

// The part of a file a response still has to send, kept in the handler's
// state between MORE events. fd is -1 once closed.
struct FileBody { fd: i64 = -1, off: i64 = 0, left: i64 = 0 }

// The most send_file reads at once.
let FILE_PIECE = 65536;
// The least of a file the loop sends itself (Stream.direct). Below it, one
// read and a send beat sendfile and io_uring's splices through a pipe: at
// 4 KB by 1.3 to 1.8 times, and they cross between 32 and 64 KB (task 020).
let DIRECT_MIN = FILE_PIECE;
// The largest file serve_cached keeps where the loop copies a response's
// bytes (TLS, h2, h3): sent whole in its turn, it holds no more than this
// past it. Where the loop sends files itself, FILE_PIECE, past which the
// loop's send without a copy is the faster.
let FILE_CACHED_MAX = 2 * FILE_PIECE;

// Write info[0..2], and with room info[2..4]: the size, the modification
// time in seconds, that time's nanoseconds, and the inode.
extern fn net_file_open(path: const u8[:], info: i64[:]) -> i64;
extern fn net_file_stat(path: const u8[:], info: i64[:]) -> i64;
extern fn net_file_read(fd: i64, buf: u8[:], off: i64) -> i64;
extern fn net_file_close(fd: i64);
// The calling thread's watch of files, for file_stat: Linux's inotify, and -1
// elsewhere. The process shares one inotify instance; the C keeps the
// thread's share until the loop returns and closes it with net_file_unwatch.
// net_file_watch_error gives, once for the process, the errno of a limit
// that kept a watch from being set up, and 0 otherwise.
extern fn net_file_changes() -> i64;
extern fn net_file_watch(path: const u8[:]) -> i64;
extern fn net_file_unwatch();
extern fn net_file_watch_error() -> i64;
// Sends up to len bytes of file fd from off on socket s: the bytes sent, 0 at
// the file's end, or -code: EBADF for fd -1, and ENOSYS on Windows, where
// serve_epoll doesn't run.
extern fn net_sendfile(s: i32, fd: i64, off: i64, len: i64) -> i64;
// serve_cached's bytes, one copy for the process: shim/shared.c's table of
// files, and a copy from a blob the caller holds a reference to, which takes
// no count.
extern fn shared_file_c(name: const u8[:], tag: const i64[:], fd: i64, len: i64) -> i64 = "shared_file";
extern fn shared_append_held_c(h: i64, from: i64, to: i64, out: u8[>..]&) -> i32 = "shared_append_held";

// Opens the regular file at path for reading. Returns it and 200; or 404 for
// a path that names no file, or a directory; 403 where permission is denied;
// or 500.
fn open_file(path: const u8[:]) -> File, i32 {
    var info: i64[2] = [0; 2];
    let fd = net_file_open(path, info);
    guard fd >= 0 else { return File { .. }, file_status(-fd); }
    return File { fd: fd, size: info[0], modified: info[1] }, 200;
}

// open_file's status for the error code e.
fn file_status(e: i64) -> i32 {
    if e == ENOENT || e == ENOTDIR || e == EISDIR || e == ENAMETOOLONG { 404 } else if e == EACCES { 403 } else { 500 }
}

// Opens path as open_file does, or in its place the precompressed copy beside
// it that req's Accept-Encoding weighs highest: path.br, path.zst, or path.gz,
// of equal weights in that order, as Caddy's precompressed prefers. A copy
// older than path is passed over, since it may hold what path held before.
fn open_precompressed(req: const Request&, path: const u8[:]) -> File, i32 {
    let f, status = open_file(path);
    guard status == 200 else { return f, status; }
    each_copy(req) { coding, ext =>
        let v, s = open_file(str(path, ext));
        if s == 200 {
            if v.modified >= f.modified {
                close_file(f);
                return File { fd: v.fd, size: v.size, modified: v.modified, coding: coding, vary: true }, 200;
            }
            close_file(v);
        }
    };
    return File { fd: f.fd, size: f.size, modified: f.modified, vary: true }, 200;
}

// Calls F(coding, ext) for each precompressed copy req accepts, in the order
// open_precompressed tries them.
fn each_copy<F>(req: const Request&) {
    let codings = ["br", "zstd", "gzip"];
    let exts = [".br", ".zst", ".gz"];
    var qs: i64[3] = [0; 3];
    for c, i in codings { qs[i] = coding_q(req, c); }
    loop {
        var best = -1;
        for q, i in qs {
            if q > 0 && (best < 0 || q > qs[best]) { best = i; }
        }
        guard best >= 0 else { break; }
        qs[best] = 0;
        F(codings[best], exts[best]);
    }
}

// Closes f, which open_file opened, for a file the program won't serve, such
// as a copy that open_precompressed passes over.
inline fn close_file(f: File) { if f.fd >= 0 { net_file_close(f.fd); } }

// Closes b's file, if open, and leaves nothing to send.
fn close_body(b: FileBody&) {
    if b.fd >= 0 { net_file_close(b.fd); }
    b.fd = -1;
    b.left = 0;
}

// Answers a GET or HEAD for f, which open_file opened, as content_type: with
// 304 when not_modified, 416 for a range past its end, 206 for one range of
// it, or 200 with all of it, each with an ETag of its size and modification
// time, Last-Modified, and Accept-Ranges; and with f's Content-Encoding and
// Vary from open_precompressed, the range taken of the coded bytes, as RFC
// 9110 §14 has it. body becomes the bytes still to
// send, which the handler sends with send_file at each MORE until it returns
// false, and then ends the response with end. With none to send, as for
// HEAD, the response has ended and f is closed.
fn serve_file(req: const Request&, out: Reply, f: File, content_type: const u8[:], body: FileBody&) {
    let a, e = file_head(req, out, f, content_type);
    body.fd = f.fd;
    body.off = a;
    body.left = e - a;
    if body.left == 0 { close_body(body); }
}

// Starts serve_file's answer for f, and returns the range of f's bytes it
// has still to send, a to e; none where the response has ended, as for HEAD.
fn file_head(req: const Request&, out: Reply, f: File, content_type: const u8[:]) -> i64, i64 {
    let tag = file_tag(f);
    if not_modified(req, tag, f.modified) {
        start(out, 304);
        file_fields(out, f, tag);
        finish(out, "", "");
        return 0, 0;
    }
    let a, e, status = range_of(req, f.size, tag);
    if status == 416 {
        start(out, 416);
        content_range(out, 0, 0, f.size);
        finish(out, NO_TYPE, "");
        return 0, 0;
    }
    begin(out, status, e - a);
    if status == 206 { content_range(out, a, e, f.size); }
    field(out, "Content-Type", content_type);
    if f.coding.len > 0 { field(out, "Content-Encoding", f.coding); }
    file_fields(out, f, tag);
    if out.head || e == a {
        end(out);
        return 0, 0;
    }
    return a, e;
}

// Answers as serve_file does for path, or for the copy of it that
// open_precompressed would open, choosing the copy with a stat of each file
// it tries in place of an open, but for a copy found missing beside the
// version of path the cache holds, until path changes. A file of at most FILE_CACHED_MAX bytes, or
// FILE_PIECE where the loop sends files itself, is read once into the
// process's table of files and held by the worker's cache, while what the
// cache holds stays within budget bytes, and sent from there whole, with no
// MORE. Each request checks
// the file it chose by its stat's size, modification time, and inode, and
// reads it again where they changed; on Linux, file_stat answers from the
// last stat while the process's inotify watch reports no change, which the
// loop reads once a pass (file_pass). The cache isn't freed; a file it can't
// hold is served from the disk, with body for send_file. Returns 200, or
// open_file's 404, 403, or 500 with nothing answered.
fn serve_cached(req: const Request&, out: Reply, path: const u8[:], content_type: const u8[:], budget: i64,
                body: FileBody&) -> i32 {
    if file_gen == -2 {
        file_gen = 0;
        file_pass();
    }
    var info: i64[4] = [0; 4];
    let e = file_stat(path, info, false, budget);
    guard e == 0 else { return file_status(-e); }
    var coding = "";
    var ext = "";
    // The copies already found missing beside this version of path, and
    // those found missing now.
    let none = copies_none(path, info);
    var gone: i64 = 0;
    each_copy(req) { c, x =>
        let bit = copy_bit(x);
        if coding.len == 0 && (none & bit) == 0 {
            var copy: i64[4] = [0; 4];
            let r = file_stat(str(path, x), copy, true, budget);
            if r == 0 && copy[1] >= info[1] {
                info = copy;
                coding = c;
                ext = x;
            } else if r == -ENOENT {
                gone |= bit;
            }
        }
    };
    let name = str(path, ext);
    let k = cached_file(name, info, budget, if out.stream.direct { FILE_PIECE } else { FILE_CACHED_MAX });
    if k >= 0 && ext.len == 0 && same_file(file_cached[k], info) {
        let held .= file_cached[k];
        held.none |= gone;
    }
    if k < 0 {
        let d, s = open_file(name);
        guard s == 200 else { return s; }
        serve_file(req, out, File { fd: d.fd, size: d.size, modified: d.modified, coding: coding, vary: true },
                   content_type, body);
        return 200;
    }
    let c = file_cached[k];
    let a, z = file_head(req, out, File { size: c.size, modified: c.modified, coding: coding, vary: true }, content_type);
    if z > a {
        send_held(out, c.blob, a, z);
        end(out);
    }
    return 200;
}

// send's, for bytes from..to of the blob h of the worker's cache, into the
// Content-Length body file_head began.
fn send_held(out: Reply, h: i64, from: i64, to: i64) {
    send(out, "");
    let s .= out.stream;
    guard s.open && !s.bodyless && !out.head else { return; }
    let left = match s.framing { Length l => l.left, _ => -1 };
    guard left >= 0 else { return; }
    let k = min(left, to - from);
    guard k > 0 && shared_append_held_c(h, from, from + k, out.buf) == 0 else { return; }
    s.moved = true;
    s.framing = Framing.Length { left: left - k };
}

// The worker's file cache, for serve_cached. A worker copies its globals,
// which hold no references (spec §11.2), so its files' paths are runs of
// file_bytes, by place, and their bytes are blobs of the process's table of
// files (shim/shared.c), one copy for every worker, which the entry holds a
// reference to while blob isn't 0. A file's entry stays once made, keeping
// its path, and takes the new version's blob when the file changes; size is
// -1 while it holds none. none has copy_bit's bits of the copies
// serve_cached found missing beside the version it holds. held counts the
// paths and the bytes held.
struct CachedFile { path: i64 = 0, path_len: i64 = 0, blob: i64 = 0, size: i64 = -1, modified: i64 = 0, ns: i64 = 0, ino: i64 = 0,
                    none: i64 = 0 }
reusable[] var file_bytes: u8[>..] = [];
var file_cached:  CachedFile[>..] = [];
var file_by_path: dictionary<u64, i32>;
var file_held:    i64 = 0;
// What send_file reads a piece into: apart from the write buffer, which
// can't shrink back past a failed read, since out holds slices of bytes, as
// common, that for all the checker knows point into it (spec §5.1); and
// the worker's own, so a read needs no buffer zeroed first. It grows at the
// first read: a fixed global is copied into every worker, which commits it.
var file_piece: u8[>..] = [];

// What file_stat found for a path at generation gen of file_gen: e, and info
// where e is 0. Its path is a run of file_bytes, counted in file_seen_held,
// which budget bounds as it bounds file_held.
struct FileSeen { path: i64 = 0, path_len: i64 = 0, gen: i64 = -1, e: i64 = 0, size: i64 = 0, modified: i64 = 0,
                  ns: i64 = 0, ino: i64 = 0 }
var file_seen:      FileSeen[>..] = [];
var file_seen_by:   dictionary<u64, i32>;
var file_seen_held: i64 = 0;
// Moves on with each change net_file_changes reports, which makes every
// FileSeen stale; -1 where the worker doesn't watch, so each stat is made,
// and -2 before its first serve_cached, which opens the watch.
var file_gen: i64 = -2;

// Checks the process's watch for changes. A loop calls it after each wait,
// before that pass's events, so the pass's responses carry every change the
// kernel queued before the wait returned; one queued later reaches the next
// pass's. Costs nothing a pass in a worker that hasn't watched.
fn file_pass() {
    guard file_gen >= 0 else { return; }
    let w = net_file_changes();
    if w < 0 {
        file_gen = -1;
        let e = net_file_watch_error();
        if e > 0 {
            var text: u8[128] = [0; 128];
            let n = net_strerror(e, text);
            write_stderr(str("serve_cached: no inotify watch, so each request stats its files: ", text[..n], "\n"));
        }
    } else if w > 0 {
        file_gen += 1;
    }
}

// net_file_stat's answer for name, or, where the worker watched name and the
// directories on the way to it before its last stat of name, and they haven't
// changed since, what that stat found. A change reaches file_gen at the
// pass's file_pass, before this, so a pass after a change stats again.
// missing remembers a name found missing too: a copy, beside an original
// that exists, so they're as many as the files. A name past budget is
// checked with a stat each time.
fn file_stat(name: const u8[:], info: i64[:], missing: bool, budget: i64) -> i64 {
    guard file_gen >= 0 else { return net_file_stat(name, info); }
    let h = hash(name);
    var k: i64 = -1;
    let found = ::get(file_seen_by, h);
    if found {
        let i: i64 = found;
        let s = file_seen[i];
        guard file_bytes[s.path..s.path + s.path_len] == name else { return net_file_stat(name, info); }
        if s.gen == file_gen {
            if s.e == 0 {
                info[0] = s.size;
                info[1] = s.modified;
                info[2] = s.ns;
                info[3] = s.ino;
            }
            return s.e;
        }
        k = i;
    }
    guard k >= 0 || file_seen_held + name.len <= budget else { return net_file_stat(name, info); }
    // The watch comes before the stat it vouches for, and only for a name
    // that is remembered: a request for a missing file costs a stat alone.
    let e0 = net_file_stat(name, info);
    guard e0 == 0 || (missing && e0 == -ENOENT) else { return e0; }
    guard net_file_watch(name) == 0 else { return e0; }
    let e = net_file_stat(name, info);
    guard e == 0 || (missing && e == -ENOENT) else { return e; }
    if k < 0 {
        let p = file_bytes.alloc_slice(name.len);
        p.move_from(name);
        k = file_seen.len;
        file_seen.push(FileSeen { path: file_bytes.index_of(p[0]), path_len: name.len });
        file_seen_by.insert(h, k as i32);
        file_seen_held += name.len;
    }
    let s .= file_seen[k];
    s.gen = file_gen;
    s.e = e;
    if e == 0 {
        s.size = info[0];
        s.modified = info[1];
        s.ns = info[2];
        s.ino = info[3];
    }
    return e;
}

inline fn copy_bit(ext: const u8[:]) -> i64 { if ext == ".br" { 1 } else if ext == ".zst" { 2 } else { 4 } }

// Whether c holds the version of its file that info describes.
inline fn same_file(c: const CachedFile&, info: const i64[:]) -> bool {
    return c.size == info[0] && c.modified == info[1] && c.ns == info[2] && c.ino == info[3];
}

// The copies found missing beside the file at path, while the cache holds
// the version of it that info describes; none otherwise. A copy made later
// beside an unchanged file isn't seen: the file itself, which is served in
// its place, is what's current.
fn copies_none(path: const u8[:], info: const i64[:]) -> i64 {
    let found = ::get(file_by_path, hash(path));
    guard found else { return 0; }
    let i: i64 = found;
    let c = file_cached[i];
    guard c.size >= 0 && same_file(c, info) && file_bytes[c.path..c.path + c.path_len] == path else { return 0; }
    return c.none;
}

// The entry of file_cached that holds the file at name as info describes it,
// read in where the entry holds another version or none, if it fits in
// budget and is at most most bytes; or -1, for the disk.
fn cached_file(name: const u8[:], info: const i64[:], budget: i64, most: i64) -> i64 {
    guard info[0] <= most else { return -1; }
    let h = hash(name);
    var k: i64 = -1;
    // ::get: the client's http::get would hide the dictionary's (spec §11.1).
    let found = ::get(file_by_path, h);
    if found {
        let i: i64 = found;
        k = i;
        let c = file_cached[k];
        // A path of the same hash as another's goes to the disk.
        guard file_bytes[c.path..c.path + c.path_len] == name else { return -1; }
        if same_file(c, info) { return k; }
    } else {
        guard file_held + name.len + info[0] <= budget else { return -1; }
        let p = file_bytes.alloc_slice(name.len);
        p.move_from(name);
        k = file_cached.len;
        file_cached.push(CachedFile { path: file_bytes.index_of(p[0]), path_len: name.len });
        file_by_path.insert(h, k as i32);
        file_held += name.len;
    }
    let c .= file_cached[k];
    if c.blob != 0 {
        shared_release(Shared { h: c.blob });
        c.blob = 0;
    }
    if c.size >= 0 { file_held -= c.size; }
    c.size = -1;
    c.none = 0;
    // The open's size and times, which may be newer than info's.
    var got: i64[4] = [0; 4];
    let fd = net_file_open(name, got);
    guard fd >= 0 else { return -1; }
    guard got[0] <= most && file_held + got[0] <= budget else {
        net_file_close(fd);
        return -1;
    }
    let h = shared_file_c(name, got, fd, got[0]);
    net_file_close(fd);
    guard h > 0 else { return -1; }
    c.blob = h;
    c.size = got[0];
    c.modified = got[1];
    c.ns = got[2];
    c.ino = got[3];
    file_held += got[0];
    return k;
}

// The entity tag serve_file sends for f, quoted: its size and modification
// time in hex, then the coding of a precompressed copy. A program that
// answers f's 304 or 416 itself passes it to not_modified and range_of.
inline fn file_tag(f: File) -> u8[>..] {
    var tag: u8[>..] = [];
    tag.push('"');
    hex_size(tag, f.size);
    tag.push('-');
    hex_size(tag, max(f.modified, 0));
    if f.coding.len > 0 {
        tag.push('-');
        tag.append(f.coding);
    }
    tag.push('"');
    return tag;
}

inline fn file_fields(out: Reply, f: File, tag: const u8[:]) {
    out.buf.append("ETag: ");
    out.buf.append(tag);
    out.buf.append("\r\nLast-Modified: ");
    format_date(out.buf, max(f.modified, 0));
    out.buf.append("\r\nAccept-Ranges: bytes\r\n");
    if f.vary { out.buf.append("Vary: Accept-Encoding\r\n"); }
}

// Sends the next piece of b, at most FILE_PIECE bytes, into the response
// begin started. Returns whether more is left; after the last piece, it
// closes the file. Where the loop sends files itself (Stream.direct) and
// the response has a Content-Length, it gives the loop the file and the rest
// of b at once, and returns false. A read that fails, or ends early as for a
// file cut short meanwhile, cuts the response there, as cut does, unless a
// Content-Length was met: what the head promised can't be sent. end is then
// a no-op.
fn send_file(out: Reply, b: FileBody&) -> bool {
    let s .= out.stream;
    send(out, "");
    guard s.open && b.left > 0 && !s.bodyless && !out.head else {
        close_body(b);
        return false;
    }
    // What a Content-Length body has left to send, or -1 for another framing.
    let left = match s.framing { Length l => l.left, _ => -1 };
    if s.direct && left >= 0 && min(b.left, left) >= DIRECT_MIN {
        // A client that doesn't read then leaves the file's rest in the
        // file, not in the kernel's memory (docs/decision-history.md).
        net_file_lowat(out.fd);
        let k = min(b.left, left);
        s.file = b.fd;
        s.file_off = b.off;
        s.file_left = k;
        s.framing = Framing.Length { left: left - k };
        s.moved = true;
        b.fd = -1;
        b.left = 0;
        return false;
    }
    let n = if left >= 0 { min(min(b.left, FILE_PIECE), left) } else { min(b.left, FILE_PIECE) };
    if file_piece.len == 0 { push_n(file_piece, 0, FILE_PIECE); }
    let piece = file_piece[..n];
    guard n > 0 && net_file_read(b.fd, piece, b.off) == n else {
        s.open = false;
        // A file that fails or ends early is cut, short of what a length
        // promised or of the file: no close_notify, or h2's end of stream.
        // On HTTP/2 and HTTP/3, as for cut, the reset ends the stream alone.
        if left != 0 { s.framing = Framing.Cut; }
        if out.minor != H2_MINOR || left == 0 { out.keep_alive = false; }
        close_body(b);
        return false;
    }
    send(out, piece);
    b.off += n;
    b.left -= n;
    guard b.left > 0 else {
        close_body(b);
        return false;
    }
    return true;
}

// Whether path, a decoded request path, names a file below the directory it
// is joined to without leaving it: no "." or ".." segment, no empty one but
// the last, so that a path has one spelling and none starts at '/', and no NUL,
// backslash, or colon, which Windows takes as separators and drive letters.
fn is_safe_path(path: const u8[:]) -> bool {
    var seg = 0;
    for i in path.len + 1 {
        if i == path.len || path[i] == '/' {
            let s = path[seg..i];
            guard s != "." && s != ".." && (s.len > 0 || i == path.len) else { return false; }
            seg = i + 1;
        } else {
            let c = path[i];
            guard c != 0 && c != '\\' && c != ':' else { return false; }
        }
    }
    return true;
}

// Appends to out the path of the file in dir that encoded names, a request
// path still percent-encoded, such as a router's *name parameter: dir, a '/'
// unless dir is empty or ends in one, and encoded decoded. False, with out
// as it was, for a bad escape, a decoded path is_safe_path refuses, or an
// escaped '/', which a router takes as part of a segment: the file would be in
// a directory that the route's pattern didn't see. An empty dir is the working
// directory.
fn file_path(dir: const u8[:], encoded: const u8[:], out: u8[>..]&) -> bool {
    let start = out.len;
    out.append(dir);
    if dir.len > 0 && dir[dir.len - 1] != '/' { out.push('/'); }
    let at = out.len;
    guard find(encoded, "%2F") < 0 && find(encoded, "%2f") < 0 && decode(encoded, out) && is_safe_path(out[at..]) else {
        out.resize(start);
        return false;
    }
    return true;
}

// The media type of a file, by its name's extension, ignoring case, for the
// common types of a web site; application/octet-stream for any other.
fn content_type_of(name: const u8[:]) -> const u8[:] {
    var dot = name.len;
    while dot > 0 && name[dot - 1] != '.' && name[dot - 1] != '/' { dot--; }
    guard dot > 0 && name[dot - 1] == '.' else { return "application/octet-stream"; }
    let x = name[dot..];
    if eq_fold(x, "html") || eq_fold(x, "htm") { return "text/html; charset=utf-8"; }
    if eq_fold(x, "css") { return "text/css; charset=utf-8"; }
    if eq_fold(x, "js") || eq_fold(x, "mjs") { return "text/javascript; charset=utf-8"; }
    if eq_fold(x, "json") || eq_fold(x, "map") { return "application/json"; }
    if eq_fold(x, "webmanifest") { return "application/manifest+json"; }
    if eq_fold(x, "txt") { return "text/plain; charset=utf-8"; }
    if eq_fold(x, "csv") { return "text/csv; charset=utf-8"; }
    if eq_fold(x, "xml") { return "application/xml"; }
    if eq_fold(x, "svg") { return "image/svg+xml"; }
    if eq_fold(x, "png") { return "image/png"; }
    if eq_fold(x, "jpg") || eq_fold(x, "jpeg") { return "image/jpeg"; }
    if eq_fold(x, "gif") { return "image/gif"; }
    if eq_fold(x, "webp") { return "image/webp"; }
    if eq_fold(x, "avif") { return "image/avif"; }
    if eq_fold(x, "ico") { return "image/vnd.microsoft.icon"; }
    if eq_fold(x, "wasm") { return "application/wasm"; }
    if eq_fold(x, "pdf") { return "application/pdf"; }
    if eq_fold(x, "woff") { return "font/woff"; }
    if eq_fold(x, "woff2") { return "font/woff2"; }
    if eq_fold(x, "ttf") { return "font/ttf"; }
    if eq_fold(x, "otf") { return "font/otf"; }
    if eq_fold(x, "mp4") { return "video/mp4"; }
    if eq_fold(x, "webm") { return "video/webm"; }
    if eq_fold(x, "mp3") { return "audio/mpeg"; }
    if eq_fold(x, "zip") { return "application/zip"; }
    if eq_fold(x, "gz") { return "application/gzip"; }
    return "application/octet-stream";
}
