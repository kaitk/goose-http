// http::raise_open_files: raises the soft limit to a need, as far as the hard
// limit, and never lowers it or the hard limit. The limits come from the hard
// limit the test starts under, so that a low one, as from prlimit, still
// leaves room. Where no limit applies, as on Windows, every need gets i64's
// largest value.
import std;
import http from "../../";

extern fn test_limit_open_files(soft: i64, hard: i64) -> i32;
extern fn test_hard_open_files() -> i64;

fn main() {
    let start = test_hard_open_files();
    let limited = start != -http::ENOSYS;
    let top = if limited { min(start, 256) } else { 256 };
    let low = top / 4;
    let high = top / 2;
    let mid = (low + high) / 2;
    if limited {
        assert(start > 0 && test_limit_open_files(low, high) == 0);
    }
    fn expect(n: i64) -> i64 {
        return if limited { n } else { 0x7fffffffffffffff };
    }
    assert(http::raise_open_files(0) == expect(low));
    assert(http::raise_open_files(low) == expect(low));
    assert(http::raise_open_files(mid) == expect(mid));
    print("raised to the need");
    assert(http::raise_open_files(low + 1) == expect(mid));
    assert(http::raise_open_files(0) == expect(mid));
    print("never lowered");
    assert(http::raise_open_files(high * 8) == expect(high));
    assert(http::raise_open_files(0x7fffffffffffffff) == expect(high));
    assert(!limited || test_hard_open_files() == high);
    print("capped at the hard limit, which stays");
    assert(http::raise_open_files(-1) == -http::EINVAL);
    assert(http::raise_open_files(0) == expect(high));
    print("a negative need: EINVAL, and the limit as it was");
}
