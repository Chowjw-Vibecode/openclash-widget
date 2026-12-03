# OpenClashWidget

![OpenClashWidget Preview](assets/preview-showcase.png)

轻量级 macOS 原生桌面小组件（WidgetKit）+ 顶部菜单栏监控工具，用于实时监控软路由 **OpenClash / Mihomo** 的分流健康状态、Wi-Fi/有线 DNS 与路由状态，并支持一键快速切换节点。

> 无需在软路由安装任何额外插件，直接对接 OpenClash 自带的 External Controller REST API；**零 Xcode 依赖**，仅用 macOS 自带 `CommandLineTools` 即可编译打包。

## 核心特性

- **macOS 原生 WidgetKit 桌面小组件**：支持中号、大号两种尺寸，桌面右键「编辑小组件」即可添加；专门适配全彩与单色/玻璃态（单色态自动切换 `✓` / `▲` / `✕` 形状图标与高对比度描边）。
- **零配置自动发现 API**：自动从当前生效 DNS 或默认网关识别软路由 IP（默认端口 `9090`），无需手动填写 IP；支持在设置中自定义端口或手动覆盖。
- **多分流规则监控与快切**：同时展示多条钉选分流规则的穿透后最终出口节点与延迟（300ms / 800ms / 超时三态）；支持大号小组件一键快切或点击展开菜单栏完整列表。
- **自适应顶部菜单栏状态图标**（右键可多选监控规则）：
  - **1 个规则**：探照灯样式（核心亮灯 + 双层柔和光晕）
  - **2–3 个规则**：极窄竖向迷你红绿灯（宽仅 `9.5 pt`）
  - **4 个及以上**：水平短横线紧凑堆叠（多列自动左右均分）
- **macOS 系统网络位置同步**：自动同步系统 Network Locations（不同网络环境独立保存 API/Secret/钉选规则），支持跟随系统位置自动切换或一键切换系统位置。
- **Wi-Fi / 有线 DNS 与路由体检**：实时监测全局与活跃网卡的网关和生效 DNS，发生 **DNS 丢失** 时立即红条告警、菜单栏显示红色 `!` 徽章并推送系统通知。
- **低占用与按需测速**：后台默认 10 秒轻量轮询，仅对各展示规则当前正在使用的去重节点测速；弹窗与设置页关闭即释放内存。
- **自定义排序**：自动测速/智能优选组排前、单独底层节点排后，支持在设置页自定义「置顶关键词」以及**自由拖拽调整地区顺序**（默认 `SG → HK → US → JP → TW`）。

## 系统要求

- macOS 14.0+（Apple Silicon；Intel Mac 可从源码本机编译）
- 软路由已开启 OpenClash External Controller（默认端口 `9090`）
- 源码编译需安装 Xcode Command Line Tools（`xcode-select --install`）

## 安装与使用

### 方式一：源码一键编译安装（推荐）

```bash
git clone https://github.com/Chowjw-Vibecode/openclash-widget.git openclash-widget
cd openclash-widget
./scripts/install.sh
```

### 方式二：下载 GitHub Release 预编译包

1. 从 Releases 下载 `OpenClashWidget-<version>-macos-arm64.zip` 并解压得到 `OpenClashWidget.app`。
2. 在终端执行（用于清除 macOS 隔离属性、安装到 `/Applications` 并注册系统原生小组件扩展）：

```bash
./scripts/install.sh /path/to/OpenClashWidget.app
```

> 若只下载了 `.app` 没有脚本，手动将其拖入 `/Applications` 后执行：
> ```bash
> xattr -cr /Applications/OpenClashWidget.app
> pluginkit -a /Applications/OpenClashWidget.app/Contents/PlugIns/OpenClashWidgetExtension.appex
> pluginkit -e use -i io.github.openclashwidget.widget
> open /Applications/OpenClashWidget.app
> ```

### 首次配置

1. 点击顶部菜单栏状态图标，点右上角齿轮打开 **设置**。
2. 工具已自动识别当前 DNS/网关对应的 OpenClash 地址；如果软路由设置了 Secret，填入一次并点 **测试连接并拉取分流组**，即可勾选桌面展示的分流规则、调整地区拖拽顺序与置顶关键词。
3. 在桌面空白处 **右键 → 编辑小组件 → 搜索 `OpenClash`**，将中号或大号小组件拖到桌面即可。

## 打包发布包（维护者）

```bash
./scripts/build_app.sh --zip
# 产物输出至 dist/OpenClashWidget-<version>-macos-<arch>.zip
```

## 卸载

```bash
pkill -x OpenClashWidget || true
pluginkit -r /Applications/OpenClashWidget.app/Contents/PlugIns/OpenClashWidgetExtension.appex || true
rm -rf /Applications/OpenClashWidget.app
rm -f ~/Library/LaunchAgents/io.github.openclashwidget.plist
# 如需一并删除配置与本地密钥：
# rm -rf ~/Library/Application\ Support/OpenClashWidget
```

## License

[MIT](LICENSE)
