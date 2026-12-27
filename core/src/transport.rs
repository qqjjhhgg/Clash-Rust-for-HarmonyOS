use crate::config::Node;
use anyhow::{Result, bail, ensure};
use futures_util::{SinkExt, StreamExt};
use marmo_net::Endpoint;
use marmo_proto::{trojan, vless, vmess as vm};
use std::{
    sync::Arc,
    time::{SystemTime, UNIX_EPOCH},
};
use tokio::{
    io::{self, AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt},
    net::TcpStream,
};
use tokio_rustls::{
    TlsConnector,
    rustls::{ClientConfig, RootCertStore, pki_types::ServerName},
};
use tokio_tungstenite::{
    client_async,
    tungstenite::{Message, client::IntoClientRequest},
};

pub trait Duplex: AsyncRead + AsyncWrite + Unpin + Send {}
impl<T: AsyncRead + AsyncWrite + Unpin + Send> Duplex for T {}
pub type Stream = Box<dyn Duplex>;
pub fn authority(host: &str, port: u16) -> String {
    if host.contains(':') {
        format!("[{host}]:{port}")
    } else {
        format!("{host}:{port}")
    }
}
pub struct Outbound {
    tls: TlsConnector,
    pub(crate) hy: Vec<Option<rsteria2::ReconnectableClient>>,
}
impl Outbound {
    pub fn new(nodes: &[Node]) -> Self {
        let roots = RootCertStore::from_iter(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
        let config = ClientConfig::builder_with_provider(Arc::new(
            tokio_rustls::rustls::crypto::ring::default_provider(),
        ))
        .with_safe_default_protocol_versions()
        .expect("ring TLS versions")
        .with_root_certificates(roots)
        .with_no_client_auth();
        let hy = nodes
            .iter()
            .map(|n| {
                if !n.supported() || !matches!(n.kind.as_str(), "hysteria2" | "hy2") {
                    return None;
                }
                Some(rsteria2::ReconnectableClient::new(rsteria2::Config {
                    server_addr: authority(&n.server, n.port),
                    server_name: n.sni().into(),
                    auth: n.password.clone(),
                    obfs_password: n.obfs_password.clone(),
                    insecure: false,
                    ..Default::default()
                }))
            })
            .collect();
        Self {
            tls: TlsConnector::from(Arc::new(config)),
            hy,
        }
    }
    pub async fn dial(
        &self,
        i: usize,
        n: &Node,
        host: &str,
        port: u16,
        udp: bool,
    ) -> Result<Stream> {
        ensure!(n.supported(), "unsupported node");
        let dest = authority(host, port);
        if let Some(client) = &self.hy[i] {
            return Ok(Box::new(client.tcp_connect(&dest).await?));
        }
        let target = Endpoint::parse(&dest)?;
        let tcp = TcpStream::connect((n.server.as_str(), n.port)).await?;
        tcp.set_nodelay(true)?;
        let tls = self
            .tls
            .connect(ServerName::try_from(n.sni().to_owned())?, tcp)
            .await?;
        let stream: Stream = if n.network == "ws" {
            websocket(Box::new(tls), n).await?
        } else {
            Box::new(tls)
        };
        handshake(stream, n, &target, udp).await
    }
}
pub(crate) async fn websocket(inner: Stream, n: &Node) -> Result<Stream> {
    let opts = &n.ws_opts;
    let path = if opts.path.is_empty() {
        "/"
    } else {
        &opts.path
    };
    ensure!(path.starts_with('/'), "invalid path");
    let mut req = format!("wss://{}{path}", authority(n.sni(), n.port)).into_client_request()?;
    for (k, v) in &opts.headers {
        let name = tokio_tungstenite::tungstenite::http::HeaderName::from_bytes(k.as_bytes())?;
        req.headers_mut().insert(name, v.parse()?);
    }
    let (mut ws, _) = client_async(req, inner).await?;
    let (front, mut back) = io::duplex(65536);
    tokio::spawn(async move {
        let mut buf = [0; 16384];
        loop {
            tokio::select! {
                r=back.read(&mut buf)=>match r{
                    Ok(0)|Err(_)=>{let _=ws.close(None).await;break},
                    Ok(n)=>if ws.send(Message::Binary(buf[..n].to_vec().into())).await.is_err(){break}
                },
                msg=ws.next()=>match msg{
                    Some(Ok(Message::Binary(b)))=>if back.write_all(&b).await.is_err(){break},
                    Some(Ok(Message::Ping(_)))=>if ws.flush().await.is_err(){break},
                    Some(Ok(Message::Pong(_)))=>{},
                    _=>break
                }
            }
        }
    });
    Ok(Box::new(front))
}
pub(crate) async fn handshake(
    mut wire: Stream,
    n: &Node,
    target: &Endpoint,
    udp: bool,
) -> Result<Stream> {
    let mut header = [0; 512];
    match n.kind.as_str() {
        "trojan" => {
            let len = trojan::encode_request_header(
                &trojan::PasswordHash::derive(&n.password),
                target,
                if udp {
                    trojan::COMMAND_UDP_ASSOCIATE
                } else {
                    trojan::COMMAND_CONNECT
                },
                &mut header,
            )?;
            wire.write_all(&header[..len]).await?;
            Ok(wire)
        }
        "vless" => {
            let len = vless::encode_request(
                &vless::Uuid::parse(&n.uuid)?,
                target,
                if udp {
                    vless::COMMAND_UDP
                } else {
                    vless::COMMAND_TCP
                },
                &mut header,
            )?;
            wire.write_all(&header[..len]).await?;
            let (front, back) = io::duplex(65536);
            tokio::spawn(async move {
                let (mut r, mut w) = io::split(wire);
                let (mut tx, mut rx) = io::split(back);
                let up = async {
                    io::copy(&mut tx, &mut w).await?;
                    w.shutdown().await
                };
                let down = async {
                    let mut h = [0; 2];
                    r.read_exact(&mut h).await?;
                    if h[0] != 0 {
                        return Err(io::Error::other("VLESS response"));
                    }
                    r.read_exact(&mut [0; 255][..h[1] as usize]).await?;
                    io::copy(&mut r, &mut rx).await?;
                    rx.shutdown().await
                };
                let _ = tokio::try_join!(up, down);
            });
            Ok(Box::new(front))
        }
        "vmess" => {
            let key = vm::CmdKey::derive(&vless::Uuid::parse(&n.uuid)?);
            let t = SystemTime::now().duration_since(UNIX_EPOCH)?.as_secs();
            let secrets = vm::RequestSecrets {
                body_iv: rand::random(),
                body_key: rand::random(),
                response_auth: rand::random(),
                auth_rand: rand::random(),
                connection_nonce: rand::random(),
            };
            let spec = vm::RequestSpec {
                target,
                command: if udp {
                    vm::COMMAND_UDP
                } else {
                    vm::COMMAND_TCP
                },
                security: vm::Security::Aes128Gcm,
                timestamp: t,
                padding: &[],
                secrets: &secrets,
            };
            let len = vm::encode_request(&key, &spec, &mut header)?;
            let vm::RequestProgress::Complete(req) = vm::request_progress(&header[..len], &key, t)
            else {
                bail!("VMess header")
            };
            wire.write_all(&header[..len]).await?;
            let (front, back) = io::duplex(65536);
            tokio::spawn(async move {
                let _ = vmess_pump(wire, back, req).await;
            });
            Ok(Box::new(front))
        }
        _ => bail!("unsupported transport"),
    }
}
async fn vmess_pump(wire: Stream, app: io::DuplexStream, req: vm::Request) -> Result<()> {
    let (mut r, mut w) = io::split(wire);
    let (mut tx, mut rx) = io::split(app);
    let (key, iv) = vm::response_keys(&req.body_key, &req.body_iv);
    let mut dec = vm::ChunkDecoder::new(req.security, &key, &iv, req.option);
    let mut pad = [0; 64];
    rand::Rng::fill(&mut rand::rng(), &mut pad[..]);
    let mut enc = vm::ChunkEncoder::new(req.security, &req.body_key, &req.body_iv, req.option, pad);
    let up = async {
        let mut out = Vec::new();
        let mut buf = [0; vm::CHUNK_PLAINTEXT_MAX];
        loop {
            let n = if req.command == vm::COMMAND_UDP {
                let len = tx.read_u16().await? as usize;
                ensure!(len <= buf.len(), "datagram too large");
                tx.read_exact(&mut buf[..len]).await?;
                len
            } else {
                tx.read(&mut buf).await?
            };
            out.clear();
            enc.encode(&buf[..n], &mut out)?;
            w.write_all(&out).await?;
            if n == 0 {
                break;
            }
        }
        Ok::<_, anyhow::Error>(())
    };
    let down = async {
        let mut pending = Vec::new();
        let mut first = true;
        loop {
            if first {
                match vm::response_progress(&pending, &req) {
                    vm::ResponseProgress::Complete { consumed } => {
                        pending.drain(..consumed);
                        first = false;
                        continue;
                    }
                    vm::ResponseProgress::Invalid => bail!("VMess response"),
                    _ => {}
                }
            } else if let vm::ChunkProgress::Complete { consumed, data } = dec.progress(&pending)? {
                pending.drain(..consumed);
                if data.is_empty() {
                    break;
                }
                if req.command == vm::COMMAND_UDP {
                    rx.write_u16(data.len() as u16).await?;
                }
                rx.write_all(&data).await?;
                continue;
            }
            ensure!(pending.len() <= vm::CHUNK_WIRE_MAX, "frame too large");
            let mut buf = [0; 8192];
            let n = r.read(&mut buf).await?;
            if n == 0 {
                break;
            }
            pending.extend_from_slice(&buf[..n]);
        }
        rx.shutdown().await?;
        Ok::<_, anyhow::Error>(())
    };
    tokio::try_join!(up, down)?;
    Ok(())
}

// The VMess adapter adds a local length prefix. VLESS uses its native two-byte
// prefix. Trojan additionally carries the destination in each datagram.
pub(crate) async fn datagrams(
    mut local: impl AsyncRead + AsyncWrite + Unpin,
    mut stream: Stream,
    dst: &Endpoint,
    is_trojan: bool,
) -> Result<()> {
    let mut packet = [0; 2048];
    let mut pending = Vec::new();
    let mut incoming = [0; 4096];
    loop {
        tokio::select! {
            n=local.read(&mut packet)=>{
                let n=n?;if n==0{break}
                let mut header=[0;trojan::UDP_HEADER_MAX];
                let size=if is_trojan{trojan::encode_udp_header(dst,n,&mut header)?}
                else{header[..2].copy_from_slice(&(n as u16).to_be_bytes());2};
                stream.write_all(&header[..size]).await?;
                stream.write_all(&packet[..n]).await?;
            },
            n=stream.read(&mut incoming)=>{
                let n=n?;if n==0{break}
                pending.extend_from_slice(&incoming[..n]);
                while pending.len()>=2{
                    let (h,len)=if is_trojan{
                        match trojan::udp_frame_progress(&pending){
                            trojan::UdpFrameProgress::NeedMore=>break,
                            trojan::UdpFrameProgress::Invalid=>bail!("invalid UDP"),
                            trojan::UdpFrameProgress::Complete{header_len,payload_len,..}=>(header_len,payload_len)
                        }
                    }else{(2,u16::from_be_bytes([pending[0],pending[1]]) as usize)};
                    if pending.len()<h+len{break}
                    if len>0 && len<=1452{local.write_all(&pending[h..h+len]).await?}
                    pending.drain(..h+len);
                }
                ensure!(pending.len()<66000,"oversized datagram");
            }
        }
    }
    Ok(())
}

impl Outbound {
    pub(crate) async fn probe(&self, i: usize, n: &Node, url: &str) -> Result<()> {
        let uri = url.parse::<tokio_tungstenite::tungstenite::http::Uri>()?;
        let tls = match uri.scheme_str() {
            Some("http") => false,
            Some("https") => true,
            _ => bail!("bad scheme"),
        };
        let Some(authority) = uri.authority() else {
            bail!("missing host")
        };
        ensure!(!authority.as_str().contains('@'), "unexpected userinfo");
        let host = authority.host().trim_matches(['[', ']']);
        let port = authority.port_u16().unwrap_or(if tls { 443 } else { 80 });
        let path = uri.path_and_query().map_or("/", |v| v.as_str());
        let mut stream = self.dial(i, n, host, port, false).await?;
        if tls {
            stream = Box::new(
                self.tls
                    .connect(ServerName::try_from(host.to_owned())?, stream)
                    .await?,
            )
        }
        stream
            .write_all(
                format!("GET {path} HTTP/1.1\r\nHost: {authority}\r\nConnection: close\r\n\r\n")
                    .as_bytes(),
            )
            .await?;
        let mut head = [0; 12];
        stream.read_exact(&mut head).await?;
        ensure!(
            head.starts_with(b"HTTP/1.")
                && matches!(head[9], b'2' | b'3')
                && head[10..].iter().all(u8::is_ascii_digit),
            "probe failed"
        );
        Ok(())
    }
}
