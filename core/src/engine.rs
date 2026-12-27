use crate::{
    config::{Action, Router},
    transport::{Outbound, Stream, authority},
};
use anyhow::{Result, bail, ensure};
use futures_util::StreamExt;
use ipstack::{IpStack, IpStackConfig, IpStackStream};
use simple_dns::{CLASS, Packet, PacketFlag, QTYPE, ResourceRecord, TYPE, rdata::RData};
use std::sync::atomic::{AtomicBool, Ordering};
use std::{
    collections::HashMap,
    net::{IpAddr, Ipv4Addr, Ipv6Addr},
    sync::{Arc, Mutex},
    time::Duration,
};
use tokio::{
    io::{self, AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt},
    net::{TcpStream, UdpSocket},
    sync::Semaphore,
    time::timeout,
};

const V4: u32 = 0xc6120000;
const V6: u128 = 0xfd76_2a01_2026_0000_0000_0000_0000_0000;
#[derive(Default)]
pub struct Dns {
    ids: HashMap<String, u32>,
    names: Vec<String>,
}
impl Dns {
    pub fn answer(&mut self, bytes: &[u8]) -> Result<Vec<u8>> {
        ensure!(bytes.len() <= 4096, "large query");
        let q = Packet::parse(bytes)?;
        ensure!(
            !q.has_flags(PacketFlag::RESPONSE) && q.questions.len() == 1,
            "invalid query"
        );
        let mut res = Packet::new_reply(q.id());
        res.set_flags(PacketFlag::RECURSION_AVAILABLE | PacketFlag::RECURSION_DESIRED);
        let query = &q.questions[0];
        if matches!(query.qtype, QTYPE::TYPE(TYPE::A | TYPE::AAAA)) {
            let host = query
                .qname
                .to_string()
                .trim_end_matches('.')
                .to_ascii_lowercase();
            ensure!(!host.is_empty() && host.len() <= 253, "invalid domain");
            let id = if let Some(i) = self.ids.get(&host) {
                *i
            } else {
                ensure!(self.names.len() < 65533, "dns capacity");
                let id = self.names.len() as u32 + 1;
                self.names.push(host.clone());
                self.ids.insert(host, id);
                id
            };
            let data = if query.qtype == QTYPE::TYPE(TYPE::A) {
                RData::A(Ipv4Addr::from(V4 + id).into())
            } else {
                RData::AAAA(Ipv6Addr::from(V6 + u128::from(id)).into())
            };
            res.answers.push(ResourceRecord::new(
                query.qname.clone(),
                CLASS::IN,
                30,
                data,
            ));
        }
        res.questions = q.questions;
        Ok(res.build_bytes_vec_compressed()?)
    }
    pub fn host(&self, ip: IpAddr) -> Result<String> {
        let id = match ip {
            IpAddr::V4(v) if u32::from(v) & 0xffff0000 == V4 => (u32::from(v) - V4) as usize,
            IpAddr::V6(v) if u128::from(v) & !0xffff == V6 => (u128::from(v) - V6) as usize,
            _ => return Ok(ip.to_string()),
        };
        self.names
            .get(id.wrapping_sub(1))
            .cloned()
            .ok_or_else(|| anyhow::anyhow!("unknown fake address"))
    }
}
#[derive(Clone)]
pub struct Engine {
    pub router: Arc<Router>,
    dns: Arc<Mutex<Dns>>,
    out: Arc<Outbound>,
    manual: Arc<AtomicBool>,
}
impl Engine {
    pub fn new(router: Router) -> Self {
        Self {
            out: Arc::new(Outbound::new(&router.nodes)),
            dns: Arc::default(),
            manual: Arc::default(),
            router: Arc::new(router),
        }
    }
    async fn dns(&self, mut s: impl AsyncRead + AsyncWrite + Unpin, tcp: bool) -> Result<()> {
        let mut buf = [0; 4096];
        loop {
            let n = if tcp {
                let n = s.read_u16().await? as usize;
                ensure!(n <= buf.len(), "query too large");
                s.read_exact(&mut buf[..n]).await?;
                n
            } else {
                s.read(&mut buf).await?
            };
            if n == 0 {
                return Ok(());
            }
            let reply = self.dns.lock().unwrap().answer(&buf[..n])?;
            if tcp {
                s.write_u16(reply.len() as u16).await?
            }
            s.write_all(&reply).await?;
        }
    }
    async fn handle(&self, s: IpStackStream) -> Result<()> {
        let dest = s.peer_addr();
        let port = dest.port();
        if port == 53 {
            return match s {
                IpStackStream::Tcp(s) => self.dns(s, true).await,
                IpStackStream::Udp(s) => self.dns(s, false).await,
                _ => Ok(()),
            };
        }
        let host = self.dns.lock().unwrap().host(dest.ip())?;
        let mut updates = self.router.state.subscribe();
        let action = self
            .router
            .route_with(&host, port, &updates.borrow_and_update());
        ensure!(action != Action::Reject, "rejected");
        let relay = async {
            match s {
                IpStackStream::Tcp(mut s) => {
                    let mut peer: Stream = timeout(Duration::from_secs(15), async {
                        match action {
                            Action::Direct => Ok::<Stream, anyhow::Error>(Box::new(
                                TcpStream::connect((host.as_str(), port)).await?,
                            )),
                            Action::Proxy(i) => {
                                self.out
                                    .dial(i, &self.router.nodes[i], &host, port, false)
                                    .await
                            }
                            _ => bail!("rejected"),
                        }
                    })
                    .await??;
                    self.router.connected(action);
                    io::copy_bidirectional(&mut s, &mut peer).await?;
                }
                IpStackStream::Udp(mut s) => {
                    let mut buf = [0; 2048];
                    if let Action::Proxy(i) = action {
                        let node = &self.router.nodes[i];
                        ensure!(node.udp != Some(false), "UDP disabled");
                        let Some(client) = &self.out.hy[i] else {
                            let stream = timeout(
                                Duration::from_secs(15),
                                self.out.dial(i, node, &host, port, true),
                            )
                            .await??;
                            let dst = marmo_net::Endpoint::parse(&authority(&host, port))?;
                            return crate::transport::datagrams(
                                s,
                                stream,
                                &dst,
                                node.kind == "trojan",
                            )
                            .await;
                        };
                        let mut udp = timeout(Duration::from_secs(15), client.udp()).await??;
                        let target = authority(&host, port);
                        loop {
                            tokio::select! {
                                n=s.read(&mut buf)=>{let n=n?;if n==0{break}udp.send(&buf[..n],&target)?},
                                packet=udp.recv()=>{let(data,_)=packet?;if data.len()<=1400{s.write_all(&data).await?}}
                            }
                        }
                    } else {
                        let addr = tokio::net::lookup_host((host.as_str(), port))
                            .await?
                            .next()
                            .ok_or_else(|| anyhow::anyhow!("no address"))?;
                        let udp = UdpSocket::bind(if addr.is_ipv4() {
                            "0.0.0.0:0"
                        } else {
                            "[::]:0"
                        })
                        .await?;
                        udp.connect(addr).await?;
                        let mut response = [0; 2048];
                        loop {
                            tokio::select! {
                                n=s.read(&mut buf)=>{let n=n?;if n==0{break}udp.send(&buf[..n]).await?;},
                                n=udp.recv(&mut response)=>{let n=n?;if n<=1400{s.write_all(&response[..n]).await?}}
                            }
                        }
                    }
                }
                _ => {}
            }
            Ok(())
        };
        tokio::pin!(relay);
        loop {
            tokio::select! {
                biased;
                change=updates.changed()=>{
                    if change.is_err() || self.router.route_with(&host,port,&updates.borrow_and_update())!=action{return Ok(())}
                }
                result=&mut relay=>return result,
            }
        }
    }
    pub fn retest(&self) {
        self.manual.store(true, Ordering::Relaxed);
    }
    async fn monitor(&self) {
        let mut due = HashMap::new();
        loop {
            let jobs = self
                .router
                .probes(self.manual.swap(false, Ordering::Relaxed), &mut due);
            let mut targets = HashMap::new();
            for (group, url, indices) in jobs {
                for i in indices {
                    targets
                        .entry((url.clone(), i))
                        .or_insert_with(Vec::new)
                        .push(group.clone());
                }
            }
            let mut checks = futures_util::stream::iter(targets)
                .map(|((url, i), groups)| async move {
                    let node = &self.router.nodes[i];
                    let start = std::time::Instant::now();
                    let delay = match timeout(Duration::from_secs(6), self.out.probe(i, node, &url))
                        .await
                    {
                        Ok(Ok(())) => (start.elapsed().as_millis() as i32).max(1),
                        _ => -1,
                    };
                    (groups, node.name.clone(), delay)
                })
                .buffer_unordered(4);
            let mut health = crate::config::Health::new();
            while let Some((groups, name, ms)) = checks.next().await {
                for g in groups {
                    health.entry(g).or_default().insert(name.clone(), ms);
                }
            }
            if !health.is_empty() {
                let _ = self.router.measured(health);
            }
            tokio::time::sleep(Duration::from_secs(1)).await;
        }
    }
    pub async fn run(
        self,
        tun: impl AsyncRead + AsyncWrite + Send + Unpin + 'static,
    ) -> Result<()> {
        tokio::select! {
            _=self.monitor()=>bail!("monitor stopped"),
            result=self.clone().serve(tun)=>result,
        }
    }
    async fn serve(self, tun: impl AsyncRead + AsyncWrite + Send + Unpin + 'static) -> Result<()> {
        let mut cfg = IpStackConfig::default();
        cfg.mtu(1500)?;
        let mut stack = IpStack::new(cfg, tun);
        let limits = Arc::new(Semaphore::new(512));
        let engine = Arc::new(self);
        loop {
            let s = stack.accept().await?;
            let Ok(permit) = limits.clone().try_acquire_owned() else {
                continue;
            };
            let e = engine.clone();
            tokio::spawn(async move {
                let _permit = permit;
                let _ = e.handle(s).await;
            });
        }
    }
}
