use super::*;
use config::Action::*;
use marmo_net::Endpoint;
use marmo_proto::{trojan, vless, vmess as vm};
use simple_dns::{CLASS, Name, Packet, Question, TYPE, rdata::RData};
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use tokio::io::{AsyncReadExt, AsyncWriteExt, duplex};

const YAML: &str = r#"
proxies:
  - {name: first, type: trojan, server: localhost, port: 443, password: local-demo}
  - {name: second, type: vless, server: localhost, port: 443, uuid: 11111111-1111-4111-8111-111111111111, tls: true}
  - {name: incompatible, type: vless, server: localhost, port: 443, flow: xtls-rprx-vision, reality-opts: {}, tls: true}
proxy-groups:
  - {name: group, type: select, proxies: [nested, DIRECT]}
  - {name: nested, type: url-test, proxies: [incompatible, second]}
rules:
  - DOMAIN,bad.example.org,REJECT
  - DOMAIN-SUFFIX,example.org,group
  - IP-CIDR,10.0.0.0/8,first,no-resolve
  - IP-CIDR6,fc00::/7,REJECT
  - MATCH,DIRECT
"#;
fn profile() -> Profile {
    Profile::parse(YAML).unwrap()
}
#[test]
fn order_and_domain_boundaries() {
    let r = profile().compile(&Input::default()).unwrap();
    assert_eq!(r.route("bad.example.org", 443), Reject);
    assert_eq!(r.route("example.org", 80), Proxy(1));
    assert_eq!(r.route("foo.example.org", 443), Proxy(1));
    assert_eq!(r.route("notexample.org", 443), Direct);
    assert_eq!(r.route("10.2.3.4", 80), Proxy(0));
    assert_eq!(r.route("fd11::2", 80), Reject);
}
#[test]
fn explicit_global_and_invalid_selection() {
    let mut i = Input {
        global: true,
        selected: "second".into(),
        ..Default::default()
    };
    assert_eq!(
        profile().compile(&i).unwrap().route("unmatched.com", 80),
        Proxy(1)
    );
    i.selected = "incompatible".into();
    assert!(profile().compile(&i).is_err());
}
#[test]
fn missing_sets_and_cycles_never_fall_through() {
    for (a, b) in [
        ("MATCH,DIRECT", "RULE-SET,missing,group\n  - MATCH,DIRECT"),
        ("[incompatible, second]", "[group]"),
        ("MATCH,DIRECT", "GEOIP,CN,DIRECT"),
        ("MATCH,DIRECT", "MATCH,missing"),
    ] {
        assert!(
            Profile::parse(&YAML.replace(a, b))
                .unwrap()
                .compile(&Input::default())
                .is_err()
        );
    }
}
#[test]
fn rule_set_matching() {
    let raw=YAML.replace("MATCH,DIRECT","RULE-SET,test,first\n  - MATCH,DIRECT\nrule-providers:\n  test: {behavior: domain, url: 'https://example.org'}");
    let mut input = Input::default();
    input.sets.insert(
        "test".into(),
        "payload: ['+.a.test','x.test','*.y.test']".into(),
    );
    let r = Profile::parse(&raw).unwrap().compile(&input).unwrap();
    for h in ["a.test", "b.a.test", "x.test", "a.y.test"] {
        assert_eq!(r.route(h, 80), Proxy(0))
    }
    for h in ["aa.test", "b.x.test", "y.test"] {
        assert_eq!(r.route(h, 80), Direct)
    }
}
fn query(kind: TYPE) -> Vec<u8> {
    let mut q = Packet::new_query(42);
    q.questions.push(Question::new(
        Name::new("Example.org").unwrap(),
        kind.into(),
        CLASS::IN.into(),
        false,
    ));
    q.build_bytes_vec().unwrap()
}
#[test]
fn fake_dns_reversible_and_invalid_rejected() {
    let mut dns = engine::Dns::default();
    assert!(dns.host("198.18.0.1".parse().unwrap()).is_err());
    assert!(dns.answer(&[0, 1]).is_err());
    for kind in [TYPE::A, TYPE::AAAA] {
        let bytes = dns.answer(&query(kind)).unwrap();
        let p = Packet::parse(&bytes).unwrap();
        let ip = match &p.answers[0].rdata {
            RData::A(a) => std::net::IpAddr::V4(a.address.into()),
            RData::AAAA(a) => std::net::IpAddr::V6(a.address.into()),
            _ => panic!(),
        };
        assert_eq!(dns.host(ip).unwrap(), "example.org");
    }
}
#[tokio::test]
async fn raw_ipv4_tun_to_dns_and_back() {
    let (mut peer, tun) = duplex(4096);
    let e = engine::Engine::new(profile().compile(&Input::default()).unwrap());
    let task = tokio::spawn(e.clone().run(tun));
    let mut packet = vec![];
    etherparse::PacketBuilder::ipv4([10, 79, 0, 1], [10, 79, 0, 2], 64)
        .udp(50000, 53)
        .write(&mut packet, &query(TYPE::A))
        .unwrap();
    peer.write_all(&packet).await.unwrap();
    let mut buf = [0; 1500];
    let n = tokio::time::timeout(Duration::from_secs(3), peer.read(&mut buf))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(&buf[12..20], &[10, 79, 0, 2, 10, 79, 0, 1]);
    assert_eq!(u16::from_be_bytes([buf[22], buf[23]]), 50000);
    let dns = Packet::parse(&buf[28..n]).unwrap();
    assert_eq!(dns.id(), 42);
    assert_eq!(dns.answers.len(), 1);
    e.router
        .apply(config::Choice {
            global: true,
            selected: "first".into(),
            ..Default::default()
        })
        .unwrap();
    peer.write_all(&packet).await.unwrap();
    let mut next = [0; 1500];
    let count = tokio::time::timeout(Duration::from_secs(2), peer.read(&mut next))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(&next[28..count], &buf[28..n]);
    task.abort();
}
#[tokio::test]
async fn local_vless_and_trojan_echo() {
    let p = profile();
    let dst = Endpoint::parse("example.org:443").unwrap();
    for (i, node) in p.proxies[..2].iter().enumerate() {
        let (wire, mut srv) = duplex(4096);
        let mut stream = transport::handshake(Box::new(wire), node, &dst, false)
            .await
            .unwrap();
        let mut h = [0; 512];
        let n = srv.read(&mut h).await.unwrap();
        if i == 0 {
            let trojan::RequestProgress::Complete(req) =
                trojan::request_progress(&h[trojan::AUTH_PREFIX_LEN..n])
            else {
                panic!()
            };
            assert_eq!(req.target, dst);
        } else {
            let vless::RequestProgress::Complete(req) = vless::request_progress(&h[..n]) else {
                panic!()
            };
            assert_eq!(req.target, dst);
            srv.write_all(&[0, 1, 0]).await.unwrap();
        }
        stream.write_all(b"ping").await.unwrap();
        let mut buf = [0; 4];
        srv.read_exact(&mut buf).await.unwrap();
        assert_eq!(&buf, b"ping");
        srv.write_all(b"pong").await.unwrap();
        stream.read_exact(&mut buf).await.unwrap();
        assert_eq!(&buf, b"pong");
    }
}
#[tokio::test]
async fn vmess_frames_both_directions() {
    let mut node = profile().proxies.remove(1);
    node.kind = "vmess".into();
    let target = Endpoint::parse("example.org:443").unwrap();
    let (wire, mut server) = duplex(65536);
    let mut app = transport::handshake(Box::new(wire), &node, &target, false)
        .await
        .unwrap();
    let mut buf = [0; 1024];
    let n = server.read(&mut buf).await.unwrap();
    let key = vm::CmdKey::derive(&vless::Uuid::parse(&node.uuid).unwrap());
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_secs();
    let vm::RequestProgress::Complete(r) = vm::request_progress(&buf[..n], &key, now) else {
        panic!()
    };
    assert_eq!(r.target, target);
    app.write_all(b"hello").await.unwrap();
    let mut dec = vm::ChunkDecoder::new(r.security, &r.body_key, &r.body_iv, r.option);
    let n = server.read(&mut buf).await.unwrap();
    let vm::ChunkProgress::Complete { data, .. } = dec.progress(&buf[..n]).unwrap() else {
        panic!()
    };
    assert_eq!(data, b"hello");
    let n = vm::encode_response(&r, &mut buf).unwrap();
    let (k, iv) = vm::response_keys(&r.body_key, &r.body_iv);
    let mut enc = vm::ChunkEncoder::new(r.security, &k, &iv, r.option, [0; 64]);
    let mut frame = vec![];
    enc.encode(b"world", &mut frame).unwrap();
    server.write_all(&buf[..n]).await.unwrap();
    server.write_all(&frame).await.unwrap();
    app.read_exact(&mut buf[..5]).await.unwrap();
    assert_eq!(&buf[..5], b"world");
}

