import { vpnExtension, VpnExtensionAbility, connection } from '@kit.NetworkKit';
import { Want } from '@kit.AbilityKit';
import { callCore } from 'libclashrust.so';
import {
  BUNDLE, PROFILE, STATUS, REQUEST, Live, Command, Settings, Choice,
  copyChoice, profilePath, read, write, remove
} from './Store';

function route(address: string, family: number): connection.RouteInfo {
  return {
    interface: '', destination: { address: { address: address, family: family }, prefixLength: 0 },
    gateway: { address: address, family: family }, hasGateway: false, isDefaultRoute: true
  };
}

export default class TunnelAbility extends VpnExtensionAbility {
  private vpn?: vpnExtension.VpnConnection;
  private timer: number = -1;
  private stopped: boolean = false;

  private live: Live = new Live();
  private settings: Settings = new Settings();

  onCreate(want: Want): void {
    this.openTunnel();
  }

  private async openTunnel(): Promise<void> {
    try {
      const data = read(this.context.filesDir + PROFILE);
      if (!data || callCore(1, -1, data)) { throw new Error('config'); }
      const vpn = vpnExtension.createVpnConnection(this.context);
      this.vpn = vpn;
      const config: vpnExtension.VpnConfig = {
        addresses: [
          { address: { address: '10.79.0.1', family: 1 }, prefixLength: 30 },
          { address: { address: 'fd77:79::1', family: 2 }, prefixLength: 126 }
        ],
        routes: [route('0.0.0.0', 1), route('::', 2)],
        dnsAddresses: ['10.79.0.2'], mtu: 1500, isBlocking: false,
        isIPv4Accepted: true, isIPv6Accepted: true, blockedApplications: [BUNDLE]
      };
      const fd = await vpn.create(config);
      if (this.stopped) { await vpn.destroy(); return; }
      if (callCore(2, fd, data)) { throw new Error('tun'); }
      this.settings = JSON.parse(data) as Settings;
      this.live.session = Date.now().toString();
      copyChoice(this.live, this.settings);
      remove(this.context.filesDir + REQUEST);
      this.heartbeat();
      if (this.stopped) { return; }
      this.timer = setInterval(() => { this.process(); }, 300);
    } catch {
      if (!this.stopped) { this.closeTunnel('failed'); }
    }
  }

  private process(): void {
    if (this.stopped) { return; }
    const dir = this.context.filesDir;
    const raw = read(dir + REQUEST);
    if (raw.length > 0) {
      try {
        const c = JSON.parse(raw) as Command;
        if (c.session === this.live.session && c.id !== this.live.ack) {
          this.live.ack = c.id;
          this.live.error = c.expires < Date.now() ? '请求已过期，请重试。' :
            callCore(c.retest ? 7 : 5, -1, raw);
          if (!this.live.error && !c.retest) {
            const before = new Choice();
            copyChoice(before, this.live);
            try {
              copyChoice(this.settings, c);
              const serialized = JSON.stringify(this.settings);
              write(dir + PROFILE, serialized);
              if (this.settings.profileId) {
                write(dir + profilePath(this.settings.profileId), serialized);
              }
              copyChoice(this.live, c);
            } catch {
              copyChoice(this.settings, before);
              this.live.error = '保存失败，保留原策略。';
              if (callCore(5, -1, JSON.stringify(before))) { this.closeTunnel('failed'); return; }
            }
          }
          try { remove(dir + REQUEST); } catch {}
          this.heartbeat();
          return;
        }
      } catch { this.live.error = '切换请求异常。'; }
    }
    if (Date.now() - this.live.stamp >= 2400) { this.heartbeat(); }
  }

  private heartbeat(): void {
    if (callCore(4, -1, '') !== 'running') { this.closeTunnel('failed'); return; }
    try {
      this.live.stamp = Date.now();
      this.live.stats = callCore(6, -1, '');
      write(this.context.filesDir + STATUS, JSON.stringify(this.live));
    }
    catch { this.closeTunnel('failed'); }
  }

  private closeTunnel(state: string): void {
    this.stopped = true;
    clearInterval(this.timer);
    callCore(3, -1, '');
    this.vpn?.destroy().catch(() => {});
    this.vpn = undefined;
    try { write(this.context.filesDir + STATUS, state); remove(this.context.filesDir + REQUEST); } catch {}
  }

  onDestroy(): void { this.closeTunnel(''); }
}
