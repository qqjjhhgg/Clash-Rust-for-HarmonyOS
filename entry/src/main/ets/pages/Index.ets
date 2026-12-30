import { vpnExtension, http } from '@kit.NetworkKit';
import { Want } from '@kit.AbilityKit';
import { callCore } from 'libclashrust.so';
import {
  BUNDLE, PROFILE, PROFILES_INDEX, STATUS, REQUEST,
  Settings, Choice, Command, Live, ProfileMeta, ProfileIndex,
  copyChoice, loadProfileIndex, saveProfileIndex,
  loadProfileSettings, saveProfileSettings, removeProfileSettings,
  read, write, remove
} from '../Store';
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
const VERSION_LABEL = 'v0.3.0';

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

function pad2(n: number): string {
  return n < 10 ? '0' + n : '' + n;
}

function formatTime(stamp: number): string {
  if (!stamp || stamp <= 0) { return ''; }
  const d = new Date(stamp);
  return pad2(d.getMonth() + 1) + '-' + pad2(d.getDate()) + ' ' + pad2(d.getHours()) + ':' + pad2(d.getMinutes());
}

@Entry
@Component
struct Index {
  @State viewportWidth: number = 0;
  @State notice: boolean = false;
  @State consented: boolean = false;
  @State example: boolean = false;
  private original?: Settings;
  private originalActiveId: string = '';
  private action: string = '';
  private scroller: Scroller = new Scroller();
  private leftScroller: Scroller = new Scroller();

  // Multi-profile management state
  @State profiles: ProfileMeta[] = [];
  @State activeId: string = '';
  @State profileName: string = '';
  @State importOpen: boolean = true;
  @State editingId: string = '';
  @State editingName: string = '';
  @State confirmDeleteId: string = '';
  @State confirmClearAll: boolean = false;

  // Subscription & routing state
  @State url: string = '';
  @State message: string = '粘贴 HTTPS 订阅地址以添加首个配置。';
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

  private isTablet(): boolean {
    return this.viewportWidth >= 720;
  }

  private isWideTablet(): boolean {
    return this.viewportWidth >= 960;
  }

  aboutToAppear(): void {
    this.dir = this.getUIContext().getHostContext()!.filesDir;
    this.consented = read(this.dir + '/network-consent.txt') === '1';
    this.bootstrapProfiles();
    this.poll();
    this.tick = setInterval(() => { this.poll(); }, 400);
  }

  aboutToDisappear(): void {
    clearInterval(this.tick);
  }

  private bootstrapProfiles(): void {
    try {
      const index = loadProfileIndex(this.dir);
      if (index.items.length === 0) {
        const legacyRaw = read(this.dir + PROFILE);
        if (legacyRaw.startsWith('{')) {
          const legacy = JSON.parse(legacyRaw) as Settings;
          if (legacy.yaml) {
            const summary = this.inspectYaml(legacy.yaml);
            const id = 'legacy_1';
            const migrated = new Settings();
            migrated.yaml = legacy.yaml;
            migrated.sets = legacy.sets ? JSON.parse(JSON.stringify(legacy.sets)) as Record<string, string> : {};
            migrated.profileId = id;
            copyChoice(migrated, legacy);
            const meta = new ProfileMeta();
            meta.id = id;
            meta.name = '默认配置';
            meta.updatedAt = Date.now();
            if (summary) {
              meta.nodes = summary.nodes.length;
              meta.total = summary.total;
              meta.rules = summary.rules;
              meta.sources = summary.sources.length;
            }
            index.items = [meta];
            index.activeId = id;
            saveProfileSettings(this.dir, id, migrated);
            saveProfileIndex(this.dir, index);
            write(this.dir + PROFILE, JSON.stringify(migrated));
          }
        }
      }

      if (index.items.length > 0) {
        let targetId = index.activeId;
        const exists = index.items.some((p: ProfileMeta) => p.id === targetId);
        if (!exists) { targetId = index.items[0].id; }
        this.profiles = index.items.slice();
        this.activeId = targetId;
        this.importOpen = false;

        let loaded = loadProfileSettings(this.dir, targetId);
        if (!loaded) {
          const fallbackRaw = read(this.dir + PROFILE);
          if (fallbackRaw.startsWith('{')) {
            loaded = JSON.parse(fallbackRaw) as Settings;
            loaded.profileId = targetId;
            saveProfileSettings(this.dir, targetId, loaded);
          }
        }
        if (loaded) {
          // Merge latest runtime choices saved by TunnelAbility if matching active profile
          const snapRaw = read(this.dir + PROFILE);
          if (snapRaw.startsWith('{')) {
            try {
              const snap = JSON.parse(snapRaw) as Settings;
              if (snap.profileId === targetId || (!snap.profileId && index.items.length === 1)) {
                copyChoice(loaded, snap);
                saveProfileSettings(this.dir, targetId, loaded);
              }
            } catch {}
          }
          if (this.load(loaded)) {
            write(this.dir + PROFILE, JSON.stringify(loaded));
          }
        }
      } else {
        this.profiles = [];
        this.activeId = '';
        this.importOpen = true;
      }
    } catch {
      this.message = '配置读取异常，请重新导入订阅。';
      this.importOpen = true;
    }
  }

  private inspectYaml(yaml: string): Summary | undefined {
    const info = callCore(0, -1, yaml);
    if (!info.startsWith('{')) { return undefined; }
    try { return JSON.parse(info) as Summary; } catch { return undefined; }
  }

  private persistIndex(items: ProfileMeta[], activeId: string): void {
    const index = new ProfileIndex();
    index.activeId = activeId;
    index.items = items;
    saveProfileIndex(this.dir, index);
    this.profiles = items.slice();
    this.activeId = activeId;
  }

  private activeProfileName(): string {
    if (this.example) { return '离线示例'; }
    for (let i = 0; i < this.profiles.length; i++) {
      if (this.profiles[i].id === this.activeId) { return this.profiles[i].name; }
    }
    return this.nodes.length > 0 ? '当前配置' : '未配置';
  }