#[tokio::test]
async fn websocket_upgrade_and_binary_echo() {
    use futures_util::{SinkExt, StreamExt};
    let mut n = profile().proxies.remove(0);
    n.ws_opts.path = "/tunnel".into();
    n.ws_opts
        .headers
        .insert("Host".into(), "example.org".into());
    let (client, server) = duplex(8192);
    let task = tokio::spawn(async move {
        let mut socket = tokio_tungstenite::accept_async(server).await.unwrap();
        let data = socket.next().await.unwrap().unwrap();
        assert!(data.is_binary());
        socket.send(data).await.unwrap();
    });
    let mut stream = transport::websocket(Box::new(client), &n).await.unwrap();
    stream.write_all(b"ping").await.unwrap();
    let mut buf = [0; 4];
    stream.read_exact(&mut buf).await.unwrap();
    assert_eq!(&buf, b"ping");
    task.await.unwrap();
}
#[tokio::test]
async fn udp_boundaries_and_split_frames() {
    for trojan_mode in [true, false] {
        let (mut a, b) = duplex(4096);
        let (c, mut d) = duplex(4096);
        let dst = Endpoint::parse("example.org:443").unwrap();
        let task =
            tokio::spawn(
                async move { transport::datagrams(b, Box::new(c), &dst, trojan_mode).await },
            );
        a.write_all(b"packet").await.unwrap();
        let mut header = [0; 512];
        let size = if trojan_mode {
            trojan::encode_udp_header(&Endpoint::parse("example.org:443").unwrap(), 6, &mut header)
                .unwrap()
        } else {
            header[1] = 6;
            2
        };
        let mut wire = vec![0; size + 6];
        d.read_exact(&mut wire).await.unwrap();
        assert_eq!(&wire[..size], &header[..size]);
        d.write_all(&wire[..1]).await.unwrap();
        tokio::task::yield_now().await;
        d.write_all(&wire[1..]).await.unwrap();
        let mut res = [0; 6];
        a.read_exact(&mut res).await.unwrap();
        assert_eq!(&res, b"packet");
        task.abort();
    }
}
#[tokio::test]
async fn ipv4_tun_direct_udp_loopback() {
    let server = tokio::net::UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let port = server.local_addr().unwrap().port();
    let (mut peer, tun) = duplex(4096);
    let e = engine::Engine::new(profile().compile(&Input::default()).unwrap());
    let task = tokio::spawn(e.clone().run(tun));
    let mut packet = vec![];
    etherparse::PacketBuilder::ipv4([10, 79, 0, 1], [127, 0, 0, 1], 64)
        .udp(50000, port)
        .write(&mut packet, b"hello")
        .unwrap();
    peer.write_all(&packet).await.unwrap();
    let mut buf = [0; 1500];
    let (n, from) = tokio::time::timeout(Duration::from_secs(3), server.recv_from(&mut buf))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(&buf[..n], b"hello");
    e.router
        .apply(config::Choice {
            picks: [("group".into(), "DIRECT".into())].into(),
            ..Default::default()
        })
        .unwrap();
    server.send_to(b"response", from).await.unwrap();
    let n = tokio::time::timeout(Duration::from_secs(3), peer.read(&mut buf))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(&buf[28..n], b"response");
    e.router
        .apply(config::Choice {
            global: true,
            selected: "first".into(),
            ..Default::default()
        })
        .unwrap();
    tokio::time::sleep(Duration::from_millis(50)).await;
    server.send_to(b"stale", from).await.unwrap();
    assert!(
        tokio::time::timeout(Duration::from_millis(200), peer.read(&mut buf))
            .await
            .is_err()
    );
    task.abort();
}

