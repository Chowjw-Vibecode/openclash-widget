import AppKit
import SwiftUI

final class DesktopWidgetPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class DesktopWidgetWindowController: NSObject, NSWindowDelegate {
    private(set) var panel: DesktopWidgetPanel
    private let appState: AppState
    private let defaultSize = NSSize(width: 344, height: 470)

    init(appState: AppState, openSettings: @escaping () -> Void) {
        self.appState = appState

        let initialRect = Self.resolveInitialRect(saved: appState.config.widgetFrame, defaultSize: defaultSize)
        self.panel = DesktopWidgetPanel(
            contentRect: initialRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        super.init()

        configurePanel(openSettings: openSettings)
    }

    private func configurePanel(openSettings: @escaping () -> Void) {
        // 贴在桌面图标层上方、所有常规应用窗口下方（原生桌面小组件层级）
        let desktopLevel = Int(CGWindowLevelForKey(.desktopIconWindow)) + 1
        panel.level = NSWindow.Level(rawValue: desktopLevel)
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = !appState.config.lockWidgetPosition
        panel.delegate = self

        let visualEffect = NSVisualEffectView(frame: panel.contentRect(forFrameRect: panel.frame))
        visualEffect.material = .hudWindow
        visualEffect.blendingMode = .behindWindow
        visualEffect.state = .active
        visualEffect.wantsLayer = true
        visualEffect.layer?.cornerRadius = 22
        visualEffect.layer?.masksToBounds = true
        visualEffect.layer?.borderWidth = 0.75
        visualEffect.layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
        visualEffect.autoresizingMask = [.width, .height]

        let rootView = WidgetContentView(
            appState: appState,
            isPopover: false,
            openSettings: openSettings
        )
        let hostingView = NSHostingView(rootView: rootView)
        hostingView.frame = visualEffect.bounds
        hostingView.autoresizingMask = [.width, .height]
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor

        visualEffect.addSubview(hostingView)
        panel.contentView = visualEffect
    }

    func updateMovable(locked: Bool) {
        panel.isMovableByWindowBackground = !locked
    }

    func show() {
        panel.orderFrontRegardless()
    }

    func hide() {
        panel.orderOut(nil)
    }

    func resetPosition() {
        let rect = Self.defaultTopRightRect(size: defaultSize)
        panel.setFrame(rect, display: true, animate: true)
        appState.saveWindowFrame(rect)
    }

    func windowDidMove(_ notification: Notification) {
        appState.saveWindowFrame(panel.frame)
    }

    func windowDidResize(_ notification: Notification) {
        appState.saveWindowFrame(panel.frame)
    }

    private static func resolveInitialRect(saved: WindowFrameConfig?, defaultSize: NSSize) -> NSRect {
        if let saved {
            let rect = NSRect(x: saved.x, y: saved.y, width: max(320, saved.width), height: max(360, saved.height))
            // 确保保存在屏幕可见范围内
            let onSomeScreen = NSScreen.screens.contains { $0.visibleFrame.intersects(rect) }
            if onSomeScreen {
                return rect
            }
        }
        return defaultTopRightRect(size: defaultSize)
    }

    private static func defaultTopRightRect(size: NSSize) -> NSRect {
        let screenFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let margin: CGFloat = 24
        return NSRect(
            x: screenFrame.maxX - size.width - margin,
            y: screenFrame.maxY - size.height - margin,
            width: size.width,
            height: size.height
        )
    }
}
