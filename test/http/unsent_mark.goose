// What the kernel takes for a client that reads nothing. On a listener with
// SMALL_BUFFERS, as the loops open one under a memory budget, an accepted
// connection takes the client's window and little more, so that the rest of a
// response waits in the loop, which charges it. Without, it takes up to the
// socket's whole send buffer. The client then reads all that was taken. Only
// Linux has the mark on the send path: the runner skips this elsewhere.
import std;
import http from "../../";

// Sends to a client that reads nothing until the kernel takes no more, and
// returns the bytes it took, all of which the client can then read.
fn taken(flags: i32) -> i64 {
    let a, ok = http::address("127.0.0.1");
    assert(ok);
    let lfd = http::net_listen(a.ip, 0, 16, flags);
    assert(lfd >= 0);
    let client = http::net_connect(a.ip, http::net_port(lfd), 0);
    assert(client >= 0);
    let fd = http::net_accept(lfd, http::NONBLOCK);
    assert(fd >= 0);
    var piece: u8[>..] = [];
    piece.resize(65536, 'x');
    var sent = 0;
    // What the client's kernel takes frees room, so it's full once it stays so.
    var full = 0;
    while full < 20 {
        let n = http::net_send(fd, piece);
        if n > 0 {
            sent += n;
            full = 0;
        } else {
            assert(n == -http::EAGAIN);
            full++;
            sleep_ms(5);
        }
    }
    http::net_close(fd);
    var got = 0;
    loop {
        let n = http::net_recv(client, piece);
        guard n > 0 else { break; }
        got += n;
    }
    assert(got == sent);
    http::net_close(client);
    http::net_close(lfd);
    return sent;
}

fn main() {
    let small = taken(http::SMALL_BUFFERS);
    let large = taken(0);
    if small >= 512 << 10 || large <= 1 << 20 { print("took ", small, " and ", large); }
    print("with small buffers under 512 KB: ", small < 512 << 10);
    print("without them over 1 MB: ", large > 1 << 20);
}
