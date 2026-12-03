import SharedKit
import SwiftUI
import WidgetKit

struct OpenClashEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSnapshot
    let isLoadedFromHost: Bool
}

struct OpenClashProvider: TimelineProvider {
    func placeholder(in context: Context) -> OpenClashEntry {
        OpenClashEntry(date: Date(), snapshot: .placeholder, isLoadedFromHost: false)
    }

    func getSnapshot(in context: Context, completion: @escaping (OpenClashEntry) -> Void) {
        if let snap = SharedSnapshotStore.load() {
            completion(OpenClashEntry(date: snap.updatedAt, snapshot: snap, isLoadedFromHost: true))
        } else {
            completion(OpenClashEntry(date: Date(), snapshot: .placeholder, isLoadedFromHost: false))
        }
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<OpenClashEntry>) -> Void) {
        let snap = SharedSnapshotStore.load()
        let entry = OpenClashEntry(
            date: snap?.updatedAt ?? Date(),
            snapshot: snap ?? .placeholder,
            isLoadedFromHost: snap != nil
        )
        let next = Calendar.current.date(byAdding: .minute, value: 5, to: Date()) ?? Date().addingTimeInterval(300)
        completion(Timeline(entries: [entry], policy: .after(next)))
    }
}

struct OpenClashNativeWidgetView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.widgetRenderingMode) private var renderingMode
    let entry: OpenClashEntry

    private var snap: WidgetSnapshot { entry.snapshot }
    private var isFullColor: Bool { renderingMode == .fullColor }

    private var secondaryTextColor: Color {
        isFullColor ? .secondary : .primary.opacity(0.78)
    }

    private var cardBackground: Color {
        isFullColor ? Color.primary.opacity(0.06) : Color.primary.opacity(0.08)
    }

    private var cardBorderColor: Color {
        isFullColor ? Color.primary.opacity(0.08) : Color.primary.opacity(0.22)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: family == .systemLarge ? 7.5 : 6) {
            headerRow
            diagStrip
            contentBody
            Spacer(minLength: 0)
            if family == .systemLarge {
                footerRow
            }
        }
        .padding(family == .systemLarge ? 13 : 11)
        .containerBackground(for: .widget) {
            if isFullColor {
                LinearGradient(
                    colors: [
                        Color.black.opacity(0.05),
                        Color.black.opacity(0.14)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            } else {
                Color.clear
            }
        }
    }

    // MARK: - Header

    private var headerRow: some View {
        HStack(spacing: 6) {
            statusIndicator(
                raw: snap.hasDNSMissing ? "error" : snap.overallStatusRaw,
                size: 11
            )

            Text("OpenClash")
                .font(.system(size: 13.5, weight: .bold))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)

            Spacer(minLength: 4)

            Link(destination: SharedSnapshotStore.openMenuURL) {
                HStack(spacing: 3) {
                    Image(systemName: snap.followSystemLocation ? "location.fill" : "pin.fill")
                        .font(.system(size: 8.5))
                    Text(snap.activeLocation)
                        .font(.system(size: 10.5, weight: .semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.primary.opacity(isFullColor ? 0.09 : 0.12), in: Capsule())
                .overlay(
                    Capsule().stroke(Color.primary.opacity(isFullColor ? 0.0 : 0.24), lineWidth: 0.7)
                )
            }

            Link(destination: SharedSnapshotStore.refreshURL) {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 10.5, weight: .semibold))
                    .frame(width: 21, height: 21)
                    .background(Color.primary.opacity(isFullColor ? 0.08 : 0.12), in: Circle())
                    .overlay(
                        Circle().stroke(Color.primary.opacity(isFullColor ? 0.0 : 0.22), lineWidth: 0.7)
                    )
            }

            if family == .systemLarge {
                Link(destination: SharedSnapshotStore.settingsURL) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 10.5, weight: .semibold))
                        .frame(width: 21, height: 21)
                        .background(Color.primary.opacity(isFullColor ? 0.08 : 0.12), in: Circle())
                        .overlay(
                            Circle().stroke(Color.primary.opacity(isFullColor ? 0.0 : 0.22), lineWidth: 0.7)
                        )
                }
            }
        }
    }

    // MARK: - DNS & Route Diagnostic Strip

    private var diagStrip: some View {
        let tint = diagColor(snap.diagSeverityRaw)
        let isAlert = snap.diagSeverityRaw != "ok"
        let text = isAlert ? (snap.issues.first ?? "网络诊断异常") : snap.networkSummary

        return Link(destination: SharedSnapshotStore.openMenuURL) {
            HStack(spacing: 5) {
                Image(systemName: diagIcon(snap.diagSeverityRaw))
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(isFullColor ? tint : .primary)
                Text(text)
                    .font(.system(size: 10.5, weight: isAlert ? .bold : .medium, design: isAlert ? .default : .monospaced))
                    .foregroundStyle(isAlert ? (isFullColor ? tint : .primary) : secondaryTextColor)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 2)
                if snap.issues.count > 1 {
                    Text("+\(snap.issues.count - 1)")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(isFullColor ? tint : .primary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4.5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                isAlert
                    ? (isFullColor ? tint.opacity(0.16) : Color.primary.opacity(0.16))
                    : cardBackground,
                in: RoundedRectangle(cornerRadius: 8)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(
                        isAlert
                            ? (isFullColor ? tint.opacity(0.55) : Color.primary.opacity(0.65))
                            : cardBorderColor,
                        lineWidth: isAlert ? 1.1 : 0.65
                    )
            )
        }
    }

    // MARK: - Main Content

    @ViewBuilder
    private var contentBody: some View {
        if !entry.isLoadedFromHost {
            emptyBox(
                icon: "bolt.shield",
                title: "等待 OpenClashWidget 宿主运行",
                subtitle: "点击此处打开菜单栏设置并同步实时分流状态",
                url: SharedSnapshotStore.openMenuURL
            )
        } else if snap.overallStatusRaw == "standby" {
            emptyBox(
                icon: "moon.zzz.fill",
                title: "位置「\(snap.activeLocation)」待机中",
                subtitle: "点击打开设置启用该位置的 OpenClash 监控",
                url: SharedSnapshotStore.settingsURL
            )
        } else if snap.groups.isEmpty {
            let errMsg = snap.lastError ?? "未获取到分流规则，点击打开设置检查 Secret"
            emptyBox(
                icon: "key.fill",
                title: snap.resolvedAPIURL != nil ? "已发现 \(snap.resolvedAPIURL!)" : "未连接到 OpenClash",
                subtitle: errMsg,
                url: SharedSnapshotStore.settingsURL
            )
        } else if family == .systemMedium {
            VStack(spacing: 5) {
                ForEach(snap.groups.prefix(3)) { group in
                    mediumGroupRow(group)
                }
            }
        } else {
            VStack(spacing: 6) {
                ForEach(snap.groups.prefix(4)) { group in
                    largeGroupCard(group)
                }
            }
        }
    }

    private func purityColor(_ levelRaw: String) -> Color {
        switch levelRaw {
        case "clean": return Color(red: 0.19, green: 0.82, blue: 0.35)
        case "hosting": return Color(red: 1.0, green: 0.72, blue: 0.16)
        case "risk", "proxy": return Color(red: 1.0, green: 0.27, blue: 0.23)
        default: return .secondary
        }
    }

    private func purityPill(_ purity: IPPurityInfo) -> some View {
        let c = purityColor(purity.levelRaw)
        return Text(purity.shortBadgeText)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(isFullColor ? c : .primary)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(
                isFullColor ? c.opacity(0.15) : Color.primary.opacity(0.10),
                in: Capsule()
            )
            .overlay(
                Capsule().stroke(isFullColor ? Color.clear : Color.primary.opacity(0.28), lineWidth: 0.65)
            )
    }

    private func mediumGroupRow(_ group: WidgetRuleItem) -> some View {
        let color = statusColor(group.statusRaw)
        return Link(destination: SharedSnapshotStore.openGroupURL(group: group.groupName)) {
            HStack(spacing: 4.5) {
                statusIndicator(raw: group.statusRaw, size: 10.5)

                Text(group.groupName)
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)

                if let purity = group.ipPurity {
                    purityPill(purity)
                }

                Text(group.displaySubtitle)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(secondaryTextColor)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                delayPill(text: group.delayText, statusRaw: group.statusRaw, color: color)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(cardBackground, in: RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(cardBorderColor, lineWidth: 0.65)
            )
        }
    }

    private func largeGroupCard(_ group: WidgetRuleItem) -> some View {
        let color = statusColor(group.statusRaw)
        // 大号卡片每行放 3 个快捷按钮，文字更宽敞不截成省略号
        let visibleCandidates = Array(group.quickCandidates.prefix(3))

        return VStack(alignment: .leading, spacing: 5.5) {
            Link(destination: SharedSnapshotStore.openGroupURL(group: group.groupName)) {
                HStack(spacing: 5) {
                    statusIndicator(raw: group.statusRaw, size: 10.5)

                    Text(group.groupName)
                        .font(.system(size: 13, weight: .bold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)

                    if let purity = group.ipPurity {
                        purityPill(purity)
                    }

                    Text("· \(group.displaySubtitle)")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(secondaryTextColor)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 4)

                    delayPill(text: group.delayText, statusRaw: group.statusRaw, color: color)
                }
            }

            if !visibleCandidates.isEmpty {
                HStack(spacing: 5) {
                    ForEach(visibleCandidates, id: \.self) { candidate in
                        let isSelected = (candidate == group.selectedChild)
                        Link(destination: SharedSnapshotStore.selectURL(group: group.groupName, node: candidate)) {
                            HStack(spacing: 3) {
                                if isSelected && !isFullColor {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 9, weight: .bold))
                                }
                                Text(candidate)
                                    .font(.system(size: 11, weight: isSelected ? .bold : .medium))
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }
                            .foregroundStyle(candidateForeground(isSelected: isSelected))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3.5)
                            .frame(maxWidth: .infinity)
                            .background(
                                candidateBackground(isSelected: isSelected),
                                in: RoundedRectangle(cornerRadius: 6.5)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6.5)
                                    .stroke(candidateBorder(isSelected: isSelected), lineWidth: isSelected && !isFullColor ? 1.2 : 0.65)
                            )
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6.5)
        .background(cardBackground, in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(cardBorderColor, lineWidth: 0.65)
        )
    }

    @ViewBuilder
    private func statusIndicator(raw: String, size: CGFloat) -> some View {
        if isFullColor {
            Circle()
                .fill(statusColor(raw))
                .frame(width: max(7, size - 3), height: max(7, size - 3))
        } else {
            Image(systemName: statusSymbol(raw))
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(raw == "standby" || raw == "offline" ? secondaryTextColor : .primary)
                .frame(width: size + 1, height: size + 1)
        }
    }

    private func statusSymbol(_ raw: String) -> String {
        switch raw {
        case "healthy": return "checkmark.circle.fill"
        case "slow": return "exclamationmark.triangle.fill"
        case "error": return "xmark.octagon.fill"
        case "direct": return "arrow.right.circle"
        case "standby": return "moon.circle"
        default: return "slash.circle"
        }
    }

    private func delayPill(text: String, statusRaw: String, color: Color) -> some View {
        let isProblem = (statusRaw == "slow" || statusRaw == "error")
        return HStack(spacing: 3) {
            if !isFullColor && statusRaw == "error" {
                Image(systemName: "exclamationmark")
                    .font(.system(size: 8.5, weight: .heavy))
            }
            Text(text)
                .font(.system(size: 11, weight: .bold, design: .monospaced))
        }
        .foregroundStyle(isFullColor ? color : .primary)
        .fixedSize(horizontal: true, vertical: false)
        .padding(.horizontal, 6.5)
        .padding(.vertical, 2)
        .background(
            isFullColor
                ? color.opacity(0.15)
                : Color.primary.opacity(isProblem ? 0.22 : 0.10),
            in: Capsule()
        )
        .overlay(
            Capsule().stroke(
                isFullColor
                    ? Color.clear
                    : Color.primary.opacity(isProblem ? 0.75 : 0.24),
                lineWidth: isProblem && !isFullColor ? 1.1 : 0.7
            )
        )
    }

    private func candidateForeground(isSelected: Bool) -> Color {
        if isFullColor {
            return isSelected ? .white : .primary.opacity(0.88)
        } else {
            // 单色/玻璃模式下绝不用白底白字：统一高对比度 primary，选中加粗+对勾+高亮边框
            return isSelected ? .primary : .primary.opacity(0.82)
        }
    }

    private func candidateBackground(isSelected: Bool) -> Color {
        if isFullColor {
            return isSelected ? Color.accentColor : Color.primary.opacity(0.08)
        } else {
            return isSelected ? Color.primary.opacity(0.22) : Color.primary.opacity(0.06)
        }
    }

    private func candidateBorder(isSelected: Bool) -> Color {
        if isFullColor {
            return isSelected ? Color.clear : Color.primary.opacity(0.08)
        } else {
            return isSelected ? Color.primary.opacity(0.85) : Color.primary.opacity(0.18)
        }
    }

    private func emptyBox(icon: String, title: String, subtitle: String, url: URL) -> some View {
        Link(destination: url) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 18))
                    .foregroundStyle(secondaryTextColor)
                Text(title)
                    .font(.system(size: 11.5, weight: .semibold))
                    .lineLimit(1)
                Text(subtitle)
                    .font(.system(size: 10))
                    .foregroundStyle(secondaryTextColor)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(8)
            .background(cardBackground, in: RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(cardBorderColor, lineWidth: 0.65)
            )
        }
    }

    private var footerRow: some View {
        HStack(spacing: 6) {
            Text("更新于 \(Self.timeFormatter.string(from: snap.updatedAt))")
                .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                .foregroundStyle(secondaryTextColor)
            if let ver = snap.kernelVersion, !ver.isEmpty {
                Text("· \(ver)")
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(secondaryTextColor)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 4)
            if let api = snap.resolvedAPIURL {
                Text(api.replacingOccurrences(of: "http://", with: ""))
                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(secondaryTextColor)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
    }

    // MARK: - Helpers

    private func statusColor(_ raw: String) -> Color {
        switch raw {
        case "healthy": return Color(red: 0.19, green: 0.82, blue: 0.35)
        case "slow": return Color(red: 1.0, green: 0.72, blue: 0.16)
        case "error": return Color(red: 1.0, green: 0.27, blue: 0.23)
        case "direct": return Color(red: 0.25, green: 0.62, blue: 1.0)
        default: return Color.secondary
        }
    }

    private func diagColor(_ raw: String) -> Color {
        switch raw {
        case "critical": return Color(red: 1.0, green: 0.27, blue: 0.23)
        case "warning": return Color(red: 1.0, green: 0.72, blue: 0.16)
        default: return Color(red: 0.19, green: 0.82, blue: 0.35)
        }
    }

    private func diagIcon(_ raw: String) -> String {
        switch raw {
        case "critical": return "xmark.octagon.fill"
        case "warning": return "exclamationmark.triangle.fill"
        default: return "checkmark.shield.fill"
        }
    }

    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        return df
    }()
}

struct OpenClashStatusWidget: Widget {
    let kind: String = "OpenClashStatusWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: OpenClashProvider()) { entry in
            OpenClashNativeWidgetView(entry: entry)
        }
        .configurationDisplayName("OpenClash 分流监控")
        .description("监控软路由 OpenClash 分流健康度、Wi-Fi/有线 DNS 与路由状态，支持一键切换节点。")
        .supportedFamilies([.systemMedium, .systemLarge])
    }
}

@main
struct OpenClashWidgetBundle: WidgetBundle {
    var body: some Widget {
        OpenClashStatusWidget()
    }
}