fn routing(kind: &str) -> Router {
    let yaml=YAML.replace("url-test, proxies: [incompatible, second]",&format!("{kind}, url: 'https://example.org/', tolerance: 20, lazy: true, proxies: [first, second]"))
        .replace("MATCH,DIRECT","DOMAIN,other.test,independent\n  - MATCH,DIRECT")
        .replace("rules:","  - {name: independent, type: select, proxies: [first, second]}\nrules:");
    Profile::parse(&yaml)
        .unwrap()
        .compile(&Input {
            selected: "second".into(),
            ..Default::default()
        })
        .unwrap()
}
fn pick(g: &str, n: &str) -> config::Choice {
    config::Choice {
        picks: [(g.to_string(), n.to_string())].into(),
        ..Default::default()
    }
}
#[test]
fn independent_live_groups_and_mode_restore() {
    let r = routing("url-test");
    assert_eq!(r.route("example.org", 443), Proxy(0));
    let mut c = pick("nested", "second");
    r.apply(c.clone()).unwrap();
    assert_eq!(r.route("example.org", 443), Proxy(1));
    assert_eq!(r.route("bad.example.org", 443), Reject);
    assert_eq!(r.route("10.0.0.1", 443), Proxy(0));
    assert_eq!(r.route("other.test", 443), Proxy(0));
    c.global = true;
    c.selected = "first".into();
    r.apply(c.clone()).unwrap();
    assert_eq!(r.route("example.org", 443), Proxy(0));
    c.global = false;
    c.direct = true;
    r.apply(c.clone()).unwrap();
    assert_eq!(r.route("example.org", 443), Direct);
    c.direct = false;
    r.apply(c).unwrap();
    assert_eq!(r.route("example.org", 443), Proxy(1));
    r.apply(pick("group", "DIRECT")).unwrap();
    assert_eq!(r.route("example.org", 443), Direct);
    assert!(r.probes(false, &mut Default::default()).is_empty());
}
#[test]
fn bad_switch_never_replaces_live_state() {
    let r = routing("url-test");
    let watch = r.state.subscribe();
    for c in [
        pick("group", "first"),
        pick("missing", "second"),
        pick("nested", "incompatible"),
    ] {
        assert!(r.apply(c).is_err());
        assert_eq!(r.route("example.org", 443), Proxy(0));
        assert!(!watch.has_changed().unwrap());
    }
    let r = Profile::parse(&YAML.replace("[incompatible, second]", "[second, group]"))
        .unwrap()
        .compile(&Input::default())
        .unwrap();
    assert!(r.apply(pick("nested", "group")).is_err());
}
#[test]
fn automatic_tolerance_fallback_and_manual_priority() {
    for kind in ["url-test", "fallback"] {
        let r = routing(kind);
        let update = |a, b| {
            r.measured(
                [(
                    "nested".into(),
                    [("first".into(), a), ("second".into(), b)].into(),
                )]
                .into(),
            )
            .unwrap()
        };
        update(50, 40);
        assert_eq!(r.route("example.org", 80), Proxy(0));
        update(200, 40);
        assert_eq!(
            r.route("example.org", 80),
            if kind == "url-test" {
                Proxy(1)
            } else {
                Proxy(0)
            }
        );
        update(-1, 80);
        assert_eq!(r.route("example.org", 80), Proxy(1));
        r.apply(pick("nested", "first")).unwrap();
        update(-1, 90);
        assert_eq!(r.route("example.org", 80), Proxy(0));
        r.apply(Default::default()).unwrap();
        assert_eq!(r.route("example.org", 80), Proxy(1));
    }
}
#[test]
fn incomplete_rules_block_return_from_global() {
    let r = Profile::parse(&YAML.replace("MATCH,DIRECT", "RULE-SET,x,group\n  - MATCH,DIRECT"))
        .unwrap()
        .compile(&Input {
            global: true,
            selected: "first".into(),
            ..Default::default()
        })
        .unwrap();
    assert!(r.apply(Default::default()).is_err());
    assert_eq!(r.route("example.org", 443), Proxy(0));
}
