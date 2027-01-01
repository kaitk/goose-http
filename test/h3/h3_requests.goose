// HTTP/3's requests and responses, from frames given to a connection that has
// no socket.
//
// Each part was a program of its own, and is one still but for its name: it runs
// on a thread of its own, whose globals are its own, one after another. Its
// name is printed first, and what it asserts ends the program.
import std;
import http from "../../";
import tls from "github.com/kaitk/goose-tls@v0.0.12";
import parts.field_sections;
import parts.request_trailers;
import parts.response_trailers;
import parts.unknown_length;
import parts.gather_budget;

fn main() {
    print("field_sections");
    thread_wait(thread_spawn(field_sections::run));
    print("request_trailers");
    thread_wait(thread_spawn(request_trailers::run));
    print("response_trailers");
    thread_wait(thread_spawn(response_trailers::run));
    print("unknown_length");
    thread_wait(thread_spawn(unknown_length::run));
    print("gather_budget");
    thread_wait(thread_spawn(gather_budget::run));
}
