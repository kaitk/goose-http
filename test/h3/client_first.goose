// with_client's checks with http.client imported before http.h3.
import std;
import http from "../../";
import tls from "github.com/kaitk/goose-tls@bf2d6f471fd79b9391834226e51a39e3b308cf2d";
import http.tls;
import http.client;
import http.h3;

fn main() {
    let cid = "12345678";
    let first = "a longer first DCID";
    let ci = http::h3conns.alloc_index(http::H3Conn { live: true, cid: http::h3_cid_of(cid),
                                                      odcid_key: http::h3_odcid_key(first), .. });
    http::h3conns[ci].odcid.append(first);
    http::h3by_cid.insert(http::h3_cid_of(cid), ci as i32);
    http::h3by_odcid.insert(http::h3_odcid_key(first), ci as i32);
    print("by its ID: ", http::h3_lookup(cid, false) == ci, ", by the client's first: ", http::h3_lookup(first, true) == ci);
    http::h3_free(ci);
    print("once freed: ", http::h3_lookup(cid, false), ", ", http::h3_lookup(first, true));

    var s = http::session();
    let r, e = http::get(s, "no URL");
    print("get: ", e.call);
    let r2, e2 = http::get(s, "http://localhost/") { req => http::header(req, "Host", "x"); };
    print("get with a field the session writes: ", e2.call);
    http::free(s);
}
