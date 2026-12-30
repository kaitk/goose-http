// The kernel calls the loops make, implemented in shim/net.c on Linux, in
// shim/kqueue.c on macOS, which gives the epoll calls below over kqueue, and
// in shim/net_win.c on Windows, where the epoll calls fail with ENOSYS.
// Each returns what its syscall returns on success and -code on failure,
// where code is one of the constants below, Linux's errno values on every
// platform. A caller compares against them negated: `if n == -http::EAGAIN`.
//
// Spec §7.10 leaves C three obligations: keep the types of what it writes
// through an argument, keep no argument after the call, and only append to a
// builder. The shim keeps no argument; where a call writes into an argument,
// its comment says how much.
namespace http;

import os;

// One readiness event, in a layout of the package's own (shim/net.c). On
// macOS it holds every filter kqueue reported for the fd in that wait.
struct PollEvent { events: u32, tag: u64 }

// Flags of net_listen, net_accept, and net_prepare.
let NONBLOCK:  i32 = 1;
let REUSEPORT: i32 = 2;   // net_listen only
let UNIX:      i32 = 4;   // net_listen only: addr is a Unix socket's path
let V6ONLY:    i32 = 8;   // net_listen only: an IPv6 listener takes no IPv4 clients
// net_listen only, and Linux only: a TCP listener's 32 KiB SO_RCVBUF, which
// ends receive autotuning, and its 16 KiB TCP_NOTSENT_LOWAT, past which the
// kernel takes no more to send. Its accepted sockets inherit both.
let SMALL_BUFFERS: i32 = 16;
let UDP:           i32 = 32; // net_prepare and net_unprepare only: UDP sockets, not listeners

// The error codes the loops tell apart, Linux's errno values. shim/net.c
// asserts each one, shim/kqueue.c translates macOS's errno to them, and
// shim/net_win.c Winsock's and Win32's errors.
let ENOENT = 2;
let EINTR = 4;
let EIO = 5;
let EAGAIN = 11;
let EACCES = 13;
let ENOTDIR = 20;
let EISDIR = 21;
let EINVAL = 22;
let ENFILE = 23;
let EMFILE = 24;
let EPIPE = 32;
let ENAMETOOLONG = 36;
let ENOSYS = 38;
let EAFNOSUPPORT = 97;
let EADDRINUSE = 98;
let ECONNABORTED = 103;
let ECONNRESET = 104;
let ENOTCONN = 107;
let ETIMEDOUT = 110;
let ECONNREFUSED = 111;
let EINPROGRESS = 115;

// epoll event bits and epoll_ctl ops, also asserted in shim/net.c, and
// mapped to kqueue's filters in shim/kqueue.c.
let EPOLLIN:       u32 = 0x001;
let EPOLLOUT:      u32 = 0x004;
let EPOLLERR:      u32 = 0x008;
let EPOLLHUP:      u32 = 0x010;
let EPOLLRDHUP:    u32 = 0x2000;
let EPOLLET:       u32 = 0x80000000;
let EPOLL_CTL_ADD: i32 = 1;
let EPOLL_CTL_DEL: i32 = 2;
let EPOLL_CTL_MOD: i32 = 3;

// shutdown's how, asserted in shim/net.c.
let SHUT_WR: i32 = 1;

