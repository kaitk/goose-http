// The benchmark server with the TLS listener (https.goose), served with
// http::serve_epoll unless LOOP says otherwise: epoll on Linux, kqueue on
// macOS; with LOOP=uring, http::serve. This root declares goose-tls, and
// builds with OpenSSL; server_epoll.goose is the same server without TLS,
// which doesn't map it.
import http from "../";
import compress from "github.com/kaitk/goose-compress@v0.1.8";
import tls from "github.com/kaitk/goose-tls@b55ecfd414ff4fc7a75abab62f3ddce43b6ab232";
import hash from "github.com/kaitk/goose-hash@v0.0.10";
import app;
import https;

fn main() { run("epoll", tls_listener, tls_workers); }
