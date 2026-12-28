import { vpnExtension, http } from '@kit.NetworkKit';
import { Want } from '@kit.AbilityKit';
import { callCore } from 'libclashrust.so';
import { BUNDLE, PROFILE, STATUS, REQUEST, Settings, Choice, Command, Live, copyChoice, read, write, remove } from '../Store';

import { NOTICE, EXAMPLE } from '../Review';

interface Source { key: string; url: string }
interface Group { name: string; kind: string; members: string[]; probe: boolean; interval: number }
interface Summary { total: number; nodes: string[]; protocols: string[]; sources: Source[]; rules: number; groups: Group[] }
class Stats {
  counts: Record<string, number> = {};
  direct: number = 0;
  proxy: number = 0;
  effective: Record<string, string> = {};
  latency: Record<string, Record<string, number>> = {};
}
const WANT: Want = { bundleName: BUNDLE, abilityName: 'TunnelAbility' };

async function fetchText(url: string): Promise<string> {
  if (!url.startsWith('https://')) { throw new Error('https'); }
  let client: http.HttpRequest;
  try { client = http.createHttp(); } catch { throw new Error('http'); }
  try {
    const response = await client.request(url, {
      method: http.RequestMethod.GET, header: { 'User-Agent': 'clash.meta/1.19.0' },
      expectDataType: http.HttpDataType.STRING, maxLimit: 8388608, usingCache: false,
      connectTimeout: 12000, readTimeout: 20000
    });
    if (response.responseCode !== 200) { throw new Error('network'); }
    return response.result as string;
  } catch { throw new Error('download'); } finally { client.destroy(); }
}

@Entry
@Component
struct Index {
  @State notice: boolean = false;
  @State consented: boolean = false;
  @State example: boolean = false;
  private original?: Settings;
  private action: string = '';
  private scroller: Scroller = new Scroller();
  @State url: string = '';
  @State message: string = '粘贴 HTTPS 订阅地址以读取节点。';
  @State nodes: string[] = [];
  @State total: number = 0;
  @State rules: number = 0;
  @State mode: number = 0;
  @State groups: Group[] = [];
  @State selected: string = '';
  @State picks: Record<string, string> = {};
  @State stats: Stats = new Stats();
  @State expanded: string = '';
  @State waiting: string = '';
  @State sourceCount: number = 0;
  @State testable: boolean = false;
  private protocols: string[] = [];
  private session: string = '';
  private lastAck: string = '';
  private lastStats: string = '';
  private testing: boolean = false;
  @State active: boolean = false;
  @State busy: boolean = false;
  @State pending: boolean = false;
  @State needsSets: boolean = false;
  private data: Settings = new Settings();
  private sources: Source[] = [];
  private tick: number = -1;
  private deadline: number = 0;
  private dir: string = '';

  aboutToAppear(): void {
    this.dir = this.getUIContext().getHostContext()!.filesDir;
    this.consented = read(this.dir + '/network-consent.txt') === '1';
    try {
      const saved = read(this.dir + PROFILE);
      if (saved) { this.load(JSON.parse(saved) as Settings); }
    } catch { this.message = '请重新导入订阅。'; }
    this.poll();
    this.tick = setInterval(() => { this.poll(); }, 400);
  }

  aboutToDisappear(): void { clearInterval(this.tick); }

  private poll(): void {
    const state = read(this.dir + STATUS);

    let live = new Live();
    try { if (state.startsWith('{')) { live = JSON.parse(state) as Live; } } catch { return; }
    const running = live.stamp > Date.now() - 12000;
    if (running) {
      if (this.pending) {
        this.pending = false;
        this.message = '已连接，可直接展开策略组切换节点。';
      }
      if (this.session !== live.session || live.ack !== this.lastAck) {
        this.session = live.session;
        this.lastAck = live.ack;
        this.reflect(live);
      }
      if (this.waiting && live.ack === this.waiting) {
        this.waiting = '';
        this.message = live.error || (this.testing ? '已请求测速，延迟会显示在自动组内。' : '已生效，VPN 保持连接。');
      }
      if (live.stats !== this.lastStats && live.stats.startsWith('{')) {
        this.lastStats = live.stats;
        this.stats = JSON.parse(live.stats) as Stats;
      }
    } else if (this.active) {
      this.session = '';
      this.waiting = '';
      this.lastStats = '';
      this.stats = new Stats();
      this.message = 'VPN 已停止。';
    }
    this.active = running;
    if (this.waiting && Date.now() > this.deadline) {
      this.waiting = '';
      this.message = '未收到内核确认，请查看当前出口。';
    }
    if (this.pending && (state === 'failed' || Date.now() > this.deadline)) {
      this.pending = false;
      this.message = '未能启动，请确认系统 VPN 授权后重试。';
      vpnExtension.stopVpnExtensionAbility(WANT).catch(() => {});
    }
  }

