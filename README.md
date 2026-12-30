# Clash Rust for HarmonyOS

[中文](#中文介绍) | [English](#english)

---

<a id="中文介绍"></a>
## 中文介绍

**Clash Rust for HarmonyOS** 是一款使用 **Rust** 重建 **Clash Meta (Mihomo)** 核心能力的**鸿蒙（HarmonyOS）原生网络代理客户端**，面向 ARM64 架构的鸿蒙手机与平板设计，支持通过侧载（自签名 HAP）安装使用。

- **当前版本**：`0.3.0`（试验版）
- **目标平台**：HarmonyOS ARM64 手机 / 平板（最低兼容 API 12，编译与目标版本 `26.0.1`）
- **应用包名**：`com.yl.clashrust`
- **技术架构**：独立 **Rust** 内核负责 YAML 配置解析、规则分流、策略组选择、虚拟 DNS、TUN 与代理协议传输；**ArkTS** 负责订阅管理、交互界面与 `VpnExtensionAbility`；**C** 仅用于轻量化 N-API 桥接。

### 功能特性

- 点“体验离线示例”可试选节点，无需订阅或联网。退出示例后恢复原配置。首次读取订阅、更新规则集或启动 VPN 前会展示网络使用说明。在主页的“隐私说明”中可查看内容并在停止 VPN 后撤回同意。

- **多配置管理与切换**：支持导入并保存多个 Clash 订阅配置，自定义名称、一键切换、覆盖更新当前配置、重命名、单条删除或清除全部配置；旧版本单配置升级后自动无损迁移，各配置独立保存路由模式与策略组节点选择。
- **平板与手机自适应排版**：
  - 平板宽屏（`>= 720 vp`）自动切换为**左右双栏独立滚动布局**（左栏常驻 VPN 状态与配置管理，右栏专注路由与策略组）；超宽平板（`>= 960 vp`）下节点以**双列卡片网格**展示并带延迟分级着色。
  - 手机竖屏（`< 720 vp`）保留单栏紧凑布局，并在保存多个配置时于顶部显示横向快速切换条。
- **协议支持**：支持常规 TLS 模式的 **VLESS**、**VMess AEAD**（`alterId: 0`，`AES-128-GCM`）、**Trojan**（TCP / WebSocket 传输），以及 **Hysteria2** 与 **Salamander**；支持独立 UDP 转发路径。
- **规则分流**：支持 `DIRECT`、`REJECT`、`DOMAIN`、`DOMAIN-SUFFIX`、`DOMAIN-KEYWORD`、`IP-CIDR`、`IP-CIDR6`、`DST-PORT`、`domain` 类型的 YAML `RULE-SET` 与 `MATCH`（规则模式要求以 `MATCH` 结尾）。按订阅顺序匹配，规则缺失或无法解析时会明确报错。
- **策略组与测速**：
  - 支持 `select`（含嵌套策略组选择）、`url-test`（按延迟与 `tolerance` 自动切换）与 `fallback`（优先使用靠前可用节点）。
  - 支持 `lazy` 与 `interval`（周期限制在 30 秒至 24 小时），探测超时为 6 秒；全部失败时保留代理路径，不会自动回退直连。
  - **VPN 运行中在线切换**：支持在不重启 VPN 的情况下切换节点，或在 **规则 / 全局 / 直连** 模式间切换；仅断开出口发生变化的连接，其余连接与 DNS 映射保持不变。
  - **TCP 连接计数**：按 TCP 出站建立次数统计，不包含健康探测请求。
- **网络与 DNS 行为**：
  - 应用自身排除在 VPN 隧道之外，避免回环。
  - 支持端口 53 普通 DNS 的虚拟 IP 域名映射恢复；IP 规则仅匹配 IP 目标。

### 当前限制

- 暂不支持 Reality / Vision、任意传输插件、跳过 TLS 证书校验（`skip-cert-verify`）、完整 Mihomo 配置项或 Android 客户端的全部功能。
- 未复刻订阅中的自定义 DNS 服务器、外部控制器（Controller）、局域网监听、完整 IPv6 策略及透明代理参数；未实现 ICMP、IP 分片重组与断网保护（Kill Switch）。
- 内置加密 DNS（DoH/DoT）的应用可能无法命中域名规则；大包传输、游戏及 QUIC 场景仍需更多真机验证。

### 鸿蒙侧载安装说明

> 本项目不提供预签名可直接安装的分发包。Releases 中提供的 `*-public-unsigned.hap` 为**未签名 HAP**，**不能直接安装，也请勿改名冒充已签名包**；安装到鸿蒙真机前需使用你自己的华为开发者账号在 DevEco Studio 中签名，或从本仓库源码直接编译签名安装。

1. 从[华为下载中心](https://developer.huawei.com/consumer/cn/download/)安装 **DevEco Studio**，打开仓库根目录（`build-profile.json5` 所在目录），并保持设备 USB 调试连接与授权。
2. 在 DevEco Studio 登录自己的华为开发者账号，进入 **File → Project Structure → Project → Signing Configs**，选中 `default` 产品并勾选 **Automatically generate signature**，选择团队并保存。
   - 若提示包名已被占用，请同步修改 `AppScope/app.json5`、`entry/src/main/ets/Store.ets` 和 `Install-Signed.ps1` 中的包名后重新签名。
3. DevEco Studio 26.0.1 会将本机签名配置写入 `.sign/sign-config.json5`。请在 `build-profile.json5` 的 `app.products` 中为 `default` 产品添加 `"signingConfig": "default"`。
4. 在设备栏选中目标设备并运行 `entry`，DevEco Studio 将自动构建签名包、侧载安装并启动应用。也可在生成签名 HAP 后使用命令行脚本安装：

```powershell
# 可选：在已生成签名包且仅连接一台授权 USB 设备时执行
.\Install-Signed.ps1 -Hap .\entry\build\default\outputs\default\entry-default-signed.hap
```

5. **使用步骤**：
   - 粘贴可信的 Clash 格式 HTTPS 订阅链接，点击 **读取订阅与规则集**（导入时会自动拉取所需的 HTTPS 规则集）。
   - 在 **规则** 模式下点击 **启动 VPN**，并在系统弹窗中确认 VPN 授权。
   - 在 **路由模式 → 规则** 下可展开手动策略组切换节点或子组，显示 **已生效** 表示内核已确认；选择 **跟随订阅** 可恢复默认。
   - 更换订阅、更新规则集或清除本地配置前，请先停止 VPN。
   - 应用显示“VPN 运行中”仅表示隧道任务存活，不代表节点必然连通；若无法上网，请先在应用内或系统设置中停止 VPN。

参考文档：[华为真机调试及自动签名说明](https://developer.huawei.com/consumer/cn/doc/harmonyos-faqs/app-debugging-faq-0005/) · [HAP 命令行构建与签名](https://developer.huawei.com/consumer/cn/doc/HarmonyOS-Guides/ide-command-line-building-app/) · [VPN 扩展接口](https://developer.huawei.com/consumer/cn/doc/harmonyos-references/js-apis-net-vpnextension/)

### 从源码复现构建

当前构建环境为 Windows、Rust `1.101.0`、DevEco Studio `26.0.1.450` 自带 JBR 25 及 HarmonyOS SDK `26.0.1.130`。仓库已包含预编译的 `entry/libs/arm64-v8a/libclashrust.so`，直接用 DevEco Studio 打开工程无需预先安装 Rust。如需从源码重新编译 Rust 内核：

```powershell
rustup target add aarch64-unknown-linux-ohos
cargo test --locked --manifest-path core/Cargo.toml
.\Build-Core.ps1 -Sdk 'C:\Program Files\Huawei\DevEco Studio\sdk'
.\Build-Hap.ps1 -Studio 'C:\Program Files\Huawei\DevEco Studio'
```

请将上述示例路径替换为本机实际目录。

### 真机验证与更新说明

- **v0.3.0**：新增多配置管理与一键切换（支持自定义名称、覆盖更新、重命名、单条删除、独立保存各配置策略选择及旧单配置自动迁移）；优化整体排版并适配平板比例（左右双栏独立滚动、超宽屏双列节点卡片与延迟分级着色、手机端快捷切换条）。
- **v0.2.1** 修复状态栏和底部手势区白边，新增离线示例、联网说明和撤回入口。
- **v0.2.0**：修复 VPN 运行时无法在线切换节点的问题；手动选择仅影响目标策略组；规则 / 全局 / 直连切换无需重启 VPN；新增自动测速、故障转移与 TCP 连接计数。
- 在 HarmonyOS 7 平板（GEM-W00，API 26）上，v0.2.1 已验证安全区适配、离线操作和原配置恢复。VPN 启停、在线换节点、策略组测速和 HTTPS 分流的联网测试来自 v0.2.0。手机尚未实测。详见 [验证记录](./VERIFICATION.md)。

### 隐私、安全与开源许可

- 本项目采用 **[MIT License](./LICENSE)** 开源。
- 本项目**不附带任何真实订阅、服务器节点凭据或个人签名材料**，请仅导入你信任的订阅源。
- 保存节点选择或启动 VPN 时，应用会在私有目录以明文存储 YAML 配置、节点凭据和规则（不单独保存订阅链接）。停止 VPN 后可随时点击 **清除本地配置** 删除。
- 请勿将包含个人签名配置（`.sign/`、私钥、证书、调试 Profile）或含凭据配置的工程对外分享。
- 工程使用了 `ipstack`、`marmo-proto`、`rsteria2`、`rustls` 等开源库，依赖版本见 [core/Cargo.lock](./core/Cargo.lock)，完整第三方许可证清单见 [THIRD-PARTY-NOTICES.txt](./THIRD-PARTY-NOTICES.txt)。

---

<a id="english"></a>
## English

**Clash Rust for HarmonyOS** is a **native HarmonyOS proxy client** that rebuilds core **Clash Meta (Mihomo)** capabilities in **Rust**, designed for **sideloading** on ARM64 HarmonyOS smartphones and tablets.

- **Current Version**: `0.3.0` (Experimental)
- **Target Platform**: HarmonyOS ARM64 phones & tablets (min compatible API 12, compile & target SDK `26.0.1`)
- **Bundle Name**: `com.yl.clashrust`
- **Architecture**: Standalone **Rust** core handles YAML configuration parsing, rule-based routing, proxy group selection, virtual DNS, TUN packet processing, and proxy transports; **ArkTS** powers subscription import, UI, and `VpnExtensionAbility`; **C** is used solely for thin N-API bridging.

### Features

- Try routing groups in the offline example without a subscription. Exiting restores the original settings. Review network use before the first request and withdraw consent from the privacy screen after stopping the VPN.

- **Multi-Profile Management & Switching**: Save and switch between multiple Clash subscriptions with custom names, overwrite updates, inline rename, per-profile deletion, and automatic migration from legacy single-profile configs. Each profile independently preserves its routing mode and proxy group selections.
- **Responsive Tablet & Phone Layout**:
  - On tablets (`>= 720 vp`), switches to a **two-column split layout** with independent scrolling (left rail for VPN status & profile management, right pane for routing & proxy groups). Wide tablets (`>= 960 vp`) render nodes in a **2-column card grid** with color-coded latency badges.
  - On phones (`< 720 vp`), uses a compact single-column layout with a quick horizontal profile switcher strip when multiple profiles are saved.
- **Supported Protocols**: Standard TLS **VLESS**, **VMess AEAD** (`alterId: 0`, `AES-128-GCM`), **Trojan** (over TCP or WebSocket), and **Hysteria2** (with **Salamander** obfuscation), plus an independent UDP forwarding path.
- **Rule-Based Routing**: Supports `DIRECT`, `REJECT`, `DOMAIN`, `DOMAIN-SUFFIX`, `DOMAIN-KEYWORD`, `IP-CIDR`, `IP-CIDR6`, `DST-PORT`, `domain`-type YAML `RULE-SET`, and `MATCH` (Rule mode requires a trailing `MATCH` rule). Rules are evaluated in subscription order; missing or invalid rules report explicit errors.
- **Proxy Groups & Latency Probing**:
  - Supports `select` (including nested proxy groups), `url-test` (latency- and `tolerance`-based switching), and `fallback` (first available node in order).
  - Supports `lazy` and `interval` (clamped between 30 seconds and 24 hours) with a 6-second probe timeout. If all nodes fail, traffic stays on the proxy path rather than falling back to direct.
  - **Live Switching Without VPN Restart**: Switch nodes or toggle between **Rule**, **Global**, and **Direct** modes while the VPN stays active. Only connections whose outbound target changed are reset; other connections and DNS mappings remain intact.
  - **TCP Connection Counter**: Counts outbound TCP connections established (excluding health-check probes).
- **Network & DNS**:
  - The app itself is excluded from the VPN tunnel to prevent routing loops.
  - Plain DNS on port 53 is mapped to recover target hostnames for domain rules; IP rules match IP targets only.

### Current Limitations

- Does not yet support Reality / Vision, arbitrary transport plugins, insecure certificate skipping (`skip-cert-verify`), the full Mihomo configuration schema, or feature parity with Android Clash clients.
- Does not replicate custom subscription DNS servers, external controllers, LAN listeners, full IPv6 routing policies, or transparent proxy options. ICMP, IP fragmentation reassembly, and kill-switch protection are not implemented.
- Apps using built-in encrypted DNS (DoH/DoT) may bypass domain-based rules. Large packets, gaming traffic, and QUIC require further on-device testing.

### Sideloading on HarmonyOS

> This project does not distribute pre-signed installable packages. The `*-public-unsigned.hap` file in Releases is an **unsigned HAP** and **cannot be installed directly** (do not rename it to a signed HAP). Sign it with your own Huawei Developer account in DevEco Studio, or build and sign directly from source.

1. Install **DevEco Studio** from the [Huawei Developer Download Center](https://developer.huawei.com/consumer/cn/download/), open the repository root (containing `build-profile.json5`), and connect your HarmonyOS device with USB debugging authorized.
2. Sign in to your Huawei Developer account in DevEco Studio. Go to **File → Project Structure → Project → Signing Configs**, select the `default` product, enable **Automatically generate signature**, choose your team, and save.
   - If the bundle name is already registered, update `com.yl.clashrust` in `AppScope/app.json5`, `entry/src/main/ets/Store.ets`, and `Install-Signed.ps1`, then re-sign.
3. DevEco Studio 26.0.1 stores local signing settings in `.sign/sign-config.json5`. Add `"signingConfig": "default"` to the `default` product under `app.products` in `build-profile.json5`.
4. Select your device and run `entry` to build, sign, sideload, and launch the app. Alternatively, install an already-signed HAP via script:

```powershell
# Optional: run when a signed HAP is built and one authorized USB device is connected
.\Install-Signed.ps1 -Hap .\entry\build\default\outputs\default\entry-default-signed.hap
```

5. **Quick Usage**:
   - Paste a trusted Clash-compatible HTTPS subscription URL and tap **Read Subscription & Rule Sets** (required HTTPS rule sets are fetched automatically).
   - In **Rule** mode, tap **Start VPN** and approve the system VPN permission prompt.
   - Expand manual `select` groups under **Routing Mode → Rule** to switch nodes or subgroups on the fly; **Active** confirms kernel acknowledgment.
   - Stop the VPN before changing subscriptions, updating rule sets, or clearing local configuration.
   - "VPN Running" indicates that the tunnel task is alive, not necessarily that the remote node is reachable. Stop the VPN in the app or system settings if connectivity fails.

### Building from Source

Verified on Windows with Rust `1.101.0`, DevEco Studio `26.0.1.450` (bundled JBR 25), and HarmonyOS SDK `26.0.1.130`. The repository includes a prebuilt `entry/libs/arm64-v8a/libclashrust.so`, so you do not need Rust installed just to open and sign the project in DevEco Studio. To rebuild the Rust core from source:

```powershell
rustup target add aarch64-unknown-linux-ohos
cargo test --locked --manifest-path core/Cargo.toml
.\Build-Core.ps1 -Sdk 'C:\Program Files\Huawei\DevEco Studio\sdk'
.\Build-Hap.ps1 -Studio 'C:\Program Files\Huawei\DevEco Studio'
```

Replace the example paths with your local installation directories.

### Verification & Changelog

- **v0.3.0**: Added multi-profile management and switching (custom names, overwrite updates, inline rename, per-profile deletion, independent per-profile routing choices, and legacy single-profile migration); redesigned layout for tablet aspect ratios (two-column independently scrollable workspace, 2-column node grid on wide tablets, color-coded latency badges, and compact phone quick-switcher).
- **v0.2.1** Fixed white strips behind system bars. Added an offline example, network disclosure and consent controls.
- **v0.2.0**: Fixed live node switching while VPN is active; isolated manual selection per proxy group; enabled seamless switching between Rule / Global / Direct modes without restarting VPN; added automatic latency probing (`url-test`), `fallback`, and TCP connection counting.
- On a HarmonyOS 7 tablet (GEM-W00, API 26), v0.2.1 was tested for safe areas, offline controls and configuration restoration. Live VPN, node switching, latency checks and HTTPS routing were tested on v0.2.0. Phone testing is still pending. See [verification notes](./VERIFICATION.md).

### Privacy, Security & License

- Licensed under the **[MIT License](./LICENSE)**.
- No real subscriptions, server credentials, or signing materials are bundled. Only import subscriptions from sources you trust.
- When saving selections or starting the VPN, YAML configs, node credentials, and rules are stored in plaintext inside the app's private directory (the subscription URL itself is not saved separately). Stop the VPN and tap **Clear Local Configuration** to remove them.
- Never share signing configs (`.sign/`, private keys, certificates, debug profiles) or credential-bearing configs publicly.
- Built with open-source crates including `ipstack`, `marmo-proto`, `rsteria2`, and `rustls`. See [core/Cargo.lock](./core/Cargo.lock) for exact versions and [THIRD-PARTY-NOTICES.txt](./THIRD-PARTY-NOTICES.txt) for full license attributions.