// A TCP listener on addr, 16 bytes as Address.ip holds them, with
// SO_REUSEADDR and TCP_NODELAY, which accepted sockets inherit. An
// IPv4-mapped address listens on IPv4, any other on IPv6, where :: takes IPv4
// clients too unless V6ONLY; an empty addr is every IPv4 address, or
// 127.0.0.1 on Windows, where the listener has SO_EXCLUSIVEADDRUSE. With
// UNIX, addr is a path, and the listener a Unix socket there, made after
// removing a socket file left at the path; port is unused. With REUSEPORT,
// each worker gets a TCP listener of its own on Linux, and the workers share
// one on macOS and Windows, and for a Unix socket everywhere, which net_close
// closes after the last worker closes it, removing a Unix socket's file.
// EAFNOSUPPORT for a Unix socket on Windows. With REUSEPORT, one that
// net_prepare opened there comes first.
extern fn net_listen(addr: const u8[:], port: i32, backlog: i32, flags: i32) -> i32;
// Opens ahead what workers loops then take, each with a net_listen of the same
// arguments, or with UDP a net_udp_open: 0, or -code with nothing left open.
// It fails with EADDRINUSE where another socket has the port, even one with
// SO_REUSEPORT; a Unix socket's file is replaced, as net_listen's is. flags
// has REUSEPORT. ENOSYS for UDP on Windows.
extern fn net_prepare(addr: const u8[:], port: i32, backlog: i32, flags: i32, workers: i32) -> i32;
// Closes what net_prepare opened with addr, port, and flags that no loop has
// taken, or with port -1 on every address and port.
extern fn net_unprepare(addr: const u8[:], port: i32, flags: i32);
// flags must be the listener's NONBLOCK: macOS takes it from the listener. On
// macOS a shared listener's net_accept also fails with EAGAIN while the
// calling worker has taken more than its share of the connections.
extern fn net_accept(fd: i32, flags: i32) -> i32;
// Writes up to buf.len bytes into buf; 0 means the peer closed.
extern fn net_recv(fd: i32, buf: u8[:]) -> i64;
// Sends with MSG_NOSIGNAL: a closed peer is -EPIPE, never SIGPIPE.
extern fn net_send(fd: i32, data: const u8[:]) -> i64;
extern fn net_shutdown(fd: i32, how: i32) -> i32;
extern fn net_close(fd: i32) -> i32;
// Has the next close of connected socket fd reset the connection (SO_LINGER
// of 0), which frees the socket's queues at once rather than sending what
// they hold first. A direct descriptor, which setsockopt can't reach, keeps
// the ordinary close.
extern fn net_reset(fd: i32) -> i32;
// Sets socket s's TCP_NOTSENT_LOWAT, its threshold of unsent bytes, to
// 16 KiB, for a file the loop sends it or a WebSocket; nothing on Windows.
extern fn net_file_lowat(s: i32);
// The peer of connected socket fd: writes its address into out[..16], an
// IPv4 one as IPv4-mapped IPv6, and returns its port. EAFNOSUPPORT for a peer
// with no IP address.
extern fn net_peer(fd: i32, out: u8[:]) -> i32;
// net_peer for a connection a loop holds and closes: on Linux, the first
// call's answer is kept until the loop closes the socket.
extern fn net_conn_peer(fd: i32, out: u8[:]) -> i32;
// The local port of socket fd, such as a listener's bound to port 0.
extern fn net_port(fd: i32) -> i32;
// The bytes TCP socket fd holds that its peer hasn't acknowledged, on Linux;
// EBADF for a direct descriptor, and ENOSYS on macOS and Windows.
extern fn net_unacked(fd: i32) -> i32;

