// Configurations that a loop refuses at its start, before it opens a listener.
// Without http.tls, which no_tls is about.
//
// Each part was a program of its own, and is one still but for its name: it runs
// on a thread of its own, whose globals are its own, one after another. Its
// name is printed first, and what it asserts ends the program.
import std;
import http from "../../";
import parts.max_queued;
import parts.memory_budget;
import parts.no_tls;
import parts.require_ring;

fn main() {
    print("max_queued");
    thread_wait(thread_spawn(max_queued::run));
    print("memory_budget");
    thread_wait(thread_spawn(memory_budget::run));
    print("no_tls");
    thread_wait(thread_spawn(no_tls::run));
    print("require_ring");
    thread_wait(thread_spawn(require_ring::run));
}
