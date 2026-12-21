// http::raise_open_files: raises the soft limit to a need, as far as the hard
// limit, and never lowers it or the hard limit. Where no limit applies, as on
// Windows, every need gets i64's largest value.
import std;
import http from "../../";

extern fn test_limit_open_files(soft: i64, hard: i64) -> i32;
extern fn test_hard_open_files() -> i64;

fn main() {
    // The fixture's setrlimit fails only where there's no such limit; a hard
    // limit below 128 fails the test here.
    let set = test_limit_open_files(64, 128);
    assert(set == 0 || set == -http::ENOSYS);
    let limited = set == 0;
    fn expect(n: i64) -> i64 {
        return if limited { n } else { 0x7fffffffffffffff };
    }
    assert(http::raise_open_files(0) == expect(64));
    assert(http::raise_open_files(64) == expect(64));
    assert(http::raise_open_files(100) == expect(100));
    print("raised to the need: 100");
    assert(http::raise_open_files(80) == expect(100));
    assert(http::raise_open_files(0) == expect(100));
    print("never lowered: 100");
    assert(http::raise_open_files(1000) == expect(128));
    assert(http::raise_open_files(0x7fffffffffffffff) == expect(128));
    assert(!limited || test_hard_open_files() == 128);
    print("capped at the hard limit, which stays: 128");
    assert(http::raise_open_files(-1) == -http::EINVAL);
    assert(http::raise_open_files(0) == expect(128));
    print("a negative need: EINVAL, and the limit as it was");
}
