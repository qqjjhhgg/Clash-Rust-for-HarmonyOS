use anyhow::{Context, Result, bail, ensure};
use ipnet::IpNet;
use marmo_proto::vless::Uuid;
use serde::Deserialize;
use std::{
    collections::{HashMap, HashSet},
    net::IpAddr,
};

#[derive(Default, Deserialize)]
#[serde(default, rename_all = "kebab-case")]
pub struct Node {
    pub name: String,
    #[serde(rename = "type")]
    pub kind: String,
    pub server: String,
    pub port: u16,
    pub network: String,
    pub tls: Option<bool>,
    pub udp: Option<bool>,
    pub servername: String,
    pub sni: String,
    pub password: String,
    pub uuid: String,
    pub obfs: String,
    pub obfs_password: String,
    pub flow: String,
    pub cipher: String,
    pub ws_opts: Ws,
    pub skip_cert_verify: bool,
    #[serde(rename = "alterId")]
    pub alter_id: u32,
    pub reality_opts: Option<serde::de::IgnoredAny>,
}
#[derive(Default, Deserialize)]
#[serde(default)]
pub struct Ws {
    pub path: String,
    pub headers: HashMap<String, String>,
}
impl Node {
    pub fn supported(&self) -> bool {
        if self.port == 0
            || self.server.is_empty()
            || self.skip_cert_verify
            || self.reality_opts.is_some()
            || !self.flow.is_empty()
            || !matches!(self.network.as_str(), "" | "tcp" | "ws")
        {
            return false;
        }
        match self.kind.as_str() {
            "trojan" => self.tls != Some(false) && !self.password.is_empty(),
            "vless" | "vmess" => {
                self.tls == Some(true)
                    && self.alter_id == 0
                    && Uuid::parse(&self.uuid).is_ok()
                    && matches!(self.cipher.as_str(), "" | "auto" | "aes-128-gcm")
            }
            "hysteria2" | "hy2" => {
                !self.password.is_empty()
                    && (self.obfs.is_empty()
                        || (self.obfs == "salamander" && !self.obfs_password.is_empty()))
            }
            _ => false,
        }
    }
    pub fn sni(&self) -> &str {
        if !self.servername.is_empty() {
            &self.servername
        } else if !self.sni.is_empty() {
            &self.sni
        } else {
            &self.server
        }
    }
}
#[derive(Deserialize)]
struct Group {
    #[serde(default)]
    url: String,
    #[serde(default)]
    interval: u64,
    #[serde(default)]
    tolerance: u32,
    #[serde(default)]
    lazy: bool,
    name: String,
    #[serde(rename = "type")]
    kind: String,
    proxies: Vec<String>,
}
#[derive(Deserialize)]
struct Provider {
    url: String,
    behavior: String,
    format: Option<String>,
}
#[derive(Deserialize)]
#[serde(rename_all = "kebab-case")]
pub struct Profile {
    #[serde(default)]
    mode: String,
    pub proxies: Vec<Node>,
    #[serde(default)]
    proxy_groups: Vec<Group>,
    #[serde(default)]
    rules: Vec<String>,
    #[serde(default)]
    rule_providers: HashMap<String, Provider>,
}
#[derive(Default, Deserialize)]
#[serde(default)]
pub struct Input {
    pub yaml: String,
    pub selected: String,
    pub global: bool,
    pub direct: bool,
    pub picks: HashMap<String, String>,
    pub sets: HashMap<String, String>,
}
#[derive(Deserialize)]
struct Payload {
    payload: Vec<String>,
}
#[derive(Default)]
struct Domains {
    exact: HashSet<String>,
    suffix: HashSet<String>,
    sub: HashSet<String>,
}
impl Domains {
    fn parse(raw: &str) -> Result<Self> {
        ensure!(raw.len() <= 8 * 1024 * 1024, "规则集过大");
        let list: Payload = serde_saphyr::from_str(raw)
            .ok()
            .context("规则集不是 YAML payload")?;
        let mut d = Self::default();
        for s in list.payload {
            let s = s.to_ascii_lowercase();
            if let Some(t) = s.strip_prefix("+.") {
                d.suffix.insert(t.to_owned());
            } else if let Some(t) = s.strip_prefix("*.").or_else(|| s.strip_prefix('.')) {
                d.sub.insert(t.to_owned());
            } else {
                ensure!(!s.contains('*'), "规则集含不支持的通配符");
                d.exact.insert(s);
            }
        }
        Ok(d)
    }
    fn matches(&self, host: &str) -> bool {
        if self.exact.contains(host) || self.suffix.contains(host) {
            return true;
        }
        host.match_indices('.')
            .any(|(i, _)| self.suffix.contains(&host[i + 1..]) || self.sub.contains(&host[i + 1..]))
    }
}
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Action {
    Direct,
    Reject,
    Proxy(usize),
}
enum Filter {
    All,
    Domain(String),
    Suffix(String),
    Keyword(String),
    Net(IpNet),
    Set(Domains),
    Port(u16),
}
pub struct Router {
    pub nodes: Vec<Node>,
    rules: Vec<(Filter, String)>,
    groups: Vec<Group>,
    pub(crate) state: tokio::sync::watch::Sender<std::sync::Arc<Decision>>,
    broken: Option<String>,
    connections: std::sync::Mutex<HashMap<String, u64>>,
}
impl Profile {
    pub fn parse(yaml: &str) -> Result<Self> {
        ensure!(yaml.len() <= 4 * 1024 * 1024, "配置超过 4 MiB");
        let p: Profile = serde_saphyr::from_str(yaml)
            .ok()
            .context("无法解析 Clash YAML，请检查配置")?;
        let mut names = HashSet::from(["DIRECT", "REJECT"]);
        for n in p
            .proxies
            .iter()
            .map(|n| &n.name)
            .chain(p.proxy_groups.iter().map(|g| &g.name))
        {
            ensure!(
                !n.is_empty() && names.insert(n.as_str()),
                "节点或分组名称为空或重复"
            );
        }
        Ok(p)
    }
    pub fn summary(&self) -> String {
        let nodes: Vec<_> = self
            .proxies
            .iter()
            .filter(|n| n.supported())
            .map(|n| &n.name)
            .collect();
        let providers: HashSet<_> = self
            .rules
            .iter()
            .filter_map(|r| {
                let mut cols = r.split(',').map(str::trim);
                (cols.next()? == "RULE-SET").then(|| cols.next()).flatten()
            })
            .collect();
        let sources: Vec<_> = self
            .rule_providers
            .iter()
            .filter(|(k, _)| providers.contains(k.as_str()))
            .map(|(key, p)| serde_json::json!({"key":key,"url":p.url}))
            .collect();
        let mut usable: HashSet<&str> = nodes.iter().map(|s| s.as_str()).collect();
        usable.extend(["DIRECT", "REJECT"]);
        for _ in 0..=32 {
            let before = usable.len();
            for g in &self.proxy_groups {
                if matches!(g.kind.as_str(), "select" | "url-test" | "fallback")
                    && g.proxies
                        .iter()
                        .enumerate()
                        .any(|(i, n)| usable.contains(n.as_str()) && (n != "DIRECT" || i == 0))
                {
                    usable.insert(&g.name);
                }
            }
            if before == usable.len() {
                break;
            }
        }
        let groups:Vec<_>=self.proxy_groups.iter().filter(|g|usable.contains(g.name.as_str())).map(|g|{
            let members:Vec<_>=g.proxies.iter().filter(|n|usable.contains(n.as_str())).collect();
            serde_json::json!({"name":g.name,"kind":g.kind,"members":members,"probe":!g.url.is_empty(),"interval":g.interval})
        }).collect();
        let protocols: Vec<_> = self
            .proxies
            .iter()
            .filter(|n| n.supported())
            .map(|n| &n.kind)
            .collect();
        serde_json::json!({"total":self.proxies.len(),"nodes":nodes,"sources":sources,"rules":self.rules.len(),"groups":groups,"protocols":protocols,"mode":self.mode}).to_string()
    }
    fn filters(&self, input: &Input) -> Result<Vec<(Filter, String)>> {
        let mut rules = vec![];
        for line in &self.rules {
            let fields: Vec<_> = line.split(',').map(str::trim).collect();
            let (f, name) = match fields.as_slice() {
                ["MATCH", name] => (Filter::All, *name),
                [kind, value, name] | [kind, value, name, "no-resolve"] => {
                    let lower = value.to_ascii_lowercase();
                    let filter = match *kind {
                        "DOMAIN" => Filter::Domain(lower),
                        "DOMAIN-SUFFIX" => Filter::Suffix(lower),
                        "DOMAIN-KEYWORD" => Filter::Keyword(lower),
                        "IP-CIDR" | "IP-CIDR6" => {
                            Filter::Net(value.parse().ok().context("无效 CIDR")?)
                        }
                        "DST-PORT" => Filter::Port(value.parse().ok().context("无效端口")?),
                        "RULE-SET" => {
                            let p = self
                                .rule_providers
                                .get(*value)
                                .context("找不到规则集定义")?;
                            ensure!(
                                p.behavior == "domain"
                                    && p.format.as_deref().unwrap_or("yaml") == "yaml",
                                "只支持 domain YAML 规则集"
                            );
                            Filter::Set(Domains::parse(
                                input
                                    .sets
                                    .get(*value)
                                    .context("缺少规则集，请先下载或使用全局模式")?,
                            )?)
                        }
                        _ => bail!("存在暂不支持的规则，请使用全局模式"),
                    };
                    (filter, *name)
                }
                _ => bail!("规则格式不支持"),
            };

            rules.push((f, name.to_string()));
        }
        ensure!(
            matches!(rules.last(), Some((Filter::All, _))),
            "订阅需以 MATCH 规则结尾"
        );
        Ok(rules)
    }
    pub fn compile(self, input: &Input) -> Result<Router> {
        let (rules, broken) = match self.filters(input) {
            Ok(v) => (v, None),
            Err(e) if input.global || input.direct => (vec![], Some(e.to_string())),
            Err(e) => return Err(e),
        };
        let (state, _) = tokio::sync::watch::channel(std::sync::Arc::new(Decision::default()));
        let r = Router {
            nodes: self.proxies,
            groups: self.proxy_groups,
            rules,
            state,
            broken,
            connections: Default::default(),
        };
        r.apply(Choice {
            global: input.global,
            direct: input.direct,
            selected: input.selected.clone(),
            picks: input.picks.clone(),
        })?;
        Ok(r)
    }
}

