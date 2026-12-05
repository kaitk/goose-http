// Controlled syscalls advance the monotonic clock on each attempt, without
// relying on kernel buffer sizes, signal timing, or the host's scheduling.
// Import socket alone so this fixture's sidecar supplies its syscalls.
import std;
import socket from "../../";

struct http::Error { call: const u8[:], code: i64 }
let http::EPOLL_WAKE: u64 = 18446744073709551615;
let http::MAX_LISTENERS = 3;
fn http::later(out: http::Reply, ms: i64) {}

extern fn scenario(mode: i32) = "deadline_scenario";
extern fn attempts() -> i64 = "deadline_attempts";

fn main() {
    let s = http::Socket { fd: 1 };
    var buf: u8[1] = [0];
    scenario(0);
    assert(http::send_all(s, "abc", 5).code == http::ETIMEDOUT && attempts() == 1);
    scenario(1);
    assert(http::send_all(s, "abc", 5).code == http::ETIMEDOUT && attempts() == 1);
    scenario(2);
    assert(http::recv(s, buf, 5) == -http::ETIMEDOUT && attempts() == 1);
    print("partial writes and interrupted calls stop at the deadline");

    scenario(0);
    assert(http::send_all(s, "abc", -1).code == 0 && attempts() == 3);
    scenario(2);
    assert(http::recv(s, buf, -1) == 1 && attempts() == 3);
    print("unlimited calls retry until completion");

    scenario(0);
    assert(http::send_all(s, "x", 0).code == 0 && attempts() == 1);
    scenario(0);
    assert(http::send_all(s, "abc", 0).code == http::ETIMEDOUT && attempts() == 1);
    scenario(2);
    assert(http::recv(s, buf, 0) == -http::ETIMEDOUT && attempts() == 1);
    scenario(0);
    assert(http::send_all(s, "", 0).code == 0 && attempts() == 0);
    print("zero timeout allows one immediate attempt; empty sends need none");

    scenario(0);
    assert(http::deadline(9223372036854775807) == 9223372036854775807);
    assert(http::deadline(5) == 1005 && http::deadline(-1) == -1);
    print("large deadlines saturate without becoming unlimited");

    scenario(3);
    let c, e = http::connect("example.test", 80, 5);
    assert(c.fd == -1 && e.call == "connect" && e.code == http::ETIMEDOUT && attempts() == 1);
    print("address retries share the connection deadline");
}
