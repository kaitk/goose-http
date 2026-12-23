// http::write_fd to stdout: SIZE bytes, byte i being i % 251, then what it
// returned on stderr, which shows the process outlived a closed pipe.
import std;
import os;
import http from "../../";

fn main() {
    var v: u8[>..] = [];
    var size = 0;
    if env("SIZE", v) {
        let n, ok = parse_int(v);
        if ok { size = n; }
    }
    var data: u8[>..] = [];
    for i in size { data.push((i % 251) as! u8); }
    let r = http::write_fd(1, data);
    write_stderr(str("wrote ", r, "\n"));
}
