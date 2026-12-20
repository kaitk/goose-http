// A lane's block can't return out of http::lane, which would end its thread.
// error: job_must_not_return_out_of_lane
import http from "../../";

thread_fn worker(box: http::Box) {
    http::lane(box) { tag, bytes =>
        if bytes.len == 0 { return; }
        http::write_stderr(bytes);
    };
}

fn main() { http::lane_stop(http::lane_open(http::LaneConfig { .. }, worker)); }
