// Offline walkthrough. The reserved names and sample key cannot be used by the tunnel.
export const EXAMPLE = [
  'proxies:',
  '  - {name: 办公网, type: trojan, server: office.invalid, port: 443, password: sample}',
  '  - {name: 实验室, type: vless, server: lab.invalid, port: 443, tls: true, uuid: 11111111-1111-4111-8111-111111111111}',
  '  - {name: 备用线路, type: hysteria2, server: backup.invalid, port: 443, password: sample}',
  'proxy-groups:',
  '  - {name: 工作流量, type: select, proxies: [自动选择, 办公网, 实验室, 备用线路, DIRECT]}',
  '  - {name: 资源下载, type: select, proxies: [主备切换, 实验室, DIRECT]}',
  '  - {name: 自动选择, type: url-test, proxies: [办公网, 实验室, 备用线路], url: https://test.invalid/, interval: 300}',
  '  - {name: 主备切换, type: fallback, proxies: [办公网, 备用线路], url: https://test.invalid/, interval: 300}',
  'rules:',
  '  - DOMAIN-SUFFIX,office.invalid,工作流量',
  '  - DOMAIN,files.invalid,资源下载',
  '  - IP-CIDR,192.168.0.0/16,DIRECT,no-resolve',
  '  - MATCH,DIRECT'
].join('\n');

export const NOTICE = [
  '订阅与规则',
  '点击读取订阅时，应用会通过 HTTPS 访问你输入的完整地址，并下载订阅引用的规则集。服务方可看到来源 IP 和请求信息。请只使用可信且有权使用的配置。',
  'VPN 与测速',
  '经系统授权后，VPN 在后台处理设备流量（本应用除外），根据域名、IP 和端口分流。代理节点可获知目标地址和未加密内容。直连请求使用当前网络。测速会经节点请求订阅指定的 HTTP 或 HTTPS 地址。停止 VPN 可结束转发和测速。',
  '本地存储',
  '保存策略或启动时，订阅配置、节点凭据和规则以明文保存在应用私有目录。运行状态含节点名、延迟和连接次数。应用不另存输入的订阅链接，不设开发者统计或访问历史上传服务。配置本身可能含敏感链接。',
  '你的选择',
  '可拒绝联网并使用离线示例。停止 VPN 后可在此撤回同意，撤回不会自动删除配置。如需删除，可在配置管理中删除单个配置或选择“清除全部配置”。已发出的请求受对应服务方的隐私政策约束。'
];
