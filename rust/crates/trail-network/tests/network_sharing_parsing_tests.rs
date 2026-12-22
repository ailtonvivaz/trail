use trail_network::{NetworkSharingDomains, NetworkSharingRequest, NetworkSharingResponse, NetworkSharingTarget};

#[test]
fn a_domain_is_the_host_name_in_what_the_person_typed() {
    let cases: &[(&str, Option<&str>)] = &[
        ("hml.example.com", Some("hml.example.com")),
        ("  https://HML.Example.com:8443/path?a=1 ", Some("hml.example.com")),
        ("*.example.com.", Some("*.example.com")),
        ("https://HML-*.Example.com/x", Some("hml-*.example.com")),
        ("*-api.example.com", Some("*-api.example.com")),
        ("*", None),
        ("*.com", None),
        ("example.*", None),
        ("*.*.com", None),
        ("a*b*.example.com", Some("a*b*.example.com")),
        ("ex**ample.com", None),
        ("ex**.example.com", Some("ex**.example.com")),
        ("a?.example.com", None),
        ("[a].example.com", None),
        ("localhost", None),
        ("192.0.2.10", None),
        ("", None),
        ("a..b", None),
        ("-a.example.com", None),
        ("exa mple.com", None),
        ("example.com\"];alert(1)", None),
    ];
    for (text, domain) in cases {
        assert_eq!(NetworkSharingDomains::normalized(text).as_deref(), *domain, "{text:?}");
    }
}

#[test]
fn an_entry_covers_what_its_pattern_says_and_nothing_that_only_ends_alike() {
    let cases: &[(&str, &str, bool)] = &[
        ("example.com", "example.com", true),
        ("example.com", "EXAMPLE.com.", true),
        ("example.com", "api.example.com", false),
        ("example.com", "badexample.com", false),
        ("*.example.com", "api.example.com", true),
        ("*.example.com", "a.b.example.com", true),
        ("*.example.com", "example.com", false),
        ("*.example.com", ".example.com", false),
        ("*.example.com", "api.example.com.evil.test", false),
        ("*.example.com", "badexample.com", false),
        ("hml-*.example.com", "hml-api.example.com", true),
        ("hml-*.example.com", "hml-.example.com", false),
        ("hml-*.example.com", "hml-a.b.example.com", true),
        ("hml-*.example.com", "hom-api.example.com", false),
        ("hml-*.example.com", "xhml-api.example.com", false),
        ("hml-*.example.com", "hml-api.example.com.evil.test", false),
        ("*-api.example.com", "x-api.example.com", true),
        ("*-api.example.com", "x-api.example.com.evil.test", false),
        ("*-api.example.com", "evil.test/x-api.example.com", false),
        ("*-api.example.com", "-api.example.com", false),
        ("*-api.example.com", "x-api.example.com?a.example.com", false),
        ("*-api.example.com", "x_api.example.com", false),
        ("a*b*c.example.com", "abc.example.com", true),
        ("a*b*c.example.com", "axxbxxc.example.com", true),
        ("a*b*c.example.com", "acb.example.com", false),
        ("a*b*c.example.com", "ab.example.com", false),
        ("a*a.example.com", "a.example.com", false),
        ("a*a.example.com", "aa.example.com", true),
        ("hml-api.example.com", "hml-api.example.com", true),
        ("hml-api.example.com", "x.hml-api.example.com", false),
        ("*.example.com", "a..example.com", false),
        ("ex**.example.com", "exa.example.com", true),
        ("*.example.com", "a b.example.com", false),
    ];
    for (entry, host, covered) in cases {
        assert_eq!(NetworkSharingDomains::cover(host, &[(*entry).to_owned()]), *covered, "{entry} {host}");
    }
}

#[test]
fn the_proxy_file_lists_the_domains_and_never_falls_back_to_a_direct_connection() {
    let domains = vec!["example.com".to_owned(), "*.example.com".to_owned()];
    let file = String::from_utf8(NetworkSharingResponse::proxy_file(&domains, "192.0.2.1", 7412)).unwrap();

    assert!(file.contains("Content-Type: application/x-ns-proxy-autoconfig"));
    assert!(file.contains(r#"var domains = ["example.com", "*.example.com"];"#));
    assert!(file.contains(r#"return "PROXY 192.0.2.1:7412";"#));
    assert!(!file.contains("; DIRECT"));
}

fn request(head: &str) -> NetworkSharingRequest {
    NetworkSharingRequest::parse(head.as_bytes()).expect("a usable head")
}

#[test]
fn connect_asks_for_a_tunnel_an_absolute_url_is_forwarded_and_a_path_is_for_this_mac() {
    assert_eq!(
        request("CONNECT api.example.com:8443 HTTP/1.1\r\nHost: x").target,
        NetworkSharingTarget::Tunnel { host: "api.example.com".to_owned(), port: 8443 }
    );
    assert_eq!(
        request("GET /add/abc?x=1 HTTP/1.1\r\nHost: x").target,
        NetworkSharingTarget::Local { path: "/add/abc".to_owned() }
    );
    let forward =
        request("GET http://api.example.com/a?b=1 HTTP/1.1\r\nHost: api.example.com\r\nProxy-Connection: keep-alive");
    assert_eq!(
        forward.target,
        NetworkSharingTarget::Forward {
            host: "api.example.com".to_owned(),
            port: 80,
            head: b"GET /a?b=1 HTTP/1.1\r\nHost: api.example.com\r\nConnection: close\r\n\r\n".to_vec(),
        }
    );
}

#[test]
fn a_forwarded_request_names_the_server_of_its_url_whatever_its_host_field_says() {
    let forward =
        request("GET http://api.example.com:8080/ HTTP/1.1\r\nHost: other.test\r\nAccept: */*\r\nhost: b.test");
    assert_eq!(
        forward.target,
        NetworkSharingTarget::Forward {
            host: "api.example.com".to_owned(),
            port: 8080,
            head: b"GET / HTTP/1.1\r\nHost: api.example.com:8080\r\nAccept: */*\r\nConnection: close\r\n\r\n".to_vec(),
        }
    );
}

#[test]
fn a_head_that_is_not_a_usable_http_1_request_is_refused() {
    // The system would cut some of these names and connect to 10.0.0.5.
    for head in [
        "",
        "GET",
        "GET / HTTP/2",
        "CONNECT [::1]:443 HTTP/1.1",
        "CONNECT host:99999 HTTP/1.1",
        "GET http://user\u{40}example.com/ HTTP/1.1",
        "GET ftp://example.com/ HTTP/1.1",
        "CONNECT 10.0.0.5\0.example.com:443 HTTP/1.1",
        "GET http://10.0.0.5\0.example.com/ HTTP/1.1",
        "CONNECT 10.0.0.5#.example.com:443 HTTP/1.1",
        "CONNECT 10.0.0.5%a.example.com:443 HTTP/1.1",
        "CONNECT a..example.com:443 HTTP/1.1",
        "CONNECT .:443 HTTP/1.1",
        "GET http://example.com/ HTTP/1.1\r\nX: a\nHost: other.test",
        "GET http://example.com/ HTTP/1.1\r\nX: a\0",
    ] {
        assert_eq!(NetworkSharingRequest::parse(head.as_bytes()), None, "{head:?}");
    }
}
