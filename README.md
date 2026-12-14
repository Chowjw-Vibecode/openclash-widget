# OpenClashWidget

![OpenClashWidget Preview](assets/preview-showcase.png)

轻量级 macOS 原生桌面小组件（WidgetKit）+ 顶部菜单栏监控工具，用于实时监控软路由 **OpenClash / Mihomo** 的分流健康状态、各规则出口 IP 纯净度（住宅/机房/风险标记）、Wi-Fi/有线 DNS 与路由健康度，并支持快捷切换节点与代理模式。

> 无需在软路由安装任何额外插件，直接对接 OpenClash 自带的 External Controller REST API；**零 Xcode 依赖**，仅用 macOS 自带 `CommandLineTools` 即可编译、运行单元测试并打包。

## 核心特性

- **macOS 原生 WidgetKit 桌面小组件**：
  - **中号小组件**：展示前 3 条钉选分流规则、实时延迟、纯净度短胶囊与 DNS 诊断条；点击条目可展开菜单栏定位到该规则。
  - **大号小组件**：展示前 4 条分流规则，每条附带 3 个高频节点一键快切按钮与底部时间戳/内核版本。
  - **全彩与单色/玻璃态自适应**：单色态自动切换 `✓` / `▲` / `✕` / `→` 形状图标与高对比度描边，避免白底白字。
- **按分流规则探测出口 IP 纯净度（全链路 HTTPS）**：
  - 自动识别默认出口与 AI / Discord / Cloudflare 等专属分流组的真实落地 IP、ASN、运营商性质（住宅 / 移动 / 商业 / 机房托管）与风险标记（代理/VPN、高滥用风险、Tor 出口），并自动过滤 `CN` 直连回包防止误判。
  - 菜单栏弹窗点击纯净度胶囊可展开完整 ASN/归属地/出口 IP、一键复制或立即复测；可在设置页随时关闭。
- **多分流规则监控、模式切换与节点快切**：
  - 支持在菜单栏弹窗顶部一键切换 OpenClash 运行模式（**规则 / 全局 / 直连**）。
  - 自动递归穿透嵌套策略组，显示最终实际落地节点与延迟三态（`< 300 ms` 绿色健康、`300–800 ms` 橙色偏慢、`> 800 ms` 或超时红色异常）。
  - 展开候选列表支持**自由拖动排序**（按分组持久保存、可一键重置），候选数超过 15 个时自动出现搜索框，手动测速默认测前 24 项。
- **零配置自动发现 API（兼容 Tailscale / 旁路由）**：
  - 按「系统默认网关 → 活跃物理网卡路由/DNS → 全局内网 DNS → 手动地址」顺序并发探测软路由 `9090` 端口，自动排除 Tailscale MagicDNS（`100.100.100.100`）与 Fake-IP（`198.18.0.0/15`）。
- **自适应顶部菜单栏状态图标**（右键可多选监控规则）：
  - **1 个规则**：探照灯样式（核心亮灯 + 柔和光晕）
  - **2–3 个规则**：极窄竖向迷你红绿灯（宽仅 `9.5 pt`）
  - **4 个及以上**：多列紧凑短横线堆叠
- **macOS 系统网络位置同步**：为每个 Network Location 独立保存 API 地址、Secret 与钉选规则；可在弹窗顶部下拉菜单跟随系统位置或一键切换系统网络位置（无多位置时默认使用 `Automatic`）。
- **Wi-Fi / 有线 DNS 与路由体检**：
  - 当系统主解析器无可用 DNS 服务器或活跃物理网卡缺少生效 DNS（即 **DNS 丢失**）时，立即显示红条告警、菜单栏红底 `!` 徽章并发送系统通知（需在首次弹窗时授予通知权限），支持一键打开系统网络设置或重载当前位置。
- **Web 后台快捷入口与手动更新检查**：
  - 内置 OpenClash LuCI（自动走 80 端口）、Zashboard、MetaCubeXD 三种后台预设；支持在设置页或右键菜单手动检查 GitHub Releases 更新（含域名白名单、SHA-256 摘要校验与代码签名核验）。