// UDP, for QUIC (h3.goose), on Linux and macOS; ENOSYS on Windows. A
// datagram's peer: its socket address as the kernel gave it, len bytes of
// addr; and local, the address of this machine that the datagram came to, or
// is to go from, an IPv4 one IPv4-mapped. All zero, it isn't known, as on a
// socket bound to one address, and the kernel picks what a datagram goes from.
struct UdpPeer { len: i32, addr: u8[28], local: u8[16] = [0; 16] }
// A non-blocking UDP socket on addr and port, as net_listen takes them, with
// SO_REUSEPORT under REUSEPORT, where one that net_prepare opened there comes
// first, and V6ONLY as for a listener. On every address, it asks for each
// datagram's local address.
extern fn net_udp_open(addr: const u8[:], port: i32, flags: i32) -> i32;
// Asks for size bytes for each of fd's two buffers, in place of the most the
// system gives, and returns what they may hold together.
extern fn net_udp_buffers(fd: i32, size: i32) -> i64;
// Receives up to sizes.len datagrams, the i-th into buf[i * slot..], with
// its size into sizes[i], 0 for one cut short, and its peer into peers[i]:
// how many, or -EAGAIN once none waits.
extern fn net_udp_recv(fd: i32, buf: u8[:], slot: i32, sizes: i32[:], peers: UdpPeer[:]) -> i32;
// Sends the datagrams that lie end to end in buf, sizes[i] bytes each, to
// peers[i], from its local address if that's known; with gso, those of one
// size to one peer from one address together where Linux segments them
// (UDP_SEGMENT). How many the kernel took, in order, or for none the error the
// first met, negated: -EAGAIN where the socket has no room, and -EINVAL or
// -EIO where the kernel can't segment them.
extern fn net_udp_send(fd: i32, buf: const u8[:], sizes: const i32[:], peers: const UdpPeer[:], gso: bool) -> i32;
// A non-blocking TCP socket, or with UNIX a Unix socket's, whose connect to
// addr and port, as net_listen takes them, has started or finished; an
// empty addr is EINVAL. net_connected says which: 0 once connected,
// -EINPROGRESS while it goes on, or its error, given once.
extern fn net_connect(addr: const u8[:], port: i32, flags: i32) -> i32;
// The addresses host names, from getaddrinfo, each 16 bytes into out as
// net_connect takes them, in the resolver's order: how many, or -ENOENT for a
// name with none, -EAGAIN for a lookup that failed for now, or -EINVAL. It
// blocks, so only a thread that may block calls it: for as long as the
// lookup takes with ms -1, or else up to ms milliseconds, then -ETIMEDOUT,
// while the lookup ends on a thread of its own. -EAGAIN at once while that
// many such threads, process-wide, are still running.
extern fn net_resolve(host: const u8[:], out: u8[:], ms: i32, threads: i32) -> i32;
extern fn net_connected(fd: i32) -> i32;
// Waits up to ms (-1: no limit) for fd to be ready for events, EPOLLIN and
// EPOLLOUT. Returns the bits it's ready for, EPOLLERR and EPOLLHUP among
// them, or 0 at the time limit, or for a signal, which is the caller's to
// wait out again.
extern fn net_poll(fd: i32, events: u32, ms: i32) -> i32;
// The poller of the loop running on the calling thread, or -1 for none,
// which net_arm adds to: epoll_loop's, while it runs.
extern fn net_loop_bind(ep: i32);
// Watches fd on that poller for events once: the next event carries tag,
// and fd raises none after it until it's armed again. Without one, on the
// ring that ring_bind bound: io_uring's, with a one-shot poll, or its
// emulation's. -ENOSYS on a thread that runs neither.
extern fn net_arm(fd: i32, events: u32, tag: u64) -> i32;
// Cancels what net_arm armed for tag on that ring: io_uring's poll holds the
// socket open until its event, and the emulation drops its record. Nothing
// on epoll_loop's poller: closing a socket takes it out.
extern fn net_disarm(tag: u64);
// Drops what net_arm armed for fd on that ring, before fd closes: an
// io_uring poll not yet submitted would watch the socket that takes the fd
// next, and one submitted holds the socket open. Nothing elsewhere.
extern fn net_unarm(fd: i32);

extern fn net_epoll_create() -> i32;
// The kernel keeps tag with fd's registration and returns it in PollEvent.tag.
// It's a number, not a reference into Goose memory.
extern fn net_epoll_ctl(ep: i32, op: i32, fd: i32, events: u32, tag: u64) -> i32;
// Writes the ready events into out[..n], n at most out.len and 1024.
extern fn net_epoll_wait(ep: i32, out: PollEvent[:], timeout_ms: i32) -> i32;

// Monotonic milliseconds, precise, which the loops' timers fall due by; and
// wall-clock seconds since the epoch, up to one scheduler tick old.
extern fn net_clock_ms() -> i64;
extern fn net_time_s() -> i64;

