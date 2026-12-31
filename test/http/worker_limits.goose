// Limits a worker works out for itself: how soon a flood of clients may cause
// another scan for a place (look_paid), HTTP/3's queue and connections under a
// budget (h3_budget), and that a loop starts with no charge of one that ran on
// its thread before (budget_blocked).
import std;
import http from "../../";
import tls from "github.com/kaitk/goose-tls@v0.0.12";
import http.quic;
import http.tls;
import http.h3;

let MIB: i64 = 1048576;

fn main() {
    // Each place given pays for a scan of 64 slots, and ROOM of them for any.
    print("a scan of 640 slots, after 9 places: ", http::look_paid(9, 640), ", after 10: ", http::look_paid(10, 640));
    print("of a million, after ROOM - 1: ", http::look_paid(http::ROOM - 1, 1000000), ", after ROOM: ", http::look_paid(http::ROOM, 1000000));

    let cfg = http::Config { workers: 1, max_conns: 10000, memory_budget: 64 * MIB, .. };
    assert(http::budget_blocked(cfg).code == 0);
    assert(http::charge_blocked(3) == -1 && http::blocked_held > 0 && http::oldest == 3);
    assert(http::budget_blocked(cfg).code == 0);
    print("a second loop starts with ", http::blocked_held, " held, ", if http::oldest < 0 { "none" } else { "one" }, " charged");
    assert(http::charge_blocked(3) == -1);
    print("and charges the slot again: ", http::blocked_held == http::BLOCKED_RESERVE);

    http::h3_budget(cfg);
    let queue = http::h3queue;
    let conns = http::h3max_conns;
    http::blocked_share = -1;
    http::h3_budget(cfg);
    print("without a budget: max_conns connections ", http::h3max_conns == 10000, ", and the whole queue ", http::h3queue == http::H3_QUEUE_MAX);
    print("under 64 MiB: fewer connections ", conns >= 1 && conns < 10000, ", and no longer a queue ", queue <= http::H3_QUEUE_MAX);
    http::blocked_share = 4 * MIB;
    http::h3_budget(cfg);
    print("under a share of 4 MiB: fewer still ", http::h3max_conns >= 1 && http::h3max_conns < conns, ", and a shorter one ", http::h3queue < http::H3_QUEUE_MAX);
}