  private nextDefaultName(): string {
    let n = this.profiles.length + 1;
    while (this.profiles.some((p: ProfileMeta) => p.name === '配置 ' + n)) {
      n++;
    }
    return '配置 ' + n;
  }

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
        if (!this.example && this.activeId && this.data.yaml) {
          try { saveProfileSettings(this.dir, this.activeId, this.data); } catch {}
        }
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
    this.expanded = this.groups.length > 0 && this.isTablet() ? this.groups[0].name : '';
    this.testable = this.groups.some((g: Group) => g.probe && g.kind !== 'select');
    this.sources = summary.sources;
    this.sourceCount = this.sources.length;
    this.data = settings;
    this.reflect(settings);
    this.needsSets = this.sources.some((src: Source) => !settings.sets[src.key]);
    this.message = this.nodes.length ? '已载入配置。展开策略组可单独切换节点。' : '当前配置没有兼容节点。';
    return true;
  }

  private resetLoadedState(msg: string): void {
    this.data = new Settings();
    this.reflect(this.data);
    this.groups = [];
    this.expanded = '';
    this.sourceCount = 0;
    this.rules = 0;
    this.stats = new Stats();
    this.nodes = [];
    this.protocols = [];
    this.sources = [];
    this.total = 0;
    this.testable = false;
    this.needsSets = false;
    this.selected = '';
    this.message = msg;
  }

  private switchProfile(id: string): void {
    if (this.example || this.active || this.pending || this.busy || this.waiting) { return; }
    if (id === this.activeId) { return; }
    const target = loadProfileSettings(this.dir, id);
    if (!target || !target.yaml) {
      this.message = '该配置内容已损坏或缺失，建议删除后重新导入。';
      return;
    }
    if (!this.load(target)) { return; }
    this.editingId = '';
    this.confirmDeleteId = '';
    this.confirmClearAll = false;
    try {
      this.persistIndex(this.profiles, id);
      write(this.dir + PROFILE, JSON.stringify(target));
      this.message = '已切换到「' + this.activeProfileName() + '」。';
    } catch {
      this.message = '切换配置保存失败，请重试。';
    }
  }

  private startRename(meta: ProfileMeta): void {
    if (this.active || this.pending || this.busy) { return; }
    this.confirmDeleteId = '';
    this.editingId = meta.id;
    this.editingName = meta.name;
  }

  private saveRename(): void {
    const trimmed = this.editingName.trim();
    if (!trimmed) { this.message = '配置名称不能为空。'; return; }
    const updated: ProfileMeta[] = [];
    for (let i = 0; i < this.profiles.length; i++) {
      const p = this.profiles[i];
      const next = new ProfileMeta();
      next.id = p.id;
      next.name = p.id === this.editingId ? trimmed.substring(0, 32) : p.name;
      next.updatedAt = p.updatedAt;
      next.nodes = p.nodes;
      next.total = p.total;
      next.rules = p.rules;
      next.sources = p.sources;
      updated.push(next);
    }
    try {
      this.persistIndex(updated, this.activeId);
      this.editingId = '';
      this.editingName = '';
      this.message = '已重命名配置。';
    } catch {
      this.message = '重命名保存失败，请重试。';
    }
  }

  private deleteProfile(id: string): void {
    if (this.example || this.active || this.pending || this.busy) { return; }
    const remaining: ProfileMeta[] = [];
    for (let i = 0; i < this.profiles.length; i++) {
      if (this.profiles[i].id !== id) { remaining.push(this.profiles[i]); }
    }
    try {
      removeProfileSettings(this.dir, id);
      this.confirmDeleteId = '';
      if (this.editingId === id) { this.editingId = ''; }
      if (remaining.length === 0) {
        remove(this.dir + PROFILES_INDEX);
        remove(this.dir + PROFILE);
        remove(this.dir + REQUEST);
        remove(this.dir + STATUS);
        this.profiles = [];
        this.activeId = '';
        this.importOpen = true;
        this.resetLoadedState('已删除最后一个配置，可粘贴 HTTPS 订阅重新添加。');
      } else if (this.activeId === id) {
        const nextId = remaining[0].id;
        this.persistIndex(remaining, nextId);
        const nextSettings = loadProfileSettings(this.dir, nextId);
        if (nextSettings && nextSettings.yaml && this.load(nextSettings)) {
          write(this.dir + PROFILE, JSON.stringify(nextSettings));
          this.message = '已删除配置，当前已切换到「' + remaining[0].name + '」。';
        } else {
          this.resetLoadedState('已删除配置，请检查剩余配置。');
        }
      } else {
        this.persistIndex(remaining, this.activeId);
        this.message = '已删除所选配置。';
      }
    } catch {
      this.message = '删除配置失败，请重试。';
    }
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
        next.profileId = this.activeId;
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
        if (this.activeId) {
          saveProfileSettings(this.dir, this.activeId, next);
        }
        this.reflect(cmd);
        this.message = '已保存，下次启动时生效。';
      }
    } catch { this.message = '无法写入切换请求，请重试。'; }
  }

  private protocolLabel(name: string): string {
    if (!name) { return '恢复默认'; }
    const index = this.nodes.indexOf(name);
    if (index >= 0) { return this.protocols[index].toUpperCase(); }
    if (name === 'DIRECT') { return '直连'; }
    if (name === 'REJECT') { return '拒绝'; }
    return '策略组';
  }

  private latencyValue(group: string, name: string): number {
    if (!name || !group) { return 0; }
    const map = this.stats.latency[group];
    if (!map || !map[name]) { return 0; }
    return map[name];
  }

  private latencyText(group: string, name: string): string {
    const ms = this.latencyValue(group, name);
    if (ms === 0) { return ''; }
    return ms < 0 ? '超时' : ms + ' ms';
  }

  private latencyColor(group: string, name: string, selected: boolean): string {
    const ms = this.latencyValue(group, name);
    if (ms < 0 || ms > 600) { return selected ? '#FFD5CF' : '#C04747'; }
    if (ms > 250) { return selected ? '#FFE6B0' : '#B86B00'; }
    return selected ? '#BEF6E6' : '#1B8A5A';
  }

  private countText(name: string): string {
    if (!name || !this.stats.counts[name]) { return ''; }
    return this.stats.counts[name] + ' 次';
  }

  private groupKindLabel(kind: string): string {
    return kind === 'select' ? '手动选择' : kind === 'fallback' ? '故障转移' : '自动测速';
  }

  private groupSelectionText(group: Group): string {
    const pin = this.picks[group.name];
    const target = this.stats.effective[group.name];
    return (pin || '跟随订阅') + (target && pin !== target ? '  →  ' + target : '');
  }

  private pairItems(items: string[]): string[][] {
    const pairs: string[][] = [];
    for (let i = 0; i < items.length; i += 2) {
      if (i + 1 < items.length) {
        pairs.push([items[i], items[i + 1]]);
      } else {
        pairs.push([items[i]]);
      }
    }
    return pairs;
  }

  private groupOptionList(group: Group): string[] {
    const list: string[] = [''];
    for (let i = 0; i < group.members.length; i++) {
      list.push(group.members[i]);
    }
    return list;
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
      if (request === 'import') { this.importSubscription(false); }
      else if (request === 'replace') { this.importSubscription(true); }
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
      this.originalActiveId = this.activeId;
      if (!this.load(sample)) { this.original = undefined; return; }
      this.example = true;
      this.message = '试选节点或切换模式，示例不会联网或覆盖你的配置。';
    } else {
      this.example = false;
      const saved = this.original;
      const savedId = this.originalActiveId;
      this.original = undefined;
      this.originalActiveId = '';
      this.activeId = savedId;
      if (saved && saved.yaml) { this.load(saved); }
      else { this.resetLoadedState('粘贴 HTTPS 订阅地址以添加首个配置。'); }
    }
    this.scroller.scrollEdge(Edge.Top);
  }

  private async importSubscription(replaceCurrent: boolean): Promise<void> {
    if (!this.allowNetwork(replaceCurrent ? 'replace' : 'import')) { return; }
    this.busy = true;
    try {
      const yaml = await fetchText(this.url.trim());
      const info = callCore(0, -1, yaml);
      if (!info.startsWith('{')) {
        this.message = info;
        return;
      }
      const summary = JSON.parse(info) as Summary;
      const next = new Settings();
      next.yaml = yaml;

      let targetId = '';
      let targetName = '';
      const isReplace = replaceCurrent && this.activeId.length > 0 &&
        this.profiles.some((p: ProfileMeta) => p.id === this.activeId);

      if (isReplace) {
        targetId = this.activeId;
        const customName = this.profileName.trim();
        targetName = customName ? customName.substring(0, 32) : this.activeProfileName();
        copyChoice(next, this.data);
      } else {
        targetId = 'p_' + Date.now() + '_' + (this.profiles.length + 1);
        const customName = this.profileName.trim();
        targetName = customName ? customName.substring(0, 32) : this.nextDefaultName();
      }
      next.profileId = targetId;

      if (!this.load(next)) { return; }
      if (this.needsSets) {
        await this.fetchRuleSetsIntoCurrent();
      }

      const meta = new ProfileMeta();
      meta.id = targetId;
      meta.name = targetName;
      meta.updatedAt = Date.now();
      meta.nodes = summary.nodes.length;
      meta.total = summary.total;
      meta.rules = summary.rules;
      meta.sources = summary.sources.length;

      const updatedList: ProfileMeta[] = [];
      let replaced = false;
      for (let i = 0; i < this.profiles.length; i++) {
        if (this.profiles[i].id === targetId) {
          updatedList.push(meta);
          replaced = true;
        } else {
          updatedList.push(this.profiles[i]);
        }
      }
      if (!replaced) { updatedList.push(meta); }

      saveProfileSettings(this.dir, targetId, this.data);
      this.persistIndex(updatedList, targetId);
      write(this.dir + PROFILE, JSON.stringify(this.data));

      this.url = '';
      this.profileName = '';
      this.importOpen = false;
      this.editingId = '';
      this.confirmDeleteId = '';
      this.confirmClearAll = false;
      this.message = this.needsSets
        ? ((isReplace ? '已更新配置「' : '已添加配置「') + targetName + '」，但部分规则集下载失败，可稍后重试或先用全局模式。')
        : (isReplace
          ? '已更新配置「' + targetName + '」。'
          : '已添加并切换到配置「' + targetName + '」。');
    } catch {
      this.message = '无法下载订阅，请检查 HTTPS 地址和网络。';
    } finally {
      this.busy = false;
    }
  }

  private async fetchRuleSetsIntoCurrent(): Promise<boolean> {
    try {
      if (this.sources.length > 8) { throw new Error('limit'); }
      const sets: Record<string, string> = {};
      let size = 0;
      for (let i = 0; i < this.sources.length; i++) {
        const src = this.sources[i];
        const text = await fetchText(src.url);
        size += text.length;
        if (size > 12000000) { throw new Error('limit'); }
        sets[src.key] = text;
      }
      this.data.sets = sets;
      this.needsSets = false;
      return true;
    } catch {
      this.message = '规则集下载失败。可选择全局模式和指定节点。';
      return false;
    }
  }

  private async downloadRules(): Promise<void> {
    if (!this.allowNetwork('rules')) { return; }
    this.busy = true;
    try {
      const ok = await this.fetchRuleSetsIntoCurrent();
      if (ok && this.activeId) {
        saveProfileSettings(this.dir, this.activeId, this.data);
        write(this.dir + PROFILE, JSON.stringify(this.data));
        const updatedList: ProfileMeta[] = [];
        for (let i = 0; i < this.profiles.length; i++) {
          const p = this.profiles[i];
          const copy = new ProfileMeta();
          copy.id = p.id;
          copy.name = p.name;
          copy.updatedAt = p.id === this.activeId ? Date.now() : p.updatedAt;
          copy.nodes = p.nodes;
          copy.total = p.total;
          copy.rules = p.rules;
          copy.sources = p.sources;
          updatedList.push(copy);
        }
        this.persistIndex(updatedList, this.activeId);
        this.message = '规则集已载入并保存。';
      }
    } finally {
      this.busy = false;
    }
  }

  private async start(): Promise<void> {
    if (!this.allowNetwork('start')) { return; }
    this.busy = true;
    try {
      if (this.needsSets && this.mode === 0) {
        const ok = await this.fetchRuleSetsIntoCurrent();
        if (!ok || this.needsSets) { return; }
      }
      this.data.selected = this.selected;
      this.data.profileId = this.activeId;
      const payload = JSON.stringify(this.data);
      const err = callCore(1, -1, payload);
      if (err) { this.message = err; return; }
      write(this.dir + PROFILE, payload);
      if (this.activeId) {
        saveProfileSettings(this.dir, this.activeId, this.data);
      }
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

  private clearAllData(): void {
    if (this.example || this.active || this.pending || this.busy) { return; }
    try {
      for (let i = 0; i < this.profiles.length; i++) {
        removeProfileSettings(this.dir, this.profiles[i].id);
      }
      remove(this.dir + PROFILES_INDEX);
      remove(this.dir + PROFILE);
      remove(this.dir + REQUEST);
      remove(this.dir + STATUS);
    } catch {
      this.message = '清除失败，请在系统设置中清除应用数据。';
      return;
    }
    this.profiles = [];
    this.activeId = '';
    this.url = '';
    this.profileName = '';
    this.editingId = '';
    this.confirmDeleteId = '';
    this.confirmClearAll = false;
    this.importOpen = true;
    this.resetLoadedState('已清除全部本地配置。');
  }

  private current(group: string, name: string): boolean {
    if (group) { return (this.picks[group] || '') === name; }
    return this.selected === name;
  }

  @Builder
  optionCard(group: string, name: string) {
    Column({ space: 6 }) {
      Row({ space: 8 }) {
        Text(name || '跟随订阅')
          .layoutWeight(1)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.current(group, name) ? '#FFFFFF' : '#17364C')
        Text(this.current(group, name) ? '✓' : '○')
          .fontSize(16)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.current(group, name) ? '#57E2BD' : '#8DA5B3')
      }.width('100%')

      Row({ space: 8 }) {
        Text(this.protocolLabel(name))
          .fontSize(11)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.current(group, name) ? '#BEF6E6' : '#4C6B7E')
          .backgroundColor(this.current(group, name) ? '#1F6F78' : '#E2EDF3')
          .padding({ left: 7, right: 7, top: 2, bottom: 2 })
          .borderRadius(6)
        Blank()
        if (this.latencyText(group, name)) {
          Text(this.latencyText(group, name))
            .fontSize(12)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.latencyColor(group, name, this.current(group, name)))
        }
        if (this.countText(name)) {
          Text(this.countText(name))
            .fontSize(12)
            .fontColor(this.current(group, name) ? '#D8F6EE' : '#5D7A8C')
        }
      }.width('100%')
    }
    .width('100%')
    .padding({ left: 14, right: 14, top: 12, bottom: 12 })
    .borderRadius(14)
    .backgroundColor(this.current(group, name) ? '#155A63' : '#F3F7FA')
    .border({ width: 1, color: this.current(group, name) ? '#217882' : '#E0EBF1' })
    .onClick(() => { this.change(group ? 0 : 1, group, name); })
  }

  @Builder
  nodeCollection(group: string, items: string[]) {
    if (this.isWideTablet()) {
      Column({ space: 10 }) {
        ForEach(this.pairItems(items), (pair: string[]) => {
          Row({ space: 10 }) {
            Column() {
              this.optionCard(group, pair[0])
            }.layoutWeight(1)
            if (pair.length > 1) {
              Column() {
                this.optionCard(group, pair[1])
              }.layoutWeight(1)
            } else {
              Blank().layoutWeight(1)
            }
          }.width('100%').alignItems(VerticalAlign.Top)
        }, (pair: string[]) => group + ':' + pair.join('|') + ':' + (this.picks[group] || '') + ':' + this.selected + ':' + this.lastStats)
      }.width('100%')
    } else {
      Column({ space: 9 }) {
        ForEach(items, (name: string) => {
          this.optionCard(group, name)
        }, (name: string) => group + ':' + name + ':' + (this.picks[group] || '') + ':' + this.selected + ':' + this.lastStats)
      }.width('100%')
    }
  }

  @Builder
  modeButton(label: string, index: number) {
    Button(label)
      .layoutWeight(1)
      .height(40)
      .fontSize(15)
      .fontWeight(this.mode === index ? FontWeight.Bold : FontWeight.Medium)
      .backgroundColor(this.mode === index ? '#155A63' : '#EFF4F8')
      .fontColor(this.mode === index ? '#FFFFFF' : '#17364C')
      .onClick(() => { if (this.mode !== index) { this.change(index); } })
  }

  @Builder
  statusCard() {
    Column({ space: 14 }) {
      Row({ space: 8 }) {
        Row()
          .width(10)
          .height(10)
          .borderRadius(5)
          .backgroundColor(this.active ? '#57E2BD' : this.pending ? '#FFD166' : '#95A8B9')
        Text(this.example ? '离线示例' : this.active ? 'VPN 运行中' : this.pending ? '等待授权' : '未连接')
          .fontSize(21)
          .fontWeight(FontWeight.Bold)
          .fontColor('#F3FAFF')
        Blank()
        Text(this.activeProfileName())
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .constraintSize({ maxWidth: 140 })
          .fontSize(12)
          .fontWeight(FontWeight.Medium)
          .fontColor('#A9F3DC')
          .backgroundColor('#102A3D')
          .padding({ left: 10, right: 10, top: 4, bottom: 4 })
          .borderRadius(12)
      }.width('100%')

      if (this.active) {
        Row({ space: 10 }) {
          Column({ space: 2 }) {
            Text('直连 TCP').fontSize(12).fontColor('#93B2CA')
            Text('' + this.stats.direct).fontSize(20).fontWeight(FontWeight.Bold).fontColor('#F3FAFF')
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)
          .padding({ left: 14, right: 14, top: 10, bottom: 10 })
          .borderRadius(14)
          .backgroundColor('#102A3D')

          Column({ space: 2 }) {
            Text('代理 TCP').fontSize(12).fontColor('#93B2CA')
            Text('' + this.stats.proxy).fontSize(20).fontWeight(FontWeight.Bold).fontColor('#57E2BD')
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)
          .padding({ left: 14, right: 14, top: 10, bottom: 10 })
          .borderRadius(14)
          .backgroundColor('#102A3D')
        }.width('100%')
      }

      Text(this.message)
        .fontSize(14)
        .fontColor('#C6DAE8')
        .width('100%')
        .lineHeight(21)

      if (this.example) {
        Button('退出示例')
          .width('100%')
          .height(48)
          .backgroundColor('#57E2BD')
          .fontColor('#0C2131')
          .fontWeight(FontWeight.Bold)
          .onClick(() => { this.toggleExample(); })
      } else {
        Button(this.active || this.pending ? '停止 VPN' : '启动 VPN')
          .width('100%')
          .height(48)
          .backgroundColor(this.active || this.pending ? '#FFB5A7' : '#57E2BD')
          .fontColor('#0C2131')
          .fontWeight(FontWeight.Bold)
          .enabled(!this.busy && (this.active || this.pending || this.nodes.length > 0))
          .onClick(() => { if (this.active || this.pending) { this.stop(); } else { this.start(); } })
      }
    }
    .padding(20)
    .borderRadius(22)
    .backgroundColor('#17364C')
    .border({ width: 1, color: '#244A64' })
    .width('100%')
  }

  @Builder
  quickProfileStrip() {
    if (!this.example && this.profiles.length > 1) {
      Column({ space: 10 }) {
        Row() {
          Text('快速切换配置').fontSize(14).fontWeight(FontWeight.Bold).fontColor('#D9EAF5')
          Blank()
          Text(this.active ? '停止 VPN 后可切换' : this.profiles.length + ' 个配置')
            .fontSize(12).fontColor('#8FB0C8')
        }.width('100%')
        Scroll() {
          Row({ space: 8 }) {
            ForEach(this.profiles, (p: ProfileMeta) => {
              Button(p.name)
                .height(36)
                .fontSize(13)
                .fontWeight(this.activeId === p.id ? FontWeight.Bold : FontWeight.Medium)
                .backgroundColor(this.activeId === p.id ? '#57E2BD' : '#17364C')
                .fontColor(this.activeId === p.id ? '#0C2131' : '#D9EAF5')
                .enabled(!this.active && !this.pending && !this.busy)
                .onClick(() => { this.switchProfile(p.id); })
            }, (p: ProfileMeta) => p.id + ':' + p.name + ':' + (this.activeId === p.id ? '1' : '0'))
          }
        }.scrollable(ScrollDirection.Horizontal).scrollBar(BarState.Off).width('100%')
      }.width('100%')
    }
  }

  @Builder
  profileRow(p: ProfileMeta) {
    Column({ space: 10 }) {
      Row({ space: 10 }) {
        Column({ space: 4 }) {
          Row({ space: 6 }) {
            Text(p.name)
              .fontSize(15)
              .fontWeight(FontWeight.Bold)
              .fontColor(this.activeId === p.id ? '#FFFFFF' : '#17364C')
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)
            if (this.activeId === p.id) {
              Text('当前')
                .fontSize(11)
                .fontWeight(FontWeight.Bold)
                .fontColor('#0C2131')
                .backgroundColor('#57E2BD')
                .padding({ left: 7, right: 7, top: 2, bottom: 2 })
                .borderRadius(8)
            }
          }.width('100%')
          Text(p.nodes + ' / ' + p.total + ' 节点  ·  ' + p.rules + ' 规则' +
            (p.updatedAt > 0 ? '  ·  ' + formatTime(p.updatedAt) : ''))
            .fontSize(12)
            .fontColor(this.activeId === p.id ? '#C8F4EA' : '#567486')
            .width('100%')
        }.layoutWeight(1)
          .onClick(() => { this.switchProfile(p.id); })
      }.width('100%')

      if (this.editingId === p.id) {
        Row({ space: 8 }) {
          TextInput({ text: this.editingName, placeholder: '输入配置名称' })
            .layoutWeight(1)
            .height(38)
            .fontSize(14)
            .backgroundColor('#FFFFFF')
            .onChange((v: string) => { this.editingName = v; })
            .onSubmit(() => { this.saveRename(); })
          Button('保存')
            .height(36)
            .fontSize(13)
            .backgroundColor('#57E2BD')
            .fontColor('#0C2131')
            .onClick(() => { this.saveRename(); })
          Button('取消')
            .height(36)
            .fontSize(13)
            .backgroundColor(this.activeId === p.id ? '#1F6F78' : '#E3ECF1')
            .fontColor(this.activeId === p.id ? '#FFFFFF' : '#17364C')
            .onClick(() => { this.editingId = ''; this.editingName = ''; })
        }.width('100%')
      } else if (this.confirmDeleteId === p.id) {
        Row({ space: 8 }) {
          Text('确认删除该配置？')
            .fontSize(13)
            .fontColor(this.activeId === p.id ? '#FFD5CF' : '#A04442')
            .layoutWeight(1)
          Button('确认删除')
            .height(34)
            .fontSize(12)
            .backgroundColor('#C94A48')
            .fontColor('#FFFFFF')
            .onClick(() => { this.deleteProfile(p.id); })
          Button('取消')
            .height(34)
            .fontSize(12)
            .backgroundColor(this.activeId === p.id ? '#1F6F78' : '#E3ECF1')
            .fontColor(this.activeId === p.id ? '#FFFFFF' : '#17364C')
            .onClick(() => { this.confirmDeleteId = ''; })
        }.width('100%')
      } else {
        Row({ space: 8 }) {
          if (this.activeId !== p.id) {
            Button('使用此配置')
              .height(32)
              .fontSize(12)
              .backgroundColor('#E1F3EF')
              .fontColor('#155A63')
              .onClick(() => { this.switchProfile(p.id); })
          }
          Blank()
          Button('重命名')
            .height(32)
            .fontSize(12)
            .backgroundColor(this.activeId === p.id ? '#1F6F78' : '#E8F0F4')
            .fontColor(this.activeId === p.id ? '#E6FAF4' : '#355468')
            .onClick(() => { this.startRename(p); })
          Button('删除')
            .height(32)
            .fontSize(12)
            .backgroundColor(this.activeId === p.id ? '#244A54' : '#FBECEB')
            .fontColor(this.activeId === p.id ? '#FFD5CF' : '#A04442')
            .onClick(() => { this.editingId = ''; this.confirmDeleteId = p.id; })
        }.width('100%')
      }
    }
    .width('100%')
    .padding(14)
    .borderRadius(16)
    .backgroundColor(this.activeId === p.id ? '#155A63' : '#F3F7FA')
    .border({ width: 1, color: this.activeId === p.id ? '#217882' : '#E0EBF1' })
  }

  @Builder
  profilesCard() {
    Column({ space: 14 }) {
      Row({ space: 8 }) {
        Text('配置管理').fontSize(18).fontWeight(FontWeight.Bold).fontColor('#17364C')
        if (this.profiles.length > 0) {
          Text('' + this.profiles.length)
            .fontSize(12)
            .fontWeight(FontWeight.Bold)
            .fontColor('#155A63')
            .backgroundColor('#DFF4EE')
            .padding({ left: 8, right: 8, top: 2, bottom: 2 })
            .borderRadius(10)
        }
        Blank()
        if (this.profiles.length > 0) {
          Button(this.importOpen ? '收起导入' : '+ 导入配置')
            .height(34)
            .fontSize(13)
            .backgroundColor(this.importOpen ? '#EAF1F5' : '#155A63')
            .fontColor(this.importOpen ? '#17364C' : '#FFFFFF')
            .onClick(() => { this.importOpen = !this.importOpen; })
        }
      }.width('100%')

      if (this.profiles.length > 0) {
        Column({ space: 10 }) {
          ForEach(this.profiles, (p: ProfileMeta) => {
            this.profileRow(p)
          }, (p: ProfileMeta) => p.id + '|' + p.name + '|' + p.nodes + '|' + p.rules + '|' + p.updatedAt + '|' +
            (this.activeId === p.id ? '1' : '0') + '|' + (this.editingId === p.id ? 'e' : '') + '|' +
            (this.confirmDeleteId === p.id ? 'd' : ''))
        }.width('100%')
      }

      if (this.importOpen || this.profiles.length === 0) {
        Column({ space: 10 }) {
          if (this.profiles.length > 0) {
            Divider().color('#E1ECF1')
            Text('导入新配置或覆盖当前配置').fontSize(14).fontWeight(FontWeight.Bold).fontColor('#17364C').width('100%')
          }
          TextInput({ text: this.profileName, placeholder: '配置名称（可选，留空自动命名）' })
            .height(42)
            .fontSize(14)
            .onChange((s: string) => { this.profileName = s; })
          TextInput({ text: this.url, placeholder: 'HTTPS 订阅地址（https://…）' })
            .type(InputType.Password)
            .height(42)
            .fontSize(14)
            .onChange((s: string) => { this.url = s; })

          if (this.profiles.length > 0 && this.activeId) {
            Row({ space: 10 }) {
              Button(this.busy ? '处理中…' : '新增配置')
                .layoutWeight(1)
                .height(42)
                .fontSize(14)
                .backgroundColor('#155A63')
                .fontColor('#FFFFFF')
                .enabled(this.url.trim().length > 8 && !this.busy)
                .onClick(() => { this.importSubscription(false); })
              Button('覆盖当前')
                .layoutWeight(1)
                .height(42)
                .fontSize(14)
                .backgroundColor('#E1F3EF')
                .fontColor('#155A63')
                .enabled(this.url.trim().length > 8 && !this.busy)
                .onClick(() => { this.importSubscription(true); })
            }.width('100%')
          } else {
            Button(this.busy ? '处理中…' : '读取订阅并保存配置')
              .width('100%')
              .height(44)
              .fontSize(15)
              .backgroundColor('#155A63')
              .fontColor('#FFFFFF')
              .enabled(this.url.trim().length > 8 && !this.busy)
              .onClick(() => { this.importSubscription(false); })
          }
        }.width('100%')
      }

      if (this.sourceCount > 0) {
        Button(this.needsSets ? '下载缺失的规则集' : '更新当前配置规则集')
          .backgroundColor('#E1F3EF')
          .fontColor('#155A63')
          .width('100%')
          .height(40)
          .fontSize(14)
          .onClick(() => { this.downloadRules(); })
      }

      Text(this.active ? '停止 VPN 后可切换、导入、重命名或删除配置。' :
        '仅导入可信 HTTPS 订阅。自动下载所需规则集，凭据和规则以明文保存在应用私有目录，不另存订阅链接。')
        .fontSize(12)
        .fontColor('#526F80')
        .lineHeight(19)
        .width('100%')

      if (!this.isTablet()) {
        Button('体验离线示例')
          .width('100%')
          .height(40)
          .fontSize(14)
          .backgroundColor('#E1F3EF')
          .fontColor('#155A63')
          .onClick(() => { this.toggleExample(); })
      }

      if (this.confirmClearAll) {
        Row({ space: 8 }) {
          Text('确认清除全部配置？').fontSize(13).fontColor('#A04442').layoutWeight(1)
          Button('确认清除')
            .height(36)
            .fontSize(13)
            .backgroundColor('#C94A48')
            .fontColor('#FFFFFF')
            .onClick(() => { this.clearAllData(); })
          Button('取消')
            .height(36)
            .fontSize(13)
            .backgroundColor('#EAF1F5')
            .fontColor('#17364C')
            .onClick(() => { this.confirmClearAll = false; })
        }.width('100%')
      } else {
        Row({ space: 8 }) {
          Button('内核自检')
            .layoutWeight(1)
            .height(38)
            .fontSize(13)
            .backgroundColor('#F1F5F8')
            .fontColor('#155A63')
            .onClick(() => { this.checkCore(); })
          Button('清除全部配置')
            .layoutWeight(1)
            .height(38)
            .fontSize(13)
            .backgroundColor('#FDF2F1')
            .fontColor('#A04442')
            .enabled(this.profiles.length > 0 || this.nodes.length > 0)
            .onClick(() => { this.confirmClearAll = true; })
        }.width('100%')
      }
    }
    .padding(20)
    .backgroundColor('#FFFFFF')
    .borderRadius(22)
    .width('100%')
    .enabled(!this.active && !this.pending && !this.busy)
  }

  @Builder
  routingCard() {
    Column({ space: 14 }) {
      Row({ space: 8 }) {
        Column({ space: 3 }) {
          Text('路由与节点').fontSize(18).fontWeight(FontWeight.Bold).fontColor('#17364C')
          Text(this.nodes.length + ' / ' + this.total + ' 可用节点  ·  ' + this.rules + ' 条规则' +
            (this.sourceCount > 0 ? '  ·  ' + this.sourceCount + ' 规则集' : ''))
            .fontSize(12)
            .fontColor('#4D6C80')
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)

        if (this.active && this.testable && this.mode === 0) {
          Button('重新测速')
            .height(36)
            .fontSize(13)
            .backgroundColor('#DFF4EE')
            .fontColor('#155A63')
            .onClick(() => { this.change(0, '', '', true); })
        }
      }.width('100%')

      Row({ space: 8 }) {
        this.modeButton('规则', 0)
        this.modeButton('全局', 1)
        this.modeButton('直连', 2)
      }.width('100%')

      if (this.mode === 0) {
        Text('按订阅顺序匹配，首条命中生效。' + (this.needsSets ? ' 当前缺少外部规则集，请先下载。' : ''))
          .width('100%')
          .fontSize(13)
          .fontColor(this.needsSets ? '#B85C00' : '#426179')

        ForEach(this.groups, (g: Group) => {
          Column({ space: 10 }) {
            Row({ space: 10 }) {
              Column({ space: 5 }) {
                Row({ space: 8 }) {
                  Text(g.name)
                    .fontSize(16)
                    .fontWeight(FontWeight.Bold)
                    .fontColor('#17364C')
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                  Text(this.groupKindLabel(g.kind))
                    .fontSize(11)
                    .fontWeight(FontWeight.Medium)
                    .fontColor('#155A63')
                    .backgroundColor('#E2F4EF')
                    .padding({ left: 7, right: 7, top: 2, bottom: 2 })
                    .borderRadius(6)
                }
                Text(this.groupSelectionText(g))
                  .fontSize(13)
                  .fontColor('#267367')
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .width('100%')
              }.layoutWeight(1).alignItems(HorizontalAlign.Start)

              Text(this.expanded === g.name ? '收起 ▲' : '展开 ▼')
                .fontSize(12)
                .fontWeight(FontWeight.Medium)
                .fontColor('#4D6C80')
                .padding({ left: 10, right: 10, top: 6, bottom: 6 })
                .borderRadius(10)
                .backgroundColor('#EDF3F7')
            }
            .width('100%')
            .onClick(() => { this.expanded = this.expanded === g.name ? '' : g.name; })

            if (this.expanded === g.name) {
              this.nodeCollection(g.name, this.groupOptionList(g))
            }
          }
          .width('100%')
          .padding(14)
          .borderRadius(16)
          .backgroundColor('#FAFCFD')
          .border({ width: 1, color: '#E2EDF2' })
        }, (g: Group) => JSON.stringify(g) + ':' + (this.expanded === g.name ? '1' : '0') + ':' +
          (this.picks[g.name] || '') + ':' + this.lastStats + ':' + (this.isWideTablet() ? 'w' : 'n'))

        if (this.groups.length === 0) {
          Text('订阅未提供可选策略组，按规则指定的出口连接。')
            .fontColor('#426179')
            .fontSize(14)
            .width('100%')
        }
      } else if (this.mode === 1) {
        Text('全部流量使用下方所选节点，切回规则模式会恢复各策略组选择。')
          .fontSize(13)
          .fontColor('#426179')
          .width('100%')
        this.nodeCollection('', this.nodes)
      } else {
        Column({ space: 8 }) {
          Text('直连模式已开启').fontSize(16).fontWeight(FontWeight.Bold).fontColor('#17364C')
          Text('所有网络流量将绕过代理节点直接连接，订阅中的分流规则暂时不生效。随时可切回规则或全局模式。')
            .fontSize(14)
            .fontColor('#4D6C80')
            .lineHeight(22)
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
        .padding(18)
        .borderRadius(16)
        .backgroundColor('#F3F7FA')
      }
    }
    .padding(20)
    .backgroundColor('#FFFFFF')
    .borderRadius(22)
    .width('100%')
    .enabled(!this.busy && !this.pending && !this.waiting)
  }

  @Builder
  emptyWorkspaceCard() {
    Column({ space: 18 }) {
      Column({ space: 6 }) {
        Text('欢迎使用 Clash Rust for HarmonyOS')
          .fontSize(22)
          .fontWeight(FontWeight.Bold)
          .fontColor('#17364C')
        Text('基于 Rust 重建 Clash Meta 核心能力，支持多配置管理、规则分流、在线切节点与平板双栏布局。')
          .fontSize(14)
          .fontColor('#4D6C80')
          .lineHeight(22)
      }.width('100%').alignItems(HorizontalAlign.Start)

      Column({ space: 12 }) {
        this.guideStep('1', '导入一个或多个配置', '在左侧粘贴可信的 Clash 格式 HTTPS 订阅地址，支持自定义名称并随时切换不同配置。')
        this.guideStep('2', '灵活配置路由与策略组', '支持规则分流、全局代理与直连模式，平板宽屏下自动以双列卡片展示节点与延迟。')
        this.guideStep('3', '启动 VPN 在线切换', 'VPN 运行中可直接切换节点或路由模式，无需断开重连。')
      }.width('100%')

      Button('先体验离线示例（无需联网）')
        .width('100%')
        .height(46)
        .fontSize(15)
        .fontWeight(FontWeight.Bold)
        .backgroundColor('#E1F3EF')
        .fontColor('#155A63')
        .onClick(() => { this.toggleExample(); })
    }
    .padding(26)
    .backgroundColor('#FFFFFF')
    .borderRadius(22)
    .width('100%')
  }

  @Builder
  guideStep(num: string, title: string, desc: string) {
    Row({ space: 12 }) {
      Text(num)
        .width(28)
        .height(28)
        .textAlign(TextAlign.Center)
        .fontSize(14)
        .fontWeight(FontWeight.Bold)
        .fontColor('#FFFFFF')
        .backgroundColor('#155A63')
        .borderRadius(14)
      Column({ space: 3 }) {
        Text(title).fontSize(15).fontWeight(FontWeight.Bold).fontColor('#17364C')
        Text(desc).fontSize(13).fontColor('#526F80').lineHeight(20)
      }.layoutWeight(1).alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .alignItems(VerticalAlign.Top)
    .padding(14)
    .borderRadius(14)
    .backgroundColor('#F4F8FA')
  }

  @Builder
  privacyPage() {
    Scroll() {
      Column({ space: 16 }) {
        Row() {
          Text('隐私与网络使用').fontSize(24).fontWeight(FontWeight.Bold).fontColor('#F3FAFF').layoutWeight(1)
          Button('返回').fontColor('#A3F5DB').backgroundColor('#17364C').height(40)
            .onClick(() => { this.notice = false; this.action = ''; })
        }.width('100%')
        Column({ space: 12 }) {
          ForEach(NOTICE, (para: string, i: number) => {
            Text(para).width('100%').fontSize(i % 2 === 0 ? 17 : 15)
              .fontWeight(i % 2 === 0 ? FontWeight.Bold : FontWeight.Normal)
              .fontColor(i % 2 === 0 ? '#155A63' : '#29485E').lineHeight(23)
          })
        }.padding(22).borderRadius(22).backgroundColor('#FFFFFF')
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
      }.width('100%').constraintSize({ maxWidth: this.isTablet() ? 760 : 600 }).padding(22)
    }.width('100%').height('100%').align(Alignment.Top)
  }

  @Builder
  tabletHome() {
    Column() {
      Column({ space: 16 }) {
        // Top Header Bar
        Row({ space: 12 }) {
          Row({ space: 10 }) {
            Text('Clash Rust').fontSize(26).fontWeight(FontWeight.Bold).fontColor('#F3FAFF')
            Text('for HarmonyOS · ' + VERSION_LABEL)
              .fontSize(13)
              .fontColor('#93B2CA')
              .backgroundColor('#17364C')
              .padding({ left: 10, right: 10, top: 5, bottom: 5 })
              .borderRadius(12)
          }
          Blank()
          Button(this.example ? '退出示例' : '离线示例')
            .fontSize(13)
            .fontColor(this.example ? '#0C2131' : '#A9F3DC')
            .backgroundColor(this.example ? '#57E2BD' : '#17364C')
            .height(38)
            .enabled(!this.active && !this.busy && !this.pending && !this.waiting)
            .onClick(() => { this.toggleExample(); })
          Button('隐私说明')
            .fontSize(13)
            .fontColor('#BFD4E4')
            .backgroundColor('#17364C')
            .height(38)
            .enabled(!this.busy && !this.pending)
            .onClick(() => { this.showNotice(); })
        }.width('100%')

        // Two-column Adaptive Workspace
        Row({ space: 20 }) {
          Scroll(this.leftScroller) {
            Column({ space: 16 }) {
              this.statusCard()
              if (!this.example) {
                this.profilesCard()
              } else {
                Column({ space: 8 }) {
                  Text('离线示例说明').fontSize(16).fontWeight(FontWeight.Bold).fontColor('#17364C')
                  Text('当前处于离线示例模式，你可以在右侧体验策略组展开、双列节点选择以及规则 / 全局 / 直连模式切换。所有操作都不会联网，也不会改动你已保存的配置。')
                    .fontSize(13)
                    .fontColor('#526F80')
                    .lineHeight(20)
                }
                .width('100%')
                .alignItems(HorizontalAlign.Start)
                .padding(20)
                .borderRadius(22)
                .backgroundColor('#FFFFFF')
              }
            }.width('100%').padding({ bottom: 16 })
          }
          .width(this.viewportWidth >= 1080 ? 396 : 340)
          .height('100%')
          .align(Alignment.Top)
          .scrollBar(BarState.Off)

          Scroll(this.scroller) {
            Column({ space: 16 }) {
              if (this.nodes.length > 0) {
                this.routingCard()
              } else {
                this.emptyWorkspaceCard()
              }
            }.width('100%').padding({ bottom: 16 })
          }
          .layoutWeight(1)
          .height('100%')
          .align(Alignment.Top)
          .scrollBar(BarState.Auto)
        }
        .width('100%')
        .layoutWeight(1)
        .alignItems(VerticalAlign.Top)
      }
      .width('100%')
      .height('100%')
      .constraintSize({ maxWidth: 1320 })
      .padding({ left: 24, right: 24, top: 18, bottom: 12 })
    }
    .width('100%')
    .height('100%')
    .alignItems(HorizontalAlign.Center)
  }

  @Builder
  phoneHome() {
    Scroll(this.scroller) {
      Column({ space: 16 }) {
        Row({ space: 8 }) {
          Column({ space: 2 }) {
            Text('Clash Rust').fontSize(26).fontWeight(FontWeight.Bold).fontColor('#F3FAFF')
            Text('for HarmonyOS · ' + VERSION_LABEL).fontSize(12).fontColor('#8FB0C8')
          }.alignItems(HorizontalAlign.Start)
          Blank()
          Button('隐私说明')
            .fontSize(13)
            .fontColor('#BFD4E4')
            .backgroundColor('#17364C')
            .height(38)
            .enabled(!this.busy && !this.pending)
            .onClick(() => { this.showNotice(); })
        }.width('100%')

        this.statusCard()
        this.quickProfileStrip()

        if (this.nodes.length > 0) {
          this.routingCard()
        }

        if (!this.example) {
          this.profilesCard()
        }
      }
      .width('100%')
      .constraintSize({ maxWidth: 640 })
      .padding({ left: 18, right: 18, top: 18, bottom: 24 })
    }
    .width('100%')
    .height('100%')
    .align(Alignment.Top)
  }

  build() {
    // Only the paint layer extends under system UI. The scroll viewport stays safe.
    Stack() {
      if (this.notice) {
        this.privacyPage()
      } else if (this.isTablet()) {
        this.tabletHome()
      } else {
        this.phoneHome()
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.background'))
    .expandSafeArea([SafeAreaType.SYSTEM, SafeAreaType.CUTOUT],
      [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM, SafeAreaEdge.START, SafeAreaEdge.END])
    .onAreaChange((_oldVal: Area, newVal: Area) => {
      const w = typeof newVal.width === 'number' ? newVal.width : 0;
      if (w > 0 && Math.abs(w - this.viewportWidth) >= 2) {
        const wasTablet = this.viewportWidth >= 720;
        this.viewportWidth = w;
        if (!wasTablet && w >= 720 && !this.expanded && this.groups.length > 0) {
          this.expanded = this.groups[0].name;
        }
      }
    })
  }
}