// Readies the calling thread to run a loop. On macOS it gets the
// user-interactive QoS class, which keeps it on the performance cores: Apple
// Silicon has no CPU affinity. Nothing elsewhere.
extern fn net_worker_start();
// The worker count when Config.workers is 0: the performance cores on macOS,
// and 0 elsewhere, for one worker per hardware thread.
extern fn net_default_workers() -> i32;

// Raises the process's soft limit on open files, RLIMIT_NOFILE, to need, or
// as far as the hard limit lets it (on macOS also kern.maxfilesperproc), and
// never lowers it: returns the soft limit then in force, so 0 reads it, or
// -code, EINVAL for a negative need. Where no limit applies, as on Windows,
// i64's largest value. The program calls it, from one thread, before it
// starts loops; serve doesn't. Two calls at once can leave the lower need.
// Child processes inherit the raised limit, and each ring of
// Config.ring_direct sizes its file table from it.
extern fn raise_open_files(need: i64) -> i64 = "net_raise_open_files";

// Writes the C library's text for an error code (positive) into out, cut to
// fit, and returns its length.
extern fn net_strerror(err: i64, out: u8[:]) -> i64;

// Stops every loop running in the process: each closes its listener and its
// idle connections, answers the next request on each other connection with
// Connection: close, and returns once they have closed, or after
// cfg.grace_ms, with an Error whose code is 0. Each loop's waker, which
// net_stop_watch lists, ends its wait at once. A stop is final: a loop
// started after it returns that Error at once. Any thread may call it.
extern fn stop() = "net_stop";
// Lists and unlists a loop's waker (mail.goose's net_waker, ring.goose's
// ring_waker) for stop to wake. net_stop_watch returns 0, or -EMFILE when the
// list is full, and then the loop sees a stop at its next timeout, within a
// second. It wakes a waker listed after a stop at once.
extern fn net_stop_watch(waker: i64) -> i32;
extern fn net_stop_unwatch(waker: i64);
// Closes a waker no box owns.
extern fn net_waker_close(waker: i64);
extern fn net_stop_on_signals() -> i32;
// How many times stop has run; a loop stops, or returns as it starts, once
// it isn't 0.
extern fn stops() -> i64 = "net_stops";

// Writes all of data to descriptor fd with write(2), again after a short
// write or EINTR, and returns the bytes written, fewer than data.len when an
// error came after some went, or -code when none did. On a blocking fd it
// blocks while fd does, so it's for a thread without a loop, such as a
// lane's; on a nonblocking one it stops once fd takes no more, with what
// went, or -EAGAIN if nothing did. It blocks SIGPIPE in the calling thread,
// and leaves it blocked, so that a pipe whose reader has gone gives -EPIPE
// rather than ending the process; threads and processes that thread starts
// afterwards inherit the mask. On Windows, fd is 0, 1, or 2, the process's
// standard handle written with WriteFile, and another is EBADF.
extern fn write_fd(fd: i32, data: const u8[:]) -> i64 = "net_write_fd";

// Writes "call: text of the error" to stderr, with "on port N" after the call
// where e has a port, or "stopped" for a loop that stop ended.
fn report(e: Error) {
    if e.code == 0 {
        write_stderr("stopped\n");
        return;
    }
    var msg: u8[>..] = [];
    msg.append(e.call);
    if e.port != 0 { format(msg, " on port ", e.port); }
    msg.append(": ");
    var text: u8[128] = [0; 128];
    let n = net_strerror(e.code, text);
    msg.append(text[..n]);
    msg.push('\n');
    write_stderr(msg);
}

// Reports e and ends the process with status 1, unless e's code is 0: for a
// call's error in main, or a loop's in a worker that ends the process.
fn exit_on_error(e: Error) {
    guard e.code != 0 else { return; }
    report(e);
    exit(1);
}

// Makes SIGTERM and SIGINT, or on Windows Ctrl+C and Ctrl+Break, call stop
// instead of ending the process. The Error's code is 0 when they do.
fn stop_on_signals() -> Error {
    let s = net_stop_on_signals();
    return Error { call: "sigaction", code: -s };
}
