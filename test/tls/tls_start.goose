// How TLS starts: tls_config's refused listeners, and acme_close's connections
// that end with their handshake. Windows lacks serve_epoll.
import std;
import os;
import http from "../../";
import check from "../";
import tls from "github.com/kaitk/goose-tls@v0.0.12";
import http.tls;
import parts.tls_config;
import parts.acme_close;

fn main() {
    print("tls_config");
    thread_wait(thread_spawn(tls_config::run));
    print("acme_close");
    thread_wait(thread_spawn(acme_close::run));
}
