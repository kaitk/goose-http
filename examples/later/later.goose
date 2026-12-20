// An answer that waits for another thread: /primes/N counts the primes below
// N on a lane, so the worker goes on serving other requests meanwhile, and
// answers 504 if the count takes longer than 2 seconds. The lane's one thread
// takes every worker's jobs, one at a time.
//
//   curl localhost:8080/primes/1000000
import std;
import http from "../../";

// What a worker sends the lane: where to reply, and the job.
struct Job { reply: http::MailAddress, n: i64 }

let JOB: i32 = 1;
// The most bytes a job takes in the lane's box: its image
// (http::lane_send_value) is about 25.
let JOB_SIZE: i32 = 64;
let MAX_N = 10000000;

// Takes jobs until main stops the lane and every job queued before is taken,
// and mails each count to the exchange that asked.
thread_fn counter(box: http::Box) {
    var reply: u8[>..] = [];
    http::lane(box) { tag, bytes =>
        var j = Job { .. };
        // A job can wait in the box past its exchange's time limit: nothing
        // then waits for its answer, so it's skipped. A thread can't be
        // stopped from outside, so a job that once started runs to its end;
        // a long one would check mail_live between steps.
        if tag == JOB && http::mail_value(bytes, j) && http::mail_live(j.reply) {
            reply.clear();
            format(reply, primes_below(j.n), "\n");
            // STALE when the exchange has timed out or its client has gone:
            // nobody waits for this reply any more.
            http::mail_send(j.reply, 0, reply);
        }
    };
}

fn primes_below(n: i64) -> i64 {
    guard n > 2 else { return 0; }
    var composite: bool[>..] = [];
    composite.resize(n, false);
    var count = 0;
    for i in 2..n {
        guard !composite[i] else { continue; }
        count++;
        var k = i * i;
        while k < n {
            composite[k] = true;
            k += i;
        }
    }
    return count;
}

// The handler needs state for WAKE and TIMEOUT, though it keeps none.
thread_fn worker(cfg: http::Config, primes: http::Lane) {
    // A function of its own, since it returns early: a block's return would
    // return from worker, so it doesn't compile.
    let e = http::serve(cfg, false) { ev, st, out => handle(ev, out, primes); };
    guard e.code != 0 else { return; }
    http::report(e);
    exit(1);
}

fn handle(ev: http::Event, out: http::Reply, primes: const http::Lane&) {
    if ev.kind == http::REQUEST {
        var r = http::router(ev.req);
        if r.on("GET", "/primes/:n") {
            let n, ok = parse_int(r.param("n"));
            guard ok && n >= 0 && n <= MAX_N else { out.respond(404, "text/plain", ""); return; }
            // With no room to wait (Config.max_waiting), later says so at
            // once, and the job isn't sent.
            let job = Job { reply: out.later(2000), n: n };
            guard out.stream.waiting && http::lane_send_value(primes, JOB, job) == http::SENT else {
                out.respond(503, "text/plain", "busy\n");
                return;
            }
        } else {
            r.otherwise(out);
        }
    } else if ev.kind == http::WAKE {
        out.respond(200, "text/plain", ev.data);
    } else if ev.kind == http::TIMEOUT {
        out.respond(504, "text/plain", "timeout\n");
    }
}

fn main() {
    http::exit_on_error(http::stop_on_signals());
    // mail_slots and max_waiting turn waiting on: each worker's box holds 256
    // replies at once, and up to 1024 exchanges wait at once.
    let cfg = http::Config { port: 8080, mail_slots: 256, max_waiting: 1024, .. };
    let primes = http::lane_open(http::LaneConfig { slots: 256, size: JOB_SIZE, .. }, counter);
    print("listening on port ", cfg.port);
    http::run(cfg, primes, worker);
    // A flag in each box, not a message in a slot: a full box can't refuse it.
    http::lane_stop(primes);
}