  private reflect(choice: Choice): void {
    copyChoice(this.data, choice);
    this.mode = choice.direct ? 2 : choice.global ? 1 : 0;
    this.selected = choice.selected || this.nodes[0] || '';
    this.picks = this.data.picks;
  }

  private load(settings: Settings): boolean {
    const info = callCore(0, -1, settings.yaml);
    if (!info.startsWith('{')) { this.message = info; return false; }
    const summary = JSON.parse(info) as Summary;
    this.nodes = summary.nodes;
    this.protocols = summary.protocols;
    this.total = summary.total;
    this.rules = summary.rules;
    this.groups = summary.groups;
    this.expanded = '';
    this.testable = this.groups.some((g: Group) => g.probe && g.kind !== 'select');
    this.sources = summary.sources;
    this.sourceCount = this.sources.length;
    this.data = settings;
    this.reflect(settings);
    this.needsSets = this.sources.some((src: Source) => !settings.sets[src.key]);
    this.message = this.nodes.length ? '已载入订阅。展开策略组可单独切换节点。' : '当前配置没有兼容节点。';
    return true;
  }

  private change(mode: number, group: string = '', name: string = '', test: boolean = false): void {
    if (this.waiting || this.busy || this.pending) { return; }
    const cmd = new Command();
    copyChoice(cmd, this.data);
    cmd.global = mode === 1;
    cmd.direct = mode === 2;
    cmd.selected = mode === 1 && name ? name : this.selected;
    if (group) {
      if (name) { cmd.picks[group] = name; }
      else {
        const kept: Record<string, string> = {};
        for (const key of Object.keys(cmd.picks)) {
          if (key !== group) { kept[key] = cmd.picks[key]; }
        }
        cmd.picks = kept;
      }
    }
    try {
      if (this.active) {
        cmd.id = Date.now().toString();
        cmd.session = this.session;
        cmd.retest = test;
        cmd.expires = Date.now() + 5000;
        write(this.dir + REQUEST, JSON.stringify(cmd));
        this.testing = test;
        this.waiting = cmd.id;
        this.deadline = cmd.expires + 1500;
        this.message = test ? '正在请求测速…' : '正在切换…';
      } else if (!test) {
        const next = new Settings();
        next.yaml = this.data.yaml;
        next.sets = this.data.sets;
        copyChoice(next, cmd);
        const payload = JSON.stringify(next);
        if (mode === 0 && !this.needsSets) {
          const err = callCore(1, -1, payload);
          if (err) { this.message = err; return; }
        }
        if (this.example) {
          this.reflect(cmd);
          this.message = '仅预览本次选择，退出示例后恢复原配置。';
          return;
        }
        write(this.dir + PROFILE, payload);
        this.reflect(cmd);
        this.message = '已保存，下次启动时生效。';
      }
    } catch { this.message = '无法写入切换请求，请重试。'; }
  }

  private detail(group: string, name: string): string {
    const index = this.nodes.indexOf(name);
    let label = index >= 0 ? this.protocols[index].toUpperCase() : name === 'DIRECT' ? '直连' :
      name === 'REJECT' ? '拒绝' : '策略组';
    const map = this.stats.latency[group];
    if (map && map[name]) { label += map[name] < 0 ? '   超时' : '   ' + map[name] + ' ms'; }
    if (this.stats.counts[name]) { label += '   ' + this.stats.counts[name] + ' 次'; }
    return label;
  }