#[derive(Clone, Default, Deserialize)]
#[serde(default)]
pub struct Choice {
    pub global: bool,
    pub direct: bool,
    pub selected: String,
    pub picks: HashMap<String, String>,
}
pub(crate) type Health = HashMap<String, HashMap<String, i32>>;
#[derive(Default)]
pub(crate) struct Decision {
    choice: Choice,
    health: Health,
    effective: HashMap<String, Action>,
    actions: Vec<Action>,
    force: Option<Action>,
    used: HashSet<String>,
}
impl Router {
    fn label(&self, a: Action) -> &str {
        match a {
            Action::Proxy(i) => &self.nodes[i].name,
            Action::Direct => "DIRECT",
            Action::Reject => "REJECT",
        }
    }
    fn resolve(
        &self,
        name: &str,
        d: &mut Decision,
        old: &Decision,
        stack: &mut HashSet<String>,
    ) -> Option<Action> {
        match name {
            "DIRECT" => return Some(Action::Direct),
            "REJECT" => return Some(Action::Reject),
            _ => {}
        }
        if let Some(&a) = d.effective.get(name) {
            return Some(a);
        }
        if let Some(i) = self
            .nodes
            .iter()
            .position(|n| n.name == name && n.supported())
        {
            return Some(Action::Proxy(i));
        }
        let g = self.groups.iter().find(|g| g.name == name)?;
        if !matches!(g.kind.as_str(), "select" | "url-test" | "fallback")
            || stack.len() >= 32
            || !stack.insert(name.into())
        {
            return None;
        }
        let mut best = None;
        if let Some(pin) = d.choice.picks.get(name).cloned() {
            if g.proxies.contains(&pin) {
                best = self.resolve(&pin, d, old, stack)
            }
        } else {
            let mut fastest = i32::MAX;
            let mut prior = None;
            for (i, n) in g.proxies.iter().enumerate() {
                if n == "DIRECT" && i > 0 {
                    continue;
                }
                let Some(a) = self.resolve(n, d, old, stack) else {
                    continue;
                };
                best.get_or_insert(a);
                if g.kind == "select" {
                    break;
                }
                if let Some(&ms) = d
                    .health
                    .get(name)
                    .and_then(|map| map.get(self.label(a)))
                    .filter(|&&ms| ms > 0)
                {
                    if ms < fastest {
                        best = Some(a);
                        fastest = ms
                    }
                    if g.kind == "fallback" {
                        break;
                    }
                    if old.effective.get(name) == Some(&a) {
                        prior = Some((a, ms))
                    }
                }
            }
            if let Some((a, ms)) = prior {
                if ms.saturating_sub(fastest) as u32 <= g.tolerance {
                    best = Some(a)
                }
            }
        }
        stack.remove(name);
        if let Some(a) = best {
            d.effective.insert(name.into(), a);
        }
        best
    }
    fn decide(&self, c: Choice, health: Health, old: &Decision) -> Result<Decision> {
        ensure!(!(c.direct && c.global), "模式冲突");
        let mut d = Decision {
            choice: c,
            health,
            ..Default::default()
        };
        let mut stack = HashSet::new();
        if d.choice.direct {
            d.force = Some(Action::Direct)
        } else if d.choice.global {
            let i = self
                .nodes
                .iter()
                .position(|n| n.name == d.choice.selected && n.supported())
                .context("请选择兼容节点")?;
            d.force = Some(Action::Proxy(i))
        } else {
            if let Some(reason) = &self.broken {
                bail!("{reason}")
            }
            for (_, name) in &self.rules {
                let a = self
                    .resolve(name, &mut d, old, &mut stack)
                    .context("订阅策略循环、不可用或缺少兼容节点")?;
                d.actions.push(a);
            }
            d.used = d.effective.keys().cloned().collect();
        }
        for g in &self.groups {
            self.resolve(&g.name, &mut d, old, &mut stack);
        }
        for name in d.choice.picks.keys() {
            ensure!(
                d.effective.contains_key(name),
                "该组选择无效或形成循环，已保留原策略"
            )
        }
        Ok(d)
    }
    // Serialize both user changes and probe results. Publish only complete snapshots.
    fn update(&self, edit: impl FnOnce(&mut Choice, &mut Health)) -> Result<()> {
        let mut err = Ok(());
        self.state.send_if_modified(|old| {
            let mut c = old.choice.clone();
            let mut h = old.health.clone();
            edit(&mut c, &mut h);
            match self.decide(c, h, old) {
                Ok(d) => {
                    *old = std::sync::Arc::new(d);
                    true
                }
                Err(e) => {
                    err = Err(e);
                    false
                }
            }
        });
        err
    }
    pub fn apply(&self, c: Choice) -> Result<()> {
        self.update(|choice, _| *choice = c)
    }
    pub(crate) fn measured(&self, h: Health) -> Result<()> {
        self.update(|_, health| health.extend(h))
    }
    pub(crate) fn connected(&self, action: Action) {
        let mut counts = self.connections.lock().unwrap();
        *counts.entry(self.label(action).to_owned()).or_default() += 1;
    }
    pub fn status(&self) -> String {
        let d = self.state.borrow();
        let effective: HashMap<_, _> = d
            .effective
            .iter()
            .map(|(k, v)| (k, self.label(*v)))
            .collect();
        let counts = self.connections.lock().unwrap();
        let direct = counts.get("DIRECT").copied().unwrap_or(0);
        let proxy = counts.values().sum::<u64>() - direct;
        serde_json::json!({"effective":effective,"latency":d.health,"counts":*counts,"direct":direct,"proxy":proxy}).to_string()
    }
    pub(crate) fn probes(
        &self,
        manual: bool,
        due: &mut HashMap<String, std::time::Instant>,
    ) -> Vec<(String, String, Vec<usize>)> {
        let d = self.state.borrow();
        let now = std::time::Instant::now();
        let mut out = vec![];
        for g in &self.groups {
            if g.url.is_empty() || !matches!(g.kind.as_str(), "url-test" | "fallback") {
                continue;
            }
            if !manual
                && (d.force.is_some()
                    || d.choice.picks.contains_key(&g.name)
                    || (g.lazy && !d.used.contains(&g.name))
                    || due.get(&g.name).is_some_and(|t| *t > now))
            {
                continue;
            }
            let indices = g
                .proxies
                .iter()
                .filter_map(|n| {
                    self.nodes
                        .iter()
                        .position(|node| node.name == *n && node.supported())
                })
                .collect();
            out.push((g.name.clone(), g.url.clone(), indices));
            let secs = if g.interval == 0 {
                300
            } else {
                g.interval.clamp(30, 86400)
            };
            due.insert(g.name.clone(), now + std::time::Duration::from_secs(secs));
        }
        out
    }
    pub fn route(&self, host: &str, port: u16) -> Action {
        self.route_with(host, port, &self.state.borrow())
    }
    pub(crate) fn route_with(&self, host: &str, port: u16, d: &Decision) -> Action {
        if let Some(a) = d.force {
            return a;
        }

        let ip = host.parse::<IpAddr>().ok();
        for ((f, _), a) in self.rules.iter().zip(&d.actions) {
            if match f {
                Filter::All => true,
                Filter::Domain(d) => host == d,
                Filter::Suffix(d) => {
                    host == d || host.strip_suffix(d).is_some_and(|p| p.ends_with('.'))
                }
                Filter::Keyword(d) => host.contains(d),
                Filter::Net(n) => ip.is_some_and(|v| n.contains(&v)),
                Filter::Set(set) => set.matches(host),
                Filter::Port(p) => *p == port,
            } {
                return *a;
            }
        }
        Action::Reject
    }
}
