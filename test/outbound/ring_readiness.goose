// The emulated ring's outbound registrations, including completions that
// become stale after the kernel reports them and before the loop consumes them.
import std;
extern fn readiness_regression() -> i32 = "readiness_regression";
fn main() {
    assert(readiness_regression() == 1);
    print("emulated outbound readiness, cancellation, fd reuse and teardown");
}
