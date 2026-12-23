// http::stops counts the stops that have run, from any thread, and
// http::cgroup_limit is a cgroup v2 memory.max in bytes, or -1 where there's
// none: either may hold where the tests run.
import std;
import http from "../../";

thread_fn stopper(n: i64) { http::stop(); }

fn main() {
    let before = http::stops();
    http::stop();
    assert(http::stops() == before + 1);
    let t = thread_spawn(stopper, 0);
    thread_wait(t);
    assert(http::stops() == before + 2);
    print("stops: one more for each stop, from any thread");

    let limit = http::cgroup_limit();
    assert(limit >= -1);
    print("cgroup_limit: -1 or a number of bytes");
}