  private groupInfo(group: Group): string {
    const kind = group.kind === 'select' ? '手动选择' : group.kind === 'fallback' ? '故障转移' : '自动测速';
    const pin = this.picks[group.name];
    const target = this.stats.effective[group.name];
    return kind + '  ·  ' + (pin || '跟随订阅') + (target && pin !== target ? '  →  ' + target : '');
  }

  private checkCore(): void {
    const demo = new Settings();
    demo.yaml = 'proxies: []\nrules: ["DOMAIN,example.org,REJECT", "MATCH,DIRECT"]';
    try {
      const result = callCore(1, -1, JSON.stringify(demo));
      this.message = result ? '配置自检失败。' : 'Rust 库已加载，示例规则解析通过。未连接外网。';
    } catch { this.message = '无法调用 Rust 内核。'; }
  }

  private showNotice(action: string = ''): void {
    this.action = action;
    this.notice = true;
  }

  private allowNetwork(action: string): boolean {
    if (this.example) { return false; }
    if (this.consented) { return true; }
    this.showNotice(action);
    return false;
  }

  private acceptNetwork(): void {
    try {
      write(this.dir + '/network-consent.txt', '1');
      this.consented = true;
      this.notice = false;
      const request = this.action;
      this.action = '';
      if (request === 'import') { this.update(); }
      else if (request === 'rules') { this.downloadRules(); }
      else if (request === 'start') { this.start(); }
    } catch {
      this.notice = false;
      this.message = '未能保存选择，请重试。';
    }
  }

  private withdraw(): void {
    if (this.active || this.pending || this.busy) { return; }
    try {
      remove(this.dir + '/network-consent.txt');
      this.consented = false;
      this.message = '已撤回同意，未删除本地配置。';
    } catch { this.message = '未能撤回，请重试。'; }
    this.notice = false;
  }

  onBackPress(): boolean {
    if (this.notice) { this.notice = false; this.action = ''; return true; }
    if (this.example) { this.toggleExample(); return true; }
    return false;
  }

  private toggleExample(): void {
    if (this.active || this.busy || this.pending || this.waiting) { return; }
    if (!this.example) {
      const sample = new Settings();
      sample.yaml = EXAMPLE;
      this.original = this.data;
      if (!this.load(sample)) { this.original = undefined; return; }
      this.example = true;
      this.message = '试选节点或切换模式，示例不会联网或覆盖你的配置。';
    } else {
      this.example = false;
      const saved = this.original;
      this.original = undefined;
      if (saved && saved.yaml) { this.load(saved); }
      else {
        this.data = new Settings();
        this.nodes = [];
        this.groups = [];
        this.sources = [];
        this.sourceCount = 0;
        this.total = 0;
        this.rules = 0;
        this.reflect(this.data);
        this.message = '粘贴 HTTPS 订阅地址以读取节点。';
      }
    }
    this.scroller.scrollEdge(Edge.Top);
  }

  private async update(): Promise<void> {
    if (!this.allowNetwork('import')) { return; }
    this.busy = true;
    try {
      const next = new Settings();
      next.yaml = await fetchText(this.url.trim());
      if (!this.load(next)) { return; }
      if (this.needsSets) { await this.downloadRules(); }
      this.url = '';
    } catch { this.message = '无法下载订阅，请检查 HTTPS 地址和网络。'; }
    finally { this.busy = false; }
  }

  private async downloadRules(): Promise<void> {
    if (!this.allowNetwork('rules')) { return; }
    this.busy = true;
    try {
      if (this.sources.length > 8) { throw new Error('limit'); }
      const sets: Record<string, string> = {};
      let size = 0;
      for (let src of this.sources) {
        const text = await fetchText(src.url);
        size += text.length;
        if (size > 12000000) { throw new Error('limit'); }
        sets[src.key] = text;
      }
      this.data.sets = sets;
      this.needsSets = false;
      this.message = '规则集已载入。';
    } catch { this.message = '规则集下载失败。可选择全局模式和指定节点。'; }
    finally { this.busy = false; }
  }

