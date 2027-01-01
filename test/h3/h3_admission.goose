// Which HTTP/3 clients and packets a worker takes, in simulated time, as
// h3_simulated.
//
// Each part was a program of its own, and is one still but for its name: it runs
// on a thread of its own, whose globals are its own, one after another. Its
// name is printed first, and what it asserts ends the program.
import std;
import http from "../../";
import check from "../";
import tls from "github.com/kaitk/goose-tls@v0.0.12";
import parts.h3_retry;
import parts.h3_give_way;
import parts.h3_gaps;

fn main() {
    print("h3_retry");
    thread_wait(thread_spawn(h3_retry::run));
    print("h3_give_way");
    thread_wait(thread_spawn(h3_give_way::run));
    print("h3_gaps");
    thread_wait(thread_spawn(h3_gaps::run));
}
