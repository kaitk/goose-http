// What an HTTP/3 connection does over time, in simulated time: each part calls
// h3_ready and h3_tick itself, on a UDP socket of its own, with a time it picks.
//
// Each part was a program of its own, and is one still but for its name: it runs
// on a thread of its own, whose globals are its own, one after another. Its
// name is printed first, and what it asserts ends the program.
import std;
import http from "../../";
import check from "../";
import tls from "github.com/kaitk/goose-tls@v0.0.12";
import parts.h3_update;
import parts.h3_limits;
import parts.h3_lost_reset;
import parts.h3_resets;
import parts.h3_stops;
import parts.h3_floods;
import parts.h3_wait_idle;

fn main() {
    print("h3_update");
    thread_wait(thread_spawn(h3_update::run));
    print("h3_limits");
    thread_wait(thread_spawn(h3_limits::run));
    print("h3_lost_reset");
    thread_wait(thread_spawn(h3_lost_reset::run));
    print("h3_resets");
    thread_wait(thread_spawn(h3_resets::run));
    print("h3_stops");
    thread_wait(thread_spawn(h3_stops::run));
    print("h3_floods");
    thread_wait(thread_spawn(h3_floods::run));
    print("h3_wait_idle");
    thread_wait(thread_spawn(h3_wait_idle::run));
}