  private async start(): Promise<void> {
    if (!this.allowNetwork('start')) { return; }
    this.busy = true;
    try {
      if (this.needsSets && this.mode === 0) {
        await this.downloadRules();
        this.busy = true;
        if (this.needsSets) { return; }
      }
      this.data.selected = this.selected;
      const payload = JSON.stringify(this.data);
      const err = callCore(1, -1, payload);
      if (err) { this.message = err; return; }
      write(this.dir + PROFILE, payload);
      write(this.dir + STATUS, '');
      this.pending = true;
      this.deadline = Date.now() + 45000;
      this.message = '请在系统弹窗中确认 VPN 请求。';
      await vpnExtension.startVpnExtensionAbility(WANT);
    } catch { this.pending = false; this.message = '启动失败，请检查系统 VPN 授权。'; }
    finally { this.busy = false; }
  }

  private async stop(): Promise<void> {
    this.pending = false;
    this.busy = true;
    try {
      await vpnExtension.stopVpnExtensionAbility(WANT);
      this.message = '已请求停止 VPN。';
      this.waiting = '';
    } catch { this.message = '停止失败，请在系统 VPN 设置中确认连接状态。'; }
    finally { this.busy = false; }
  }

  private clearData(): void {
    if (this.example || this.active || this.pending || this.busy) { return; }
    try { remove(this.dir + PROFILE); remove(this.dir + REQUEST); remove(this.dir + STATUS); } catch { this.message = '清除失败，请在系统设置中清除应用数据。'; return; }
    this.data = new Settings();
    this.reflect(this.data);
    this.groups = [];
    this.sourceCount = 0;
    this.rules = 0;
    this.stats = new Stats();
    this.nodes = [];
    this.sources = [];
    this.total = 0;
    this.url = '';
    this.selected = '';
    this.message = '已清除本地配置。';
  }

  private current(group: string, name: string): boolean {
    if (group) { return (this.picks[group] || '') === name; }
    return this.selected === name;
  }

  @Builder
  option(group: string, name: string) {
    Row({ space: 10 }) {
      Text(name || '跟随订阅').layoutWeight(1).fontSize(15).fontWeight(FontWeight.Medium)
        .fontColor(this.current(group, name) ? '#FFFFFF' : '#17364C')
      Text(name ? this.detail(group, name) : '恢复默认').fontSize(12)
        .fontColor(this.current(group, name) ? '#BEF6E6' : '#526F80')
      Text(this.current(group, name) ? '✓' : '○').fontSize(17).fontColor(this.current(group, name) ? '#FFFFFF' : '#8DA5B3')
    }.width('100%').padding(14).borderRadius(14).backgroundColor(this.current(group, name) ? '#155A63' : '#EFF4F8')
      .onClick(() => { this.change(group ? 0 : 1, group, name); })
  }

  @Builder
  modeButton(label: string, index: number) {
    Button(label).layoutWeight(1).height(40).fontSize(15)
      .backgroundColor(this.mode === index ? '#155A63' : '#EFF4F8')
      .fontColor(this.mode === index ? '#FFFFFF' : '#17364C')
      .onClick(() => { if (this.mode !== index) { this.change(index); } })
  }

  @Builder
  privacyPage() {
    Scroll() {
      Column({ space: 16 }) {
        Row() {
          Text('隐私与网络使用').fontSize(24).fontWeight(FontWeight.Bold).fontColor('#F3FAFF').layoutWeight(1)
          Button('返回').fontColor('#A3F5DB').backgroundColor('#17364C')
            .onClick(() => { this.notice = false; this.action = ''; })
        }.width('100%')
        Column({ space: 12 }) {
          ForEach(NOTICE, (para: string, i: number) => {
            Text(para).width('100%').fontSize(i % 2 === 0 ? 17 : 15)
              .fontWeight(i % 2 === 0 ? FontWeight.Bold : FontWeight.Normal)
              .fontColor(i % 2 === 0 ? '#155A63' : '#29485E').lineHeight(23)
          })
        }.padding(20).borderRadius(24).backgroundColor('#FFFFFF')
        if (this.consented) {
          Button(this.active ? '请先停止 VPN 再撤回同意' : '撤回联网同意')
            .width('100%').height(46).backgroundColor('#17364C').fontColor('#FFE1D9')
            .enabled(!this.active && !this.busy && !this.pending)
            .onClick(() => { this.withdraw(); })
        } else {
          Button(this.action ? '同意并继续本次操作' : '同意联网使用').width('100%').height(48)
            .fontColor('#0C2131').backgroundColor('#57E2BD').onClick(() => { this.acceptNetwork(); })
          Button('暂不同意，返回').width('100%').height(44).backgroundColor('#17364C')
            .onClick(() => { this.notice = false; this.action = ''; })
        }
      }.width('100%').constraintSize({ maxWidth: 600 }).padding(20)
    }.width('100%').height('100%').align(Alignment.Top)
  }

