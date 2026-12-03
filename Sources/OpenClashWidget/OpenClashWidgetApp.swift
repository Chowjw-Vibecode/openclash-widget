import AppKit
import Combine
import SwiftUI

@main
@MainActor
final class OpenClashWidgetAppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, NSWindowDelegate {
    private let appState = AppState()
    private let updateManager = UpdateManager()
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var widgetController: DesktopWidgetWindowController?
    private var settingsWindow: NSWindow?
    private var cancellables: Set<AnyCancellable> = []

    static func main() {
        let app = NSApplication.shared
        let delegate = OpenClashWidgetAppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupDesktopWidgetObservers()
        if appState.config.showDesktopWidget {
            ensureDesktopWidget().show()
        }
        setupMenuBar()
        observeState()
        appState.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        appState.stop()
    }

    // 处理来自原生 WidgetKit 小组件的 openclashwidget:// 快捷回调
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            handleWidgetURL(url)
        }
    }

    private func handleWidgetURL(_ url: URL) {
        guard url.scheme == "openclashwidget" else { return }
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let action = url.host ?? ""

        switch action {
        case "select":
            if let group = comps?.queryItems?.first(where: { $0.name == "group" })?.value,
               let node = comps?.queryItems?.first(where: { $0.name == "node" })?.value {
                appState.selectNode(node, in: group)
            }
        case "refresh":
            Task { await appState.refreshAll(reason: "小组件刷新", fullNetworkDiag: true) }
        case "settings":
            openSettingsWindow()
        case "group":
            if let group = comps?.queryItems?.first(where: { $0.name == "name" })?.value {
                appState.toggleExpand(groupName: group)
            }
            openMenuBarPopover()
        case "open-menu":
            openMenuBarPopover()
        default:
            openMenuBarPopover()
        }
    }

    private func openMenuBarPopover() {
        guard let button = statusItem.button else { return }
        if !popover.isShown {
            attachPopoverContent()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }
        popover.contentViewController?.view.window?.makeKey()
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - Optional Legacy Desktop Widget (Lazy)

    private func ensureDesktopWidget() -> DesktopWidgetWindowController {
        if let existing = widgetController {
            return existing
        }
        let ctrl = DesktopWidgetWindowController(appState: appState) { [weak self] in
            self?.openSettingsWindow()
        }
        self.widgetController = ctrl
        return ctrl
    }

    private func setupDesktopWidgetObservers() {
        NotificationCenter.default.addObserver(forName: .widgetLockChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.widgetController?.updateMovable(locked: self.appState.config.lockWidgetPosition)
            }
        }
        NotificationCenter.default.addObserver(forName: .widgetVisibilityChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.appState.config.showDesktopWidget {
                    self.ensureDesktopWidget().show()
                } else {
                    self.widgetController?.hide()
                    self.widgetController = nil
                }
            }
        }
        NotificationCenter.default.addObserver(forName: .widgetResetPosition, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.widgetController?.resetPosition()
            }
        }
    }

    // MARK: - Menu Bar (Lazy Popover Content)

    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.image = makeStatusDotsImage(colors: [.systemGray], showAlertBadge: false)
            button.action = #selector(handleStatusBarClick(_:))
            button.target = self
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.toolTip = "OpenClash 健康监控"
        }

        popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.contentSize = NSSize(width: 376, height: initialPopoverHeight())
        popover.delegate = self
    }

    private func initialPopoverHeight() -> CGFloat {
        let base: CGFloat = 158
        if appState.overallStatus == .standby || appState.displayedGroups.isEmpty {
            return 308
        }
        var h = base + CGFloat(appState.displayedGroups.count) * 58
        if let exp = appState.expandedGroupName,
           let g = appState.displayedGroups.first(where: { $0.groupName == exp }) {
            h += 30 + (g.candidates.count > 15 ? 36 : 0) + CGFloat(min(g.candidates.count, 10)) * 30 + 12
        }
        return min(620, max(250, h))
    }

    private func updatePopoverHeight(_ height: CGFloat) {
        let clamped = min(620, max(250, height))
        if abs(popover.contentSize.height - clamped) >= 4 {
            popover.contentSize = NSSize(width: 376, height: clamped)
            popover.contentViewController?.preferredContentSize = NSSize(width: 376, height: clamped)
        }
    }

    private func attachPopoverContent() {
        let initH = initialPopoverHeight()
        popover.contentSize = NSSize(width: 376, height: initH)
        if popover.contentViewController != nil { return }
        let hosting = NSHostingController(
            rootView: WidgetContentView(
                appState: appState,
                isPopover: true,
                openSettings: { [weak self] in
                    self?.popover.performClose(nil)
                    self?.openSettingsWindow()
                },
                onPopoverHeightChange: { [weak self] newHeight in
                    self?.updatePopoverHeight(newHeight)
                }
            )
        )
        hosting.preferredContentSize = NSSize(width: 376, height: initH)
        hosting.sizingOptions = []
        popover.contentViewController = hosting
    }

    func popoverDidClose(_ notification: Notification) {
        // 关闭菜单栏弹窗后立刻释放 SwiftUI 视图树，压低常驻内存
        popover.contentViewController = nil
    }

    private func observeState() {
        appState.$statusBarDots
            .combineLatest(appState.$statusBarSummary, appState.$diagnostics)
            .receive(on: RunLoop.main)
            .sink { [weak self] dots, summary, diag in
                self?.updateStatusBarIcon(dots: dots, summary: summary, diag: diag)
            }
            .store(in: &cancellables)
    }

    private func nsColor(for status: HealthStatus) -> NSColor {
        switch status {
        case .healthy: return .systemGreen
        case .slow: return .systemOrange
        case .error: return .systemRed
        case .direct: return .systemBlue
        case .standby, .offline: return .systemGray
        }
    }

    private func updateStatusBarIcon(dots: [HealthStatus], summary: String, diag: NetworkDiagnostics) {
        guard let button = statusItem.button else { return }
        let colors = (dots.isEmpty ? [HealthStatus.standby] : dots).map { nsColor(for: $0) }
        if diag.hasDNSMissing {
            button.image = makeStatusDotsImage(colors: colors, showAlertBadge: true)
            button.toolTip = "OpenClash：检测到 DNS 丢失！\n\(summary)"
            return
        }
        button.image = makeStatusDotsImage(colors: colors, showAlertBadge: false)
        button.toolTip = summary
    }

    private func makeStatusDotsImage(colors: [NSColor], showAlertBadge: Bool) -> NSImage {
        let count = colors.count
        let height: CGFloat = 18.0
        let paddingX: CGFloat = 1.5
        let alertWidth: CGFloat = showAlertBadge ? 12.0 : 0.0
        let alertGap: CGFloat = (showAlertBadge && count > 0) ? 2.5 : 0.0

        // 1: 探照灯(15pt) | 2-3: 竖向红绿灯灯箱(9.5pt) | 4+: 短横线堆叠(单列12pt / 双列18pt)
        let contentWidth: CGFloat
        switch count {
        case 0, 1:
            contentWidth = 15.0
        case 2, 3:
            contentWidth = 9.5
        case 4, 5:
            contentWidth = 11.5
        default:
            let cols = Int(ceil(Double(count) / 4.0))
            contentWidth = CGFloat(cols) * 8.0 + CGFloat(max(0, cols - 1)) * 2.5
        }

        let totalWidth = max(11.0, paddingX * 2 + alertWidth + alertGap + contentWidth)

        let img = NSImage(size: NSSize(width: totalWidth, height: height), flipped: false) { _ in
            var startX = paddingX
            if showAlertBadge {
                let badgeRect = NSRect(x: startX, y: (height - 12) / 2, width: 12, height: 12)
                let path = NSBezierPath(ovalIn: badgeRect)
                NSColor.systemRed.setFill()
                path.fill()
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.boldSystemFont(ofSize: 9.0),
                    .foregroundColor: NSColor.white
                ]
                let str = NSAttributedString(string: "!", attributes: attrs)
                let strSize = str.size()
                str.draw(at: NSPoint(x: badgeRect.midX - strSize.width / 2, y: badgeRect.midY - strSize.height / 2))
                startX += alertWidth + alertGap
            } else if totalWidth > paddingX * 2 + contentWidth {
                startX = (totalWidth - contentWidth) / 2
            }

            let contentRect = NSRect(x: startX, y: 0, width: contentWidth, height: height)

            switch count {
            case 0, 1:
                // 探照灯样式：外层柔和光晕 + 中层光环 + 核心高亮点
                let c = colors.first ?? .systemGray
                let cx = contentRect.midX
                let cy = contentRect.midY

                let outerHalo = NSRect(x: cx - 7.0, y: cy - 7.0, width: 14.0, height: 14.0)
                c.withAlphaComponent(0.18).setFill()
                NSBezierPath(ovalIn: outerHalo).fill()

                let midRing = NSRect(x: cx - 5.0, y: cy - 5.0, width: 10.0, height: 10.0)
                c.withAlphaComponent(0.36).setFill()
                NSBezierPath(ovalIn: midRing).fill()

                let core = NSRect(x: cx - 3.1, y: cy - 3.1, width: 6.2, height: 6.2)
                c.setFill()
                NSBezierPath(ovalIn: core).fill()

                let specular = NSRect(x: cx - 1.3, y: cy + 0.3, width: 2.0, height: 2.0)
                NSColor.white.withAlphaComponent(0.65).setFill()
                NSBezierPath(ovalIn: specular).fill()

            case 2, 3:
                // 迷你红绿灯样式：极窄圆角灯箱 + 垂直发光信号灯
                let housingW: CGFloat = 9.0
                let housingH: CGFloat = (count == 2) ? 15.0 : 16.5
                let housingRect = NSRect(
                    x: contentRect.midX - housingW / 2,
                    y: (height - housingH) / 2,
                    width: housingW,
                    height: housingH
                )
                let housingPath = NSBezierPath(roundedRect: housingRect, xRadius: 3.6, yRadius: 3.6)
                NSColor.black.withAlphaComponent(0.32).setFill()
                housingPath.fill()
                NSColor.labelColor.withAlphaComponent(0.38).setStroke()
                housingPath.lineWidth = 0.75
                housingPath.stroke()

                let dotSize: CGFloat = (count == 2) ? 4.8 : 3.9
                let gapY: CGFloat = (count == 2) ? 2.0 : 1.3
                let stackH = CGFloat(count) * dotSize + CGFloat(count - 1) * gapY
                let topY = (height + stackH) / 2 - dotSize

                for (idx, c) in colors.enumerated() {
                    let x = contentRect.midX - dotSize / 2
                    let y = topY - CGFloat(idx) * (dotSize + gapY)
                    // 微微发光晕圈
                    let glowRect = NSRect(x: x - 0.7, y: y - 0.7, width: dotSize + 1.4, height: dotSize + 1.4)
                    c.withAlphaComponent(0.28).setFill()
                    NSBezierPath(ovalIn: glowRect).fill()

                    let dotRect = NSRect(x: x, y: y, width: dotSize, height: dotSize)
                    c.setFill()
                    NSBezierPath(ovalIn: dotRect).fill()
                }

            default:
                // 4 个及以上：水平短横线（圆角胶囊条）紧凑堆叠；多列时尽量左右均分并垂直居中
                let cols = count <= 5 ? 1 : Int(ceil(Double(count) / 4.0))
                let baseRows = count / cols
                let extraCols = count % cols
                let maxRows = baseRows + (extraCols > 0 ? 1 : 0)

                let barW: CGFloat = cols == 1 ? 11.0 : 8.0
                let barH: CGFloat = (maxRows <= 3) ? 2.6 : ((maxRows == 4) ? 2.4 : 2.0)
                let gapY: CGFloat = (maxRows <= 3) ? 2.0 : ((maxRows == 4) ? 1.6 : 1.2)
                let gapX: CGFloat = 2.5

                var idx = 0
                for col in 0..<cols {
                    let colCount = baseRows + (col < extraCols ? 1 : 0)
                    let colH = CGFloat(colCount) * barH + CGFloat(max(0, colCount - 1)) * gapY
                    let colTopY = (height + colH) / 2 - barH
                    let x = startX + CGFloat(col) * (barW + gapX)

                    for row in 0..<colCount {
                        guard idx < colors.count else { break }
                        let c = colors[idx]
                        idx += 1
                        let y = colTopY - CGFloat(row) * (barH + gapY)
                        let barRect = NSRect(x: x, y: y, width: barW, height: barH)
                        let barPath = NSBezierPath(roundedRect: barRect, xRadius: barH / 2, yRadius: barH / 2)
                        c.setFill()
                        barPath.fill()
                    }
                }
            }

            return true
        }
        img.isTemplate = false
        return img
    }

    @objc private func handleStatusBarClick(_ sender: NSStatusBarButton) {
        guard let event = NSApp.currentEvent else {
            togglePopover(sender)
            return
        }
        if event.type == .rightMouseUp {
            showContextMenu()
        } else {
            togglePopover(sender)
        }
    }

    private func togglePopover(_ sender: NSStatusBarButton) {
        if popover.isShown {
            popover.performClose(nil)
        } else {
            attachPopoverContent()
            popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    private func showContextMenu() {
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "立即刷新", action: #selector(menuRefresh), keyEquivalent: "r"))
        menu.addItem(NSMenuItem(title: "打开 OpenClash 后台", action: #selector(menuOpenDashboard), keyEquivalent: "o"))

        let dotsSubmenu = NSMenu()
        let selectedDots = appState.activeProfile.statusBarGroups
        let defaultItem = NSMenuItem(title: "默认（单点汇总全部规则）", action: #selector(menuClearStatusBarGroups), keyEquivalent: "")
        defaultItem.state = selectedDots.isEmpty ? .on : .off
        defaultItem.target = self
        dotsSubmenu.addItem(defaultItem)

        let pool = appState.orderedGroups.isEmpty
            ? appState.displayedGroups.map(\.groupName)
            : appState.orderedGroups
        if !pool.isEmpty {
            dotsSubmenu.addItem(.separator())
            for group in pool {
                let item = NSMenuItem(title: group, action: #selector(menuToggleStatusBarGroup(_:)), keyEquivalent: "")
                item.representedObject = group
                item.state = selectedDots.contains(group) ? .on : .off
                item.target = self
                dotsSubmenu.addItem(item)
            }
        }
        let dotsRoot = NSMenuItem(title: "状态栏圆点显示（可多选）", action: nil, keyEquivalent: "")
        dotsRoot.submenu = dotsSubmenu
        menu.addItem(dotsRoot)

        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "检查更新...", action: #selector(menuCheckUpdates), keyEquivalent: "u"))
        menu.addItem(NSMenuItem(title: "设置...", action: #selector(menuOpenSettings), keyEquivalent: ","))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "退出 OpenClashWidget", action: #selector(menuQuit), keyEquivalent: "q"))
        for item in menu.items where item.submenu == nil {
            item.target = self
        }
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func menuClearStatusBarGroups() {
        appState.clearStatusBarGroups()
    }

    @objc private func menuToggleStatusBarGroup(_ sender: NSMenuItem) {
        if let group = sender.representedObject as? String {
            appState.toggleStatusBarGroup(group)
        }
    }

    @objc private func menuRefresh() {
        Task { await appState.refreshAll(reason: "菜单刷新", fullNetworkDiag: true) }
    }

    @objc private func menuOpenDashboard() {
        appState.openDashboardInBrowser()
    }

    @objc private func menuCheckUpdates() {
        Task { await updateManager.checkForUpdates(presentAlertIfManual: true) }
    }

    @objc private func menuOpenSettings() {
        openSettingsWindow()
    }

    @objc private func menuQuit() {
        NSApp.terminate(nil)
    }

    // MARK: - Settings Window (Released on Close)

    private func openSettingsWindow() {
        if let existing = settingsWindow {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let hosting = NSHostingController(rootView: SettingsView(appState: appState, updateManager: updateManager))
        let win = NSWindow(contentViewController: hosting)
        win.title = "OpenClashWidget 设置"
        win.styleMask = [.titled, .closable, .miniaturizable]
        win.center()
        win.isReleasedWhenClosed = false
        win.delegate = self
        self.settingsWindow = win
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        if (notification.object as? NSWindow) === settingsWindow {
            settingsWindow?.contentViewController = nil
            settingsWindow = nil
        }
    }
}