## 系统要求

- **macOS 14.0+**（预编译包为 Apple Silicon；Intel Mac 可从源码本机编译）
- 软路由已开启 OpenClash **External Controller**（OpenClash 插件设置 → 外部控制，默认端口 `9090`，监听地址需允许局域网访问如 `0.0.0.0:9090`，并记下页面中的访问密钥 `Secret`）
- 源码编译及调用 `./scripts/install.sh <zip>` 独立编译 `CryptoKit` 发布验签器均需安装 Xcode Command Line Tools（`xcode-select --install`）

## 安装与使用

### 方式一：从源码一键编译安装（首次安装推荐，完全可信）

```bash
git clone https://github.com/Chowjw-Vibecode/openclash-widget.git openclash-widget
cd openclash-widget
./scripts/install.sh
```

> `./scripts/install.sh` 会自动执行：release 编译 → 运行全部单元测试 → ad-hoc 签名并原子替换 `/Applications/OpenClashWidget.app` → 注册并核验 WidgetKit 扩展路径 → 自动启动并核验就绪状态。

### 方式二：下载 GitHub Release 预编译包（附 SHA-256 与 Ed25519 发布者签名校验）

1. 前往 [GitHub Releases](https://github.com/Chowjw-Vibecode/openclash-widget/releases) 同时下载同一版本的三个文件：
   - `OpenClashWidget-<version>-macos-arm64.zip`
   - `OpenClashWidget-<version>-macos-arm64.zip.sha256`
   - `OpenClashWidget-<version>-macos-arm64.zip.sig`
2. 校验 SHA-256 摘要，并在本机克隆的仓库目录（或检出的官方仓库 `scripts/install.sh`，需已安装 Xcode Command Line Tools）执行独立 `CryptoKit` 发布者验签（固定公钥 `00eb9ccbc6538bec54b424011621aa1e8af9c626fd85ea1603bd006e1bcb3b12`，不依赖或信任待替换目录已有程序）与原子安装：

```bash
# 核对 SHA-256 摘要
shasum -a 256 OpenClashWidget-<version>-macos-arm64.zip
cat OpenClashWidget-<version>-macos-arm64.zip.sha256

# 在已克隆的 openclash-widget 仓库目录下运行安装脚本，现场编译系统 CryptoKit 验签器完成验签与原子安装：
./scripts/install.sh /path/to/OpenClashWidget-<version>-macos-arm64.zip
```

> 开机自启（写入 `~/Library/LaunchAgents/io.github.openclashwidget.plist`）默认**不会**由安装命令自动开启，可在应用「设置」底部按需勾选「开机自启」。

### 首次配置

1. 应用启动后出现在顶部菜单栏，点击状态图标 → 点击右上角齿轮进入 **设置**。
2. 工具会自动从当前局域网网关/DNS 识别软路由地址；若自动识别未命中（如非默认端口或跨网段），取消勾选「自动识别」并手动填写地址即可（非局域网地址建议使用 HTTPS）。
3. 填入 OpenClash `Secret` 后点击 **测试连接并拉取分流组**，勾选希望展示在桌面与状态栏的分流规则并保存。
4. 在桌面空白处 **右键 → 编辑小组件 → 搜索 `OpenClash`**，拖出中号或大号小组件即可。

## 隐私与安全机制

- **严格 ATS（仅局域网允许 HTTP）**：应用仅开启 `NSAllowsLocalNetworking` 用于直连局域网软路由控制端，**未开启**全局 `NSAllowsArbitraryLoads`；所有公网请求强制走 HTTPS。
- **本地密钥与沙盒物理隔离**：为避免 ad-hoc 签名重建后反复弹出 macOS Keychain 授权框，各网络位置的 `Secret` 保存于仅当前用户可读写（`0600` 原子创建，文件损坏或被截断为 0 字节时拒绝静默覆盖）的 `~/Library/Application Support/OpenClashWidget/.secrets.json`；自动发现阶段先做**零密钥身份预检**，对需要鉴权的新发现控制器需经一次明确授权绑定后才发送 `Secret`，且通过编译期令牌隔离确保无密钥控制器绝不携带 `Authorization` 头；沙盒小组件扩展的只读权限严格收窄至独立的 `WidgetShared/` 子目录，无法访问宿主的配置文件与密钥文件。
- **URL Scheme 防劫持令牌与安全升级**：每次启动生成随机进程令牌写入快照，小组件的切节点与刷新回调必须携带匹配令牌并命中当前候选白名单；应用内自更新强制要求可信 GitHub HTTPS 域名 + **SHA-256 摘要校验** + **客户端固定 Ed25519 公钥 `.zip.sig` 独立验签** + Bundle ID/版本号与代码签名核验，在宿主进程退出前完成同卷暂存，再通过 `renamex_np(RENAME_SWAP)` 单系统调用原子替换（启动失败自动原子回滚）。
- **透明外联清单**：
  - **应用本机直连控制端**：`http(s)://<控制器地址>`（读取 `/version`、`/configs`、`/proxies` 及切换模式/节点，强制直连局域网、绝不经过系统代理）。
  - **由软路由控制器代发的延迟测速请求**：刷新、节点快切或手动点击候选「测速」时，本机调用控制端 `/proxies/<节点>/delay`，由**软路由端**经相应节点向配置的 `testURL`（默认 `http://www.gstatic.com/generate_204`，可在设置页自定义）发起测速请求。
  - **应用本机经当前代理发起的出口 IP 纯净度 HTTPS 探测（可在设置页随时关闭；直连模式、配置受保护不可读或配置损坏恢复时均默认不触发）**：开启后常规每 5 分钟复检一次；当可见分流组尚无缓存结果时最短间隔 25 秒补测一次；节点快切后延迟约 1.2 秒自动复测，或在弹窗详情中手动点击「复测」立即强制刷新。探测经当前代理访问 `cloudflare.com` / `claude.ai` / `chatgpt.com` / `discord.com` 的 `/cdn-cgi/trace` 获取真实落地 IP，再通过 HTTPS 查询 `ipwho.is`、`ipinfo.io` 及风险核验源 `api.ipapi.is`（`429`/`5xx` 自动 5 分钟熔断退避）。
  - **手动版本检查**：仅在用户**手动点击**「检查更新」时通过 HTTPS 请求 `api.github.com` / `github.com`，无任何后台自动上报或遥测。

## 维护者构建与测试

```bash
# 仅运行单元测试（零 Xcode 依赖）
swift run OpenClashWidgetTests

# 仅编译、运行单测并输出本地应用包（默认输出至 build/OpenClashWidget.app）
./scripts/build_app.sh

# 编译、运行单测并生成本机架构 Release 压缩包、SHA-256 校验与 Ed25519 签名文件
# 版本号与构建号定义在 scripts/build_app.sh 顶部 VERSION / BUILD_VERSION
./scripts/build_app.sh --zip
# 产物输出至：
#   dist/OpenClashWidget-<version>-macos-<arch>.zip
#   dist/OpenClashWidget-<version>-macos-<arch>.zip.sha256
#   dist/OpenClashWidget-<version>-macos-<arch>.zip.sig（检测到发布私钥时生成）
```

## 卸载

```bash
pkill -x OpenClashWidget || true
pkill -x OpenClashWidgetExtension || true
pluginkit -r /Applications/OpenClashWidget.app/Contents/PlugIns/OpenClashWidgetExtension.appex || true
rm -rf /Applications/OpenClashWidget.app
rm -f ~/Library/LaunchAgents/io.github.openclashwidget.plist
# 如需一并删除配置、快照与本地密钥：
# rm -rf ~/Library/Application\ Support/OpenClashWidget
```

## License

[MIT](LICENSE)