  build() {
    // Only the paint layer extends under system UI. The scroll viewport stays safe.
    Stack() {
      if (this.notice) {
        this.privacyPage()
      } else {
        this.home()
      }
    }.width('100%').height('100%').backgroundColor($r('app.color.background'))
      .expandSafeArea([SafeAreaType.SYSTEM, SafeAreaType.CUTOUT], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM, SafeAreaEdge.START, SafeAreaEdge.END])
  }

  @Builder
  home() {
    Scroll(this.scroller) {
      Column({ space: 18 }) {
        Row() {
          Text('Clash Rust').fontSize(28).fontWeight(FontWeight.Bold).fontColor('#F3FAFF')
          Blank()
          Button('隐私说明').fontSize(14).fontColor('#BFD4E4').backgroundColor('#17364C').height(40)
            .enabled(!this.busy && !this.pending).onClick(() => { this.showNotice(); })
        }.width('100%')
        Column({ space: 14 }) {
          Row({ space: 8 }) {
            Row().width(10).height(10).borderRadius(5).backgroundColor(this.active ? '#57E2BD' : '#95A8B9')
            Text(this.example ? '离线示例' : this.active ? 'VPN 运行中' : this.pending ? '等待授权' : '未连接')
              .fontSize(22).fontWeight(FontWeight.Medium).fontColor('#F3FAFF')
            Blank()
            Text('v0.2.1').fontSize(13).fontColor('#93B2CA')
          }.width('100%')
          if (this.active) {
            Text('本次 TCP 连接     直连 ' + this.stats.direct + '     ·     代理 ' + this.stats.proxy)
              .width('100%').fontSize(14).fontColor('#83E6CC')
          }
          Text(this.message).fontSize(14).fontColor('#BFD4E4').width('100%').lineHeight(22)
          if (this.example) {
            Button('退出示例').width('100%').height(48).backgroundColor('#57E2BD')
              .fontColor('#0C2131').fontWeight(FontWeight.Bold).onClick(() => { this.toggleExample(); })
          } else {
          Button(this.active || this.pending ? '停止 VPN' : '启动 VPN')
            .width('100%').height(50).backgroundColor(this.active || this.pending ? '#FFB5A7' : '#57E2BD')
            .fontColor('#0C2131').fontWeight(FontWeight.Bold)
            .enabled(!this.busy && (this.active || this.pending || this.nodes.length > 0))
            .onClick(() => { if (this.active || this.pending) { this.stop(); } else { this.start(); } })
          }
        }.padding(22).borderRadius(24).backgroundColor('#17364C')

        if (this.nodes.length > 0) {
          Column({ space: 14 }) {
            Row() {
              Text('路由模式').fontSize(18).fontWeight(FontWeight.Bold).fontColor('#17364C')
              Blank()
              Text(this.nodes.length + ' / ' + this.total + ' 节点  ·  ' + this.rules + ' 条规则')
                .fontSize(13).fontColor('#426179')
            }.width('100%')
            Row({ space: 8 }) {
              this.modeButton('规则', 0)
              this.modeButton('全局', 1)
              this.modeButton('直连', 2)
            }.width('100%')
            if (this.mode === 0) {
              Text('按订阅顺序匹配，首条命中生效。' + (this.needsSets ? '缺少规则集。' :
                this.sourceCount > 0 ? '已加载 ' + this.sourceCount + ' 个规则集。' : ''))
                .width('100%').fontSize(13).fontColor('#426179')
              if (this.active && this.testable) {
                Button('重新测速').width('100%').backgroundColor('#DFF4EE').fontColor('#155A63')
                  .onClick(() => { this.change(0, '', '', true); })
              }
              ForEach(this.groups, (g: Group) => {
                Column({ space: 10 }) {
                  Divider().color('#E1ECF1')
                  Row({ space: 8 }) {
                    Column({ space: 6 }) {
                      Text(g.name).fontSize(17).fontWeight(FontWeight.Medium).width('100%').fontColor('#17364C')
                      Text(this.groupInfo(g)).fontSize(13).width('100%').fontColor('#267367').lineHeight(19)
                    }.layoutWeight(1)
                    Text(this.expanded === g.name ? '收起' : '展开').fontSize(13).fontColor('#426179')
                  }.width('100%').padding({ top: 5, bottom: 5 })
                    .onClick(() => { this.expanded = this.expanded === g.name ? '' : g.name; })
                  if (this.expanded === g.name) {
                    this.option(g.name, '')
                    ForEach(g.members, (name: string) => {
                      this.option(g.name, name)
                    }, (name: string) => name)
                  }
                }.width('100%')
              }, (g: Group) => JSON.stringify(g))
              if (this.groups.length === 0) {
                Text('订阅未提供可选策略组，按规则指定的出口连接。').fontColor('#426179').fontSize(14)
              }
            } else if (this.mode === 1) {
              Text('全部流量使用下方节点，切回规则模式会恢复各组选择。')
                .fontSize(13).fontColor('#426179').width('100%')
              ForEach(this.nodes, (name: string) => {
                this.option('', name)
              }, (name: string) => name)
            } else {
              Text('所有流量直连，忽略订阅分流规则。').fontSize(14).fontColor('#426179').width('100%')
            }
          }.padding(20).backgroundColor('#FFFFFF').borderRadius(24).width('100%')
            .enabled(!this.busy && !this.pending && !this.waiting)
        }
        if (!this.example) {
        Column({ space: 14 }) {
          Text('订阅配置').fontSize(18).fontWeight(FontWeight.Bold).width('100%').fontColor('#17364C')
          TextInput({ text: this.url, placeholder: 'https://…' }).type(InputType.Password)
            .onChange((s: string) => { this.url = s; })
          Button(this.busy ? '处理中…' : '读取订阅与规则集').width('100%').backgroundColor('#155A63')
            .enabled(this.url.trim().length > 8 && !this.busy).onClick(() => { this.update(); })
          if (this.sourceCount > 0) {
            Button(this.needsSets ? '下载缺失的规则集' : '更新规则集')
              .backgroundColor('#E1F3EF').fontColor('#155A63').width('100%')
              .onClick(() => { this.downloadRules(); })
          }
          Text(this.active ? '停止 VPN 后可更换订阅。' :
            '仅导入可信订阅。自动加载其 HTTPS 规则集，按订阅地址测速。保存选择或启动时，凭据和规则写入应用私有目录。')
            .fontSize(13).fontColor('#526F80').lineHeight(20).width('100%')
          Button('体验离线示例').width('100%').backgroundColor('#E1F3EF').fontColor('#155A63')
            .onClick(() => { this.toggleExample(); })
          Row({ space: 4 }) {
            Button('内核自检').layoutWeight(1).fontSize(14).backgroundColor('#F1F5F8').fontColor('#155A63')
              .onClick(() => { this.checkCore(); })
            Button('清除本地配置').layoutWeight(1).fontSize(14).backgroundColor('#FFFFFF').fontColor('#A04442')
              .onClick(() => { this.clearData(); })
          }
        }.padding(22).backgroundColor('#FFFFFF').borderRadius(24).enabled(!this.active && !this.pending && !this.busy)
        }
      }.width('100%').constraintSize({ maxWidth: 600 }).padding({ left: 20, right: 20, top: 22, bottom: 24 })
    }.width('100%').height('100%').align(Alignment.Top)
  }
}
