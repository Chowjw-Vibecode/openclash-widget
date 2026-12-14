import SharedKit
import SwiftUI
import WidgetKit

struct OpenClashEntry: TimelineEntry {
    let date: Date
    let timelineBaseDate: Date
    let snapshot: WidgetSnapshot
    let isLoadedFromHost: Bool
    let loadErrorMessage: String?
    let isStale: Bool
}

struct OpenClashProvider: TimelineProvider {
    private static let staleThresholdSeconds: TimeInterval = 180

    func placeholder(in context: Context) -> OpenClashEntry {
        let now = Date()
        return OpenClashEntry(date: now, timelineBaseDate: now, snapshot: .placeholder, isLoadedFromHost: false, loadErrorMessage: nil, isStale: false)
    }

    private func makeCurrentEntry(now: Date = Date()) -> OpenClashEntry {
        switch SharedSnapshotStore.loadResult() {
        case .loaded(let snap):
            let stale = snap.isStale(at: now, staleThreshold: Self.staleThresholdSeconds)
            return OpenClashEntry(date: now, timelineBaseDate: now, snapshot: snap, isLoadedFromHost: true, loadErrorMessage: nil, isStale: stale)
        case .missing:
            return OpenClashEntry(date: now, timelineBaseDate: now, snapshot: .emptyNeutral, isLoadedFromHost: false, loadErrorMessage: nil, isStale: false)
        case .failed(let msg):
            return OpenClashEntry(date: now, timelineBaseDate: now, snapshot: .emptyNeutral, isLoadedFromHost: false, loadErrorMessage: msg, isStale: false)
        }
    }

    func getSnapshot(in context: Context, completion: @escaping (OpenClashEntry) -> Void) {
        completion(makeCurrentEntry())
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<OpenClashEntry>) -> Void) {
        let now = Date()
        let entry = makeCurrentEntry(now: now)
        var entries: [OpenClashEntry] = [entry]
        // 若当前快照有效，追加状态过期时间点与最早纯净度到期时间点条目，确保小组件及时切换过期态
        if entry.isLoadedFromHost {
            var refreshDates: [(Date, Bool)] = []
            if !entry.isStale {
                let expireAt = entry.snapshot.updatedAt.addingTimeInterval(Self.staleThresholdSeconds + 5)
                if expireAt > now {
                    refreshDates.append((expireAt, true))
                }
            }
            for g in entry.snapshot.groups {
                if let p = g.ipPurity, !p.isExpired(referenceDate: now) {
                    let purityExpireAt = p.checkedAt.addingTimeInterval(900)
                    if purityExpireAt > now {
                        let willBeStale = entry.isStale || entry.snapshot.isStale(at: purityExpireAt, staleThreshold: Self.staleThresholdSeconds)
                        refreshDates.append((purityExpireAt, willBeStale))
                    }
                }
            }
            refreshDates.sort { $0.0 < $1.0 }
            for (dt, staleFlag) in refreshDates {
                entries.append(
                    OpenClashEntry(
                        date: dt,
                        timelineBaseDate: now,
                        snapshot: entry.snapshot,
                        isLoadedFromHost: true,
                        loadErrorMessage: nil,
                        isStale: staleFlag
                    )
                )
            }
        }
        let next = Calendar.current.date(byAdding: .minute, value: 5, to: now) ?? now.addingTimeInterval(300)
        completion(Timeline(entries: entries, policy: .after(next)))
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
                raw: !entry.isLoadedFromHost ? "standby" : (entry.isStale ? "offline" : (snap.hasDNSMissing ? "error" : snap.overallStatusRaw)),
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

            Link(destination: SharedSnapshotStore.refreshURL(token: snap.actionToken)) {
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
        let effectiveSeverity: String = {
            if !entry.isLoadedFromHost {
                return entry.loadErrorMessage != nil ? "warning" : "ok"
            }
            return entry.isStale ? "warning" : snap.diagSeverityRaw
        }()
        let tint = diagColor(effectiveSeverity)
        let isAlert = effectiveSeverity != "ok"
        let text: String
        if !entry.isLoadedFromHost {
            text = entry.loadErrorMessage ?? "等待宿主应用启动并同步状态..."
        } else if entry.isStale {
            text = "状态已过期（上次 \(SharedFormatters.hmsString(from: snap.updatedAt))）· 点击唤醒"
        } else {
            text = isAlert ? (snap.issues.first ?? "网络诊断异常") : snap.networkSummary
        }

        return Link(destination: SharedSnapshotStore.openMenuURL) {
            HStack(spacing: 5) {
                Image(systemName: diagIcon(effectiveSeverity))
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
            if let err = entry.loadErrorMessage {
                emptyBox(
                    icon: "exclamationmark.triangle",
                    title: "读取状态快照失败",
                    subtitle: "点击打开宿主刷新（\(err)）",
                    url: SharedSnapshotStore.openMenuURL
                )
            } else {
                emptyBox(
                    icon: "bolt.shield",
                    title: "等待 OpenClashWidget 宿主运行",
                    subtitle: "点击此处打开菜单栏设置并同步实时分流状态",
                    url: SharedSnapshotStore.openMenuURL
                )
            }
        } else if snap.overallStatusRaw == "standby" {
            emptyBox(
                icon: "moon.zzz.fill",
                title: "位置「\(snap.activeLocation)」待机中",
                subtitle: "点击打开设置启用该位置的 OpenClash 监控",
                url: SharedSnapshotStore.settingsURL
            )
        } else if snap.groups.isEmpty {
            let errMsg = ProxyLogic.sanitizeSnapshotErrorMessage(snap.lastError) ?? "未获取到分流规则，点击打开设置检查 Secret"
            let cleanDisplay = snap.resolvedAPIURL.flatMap { url -> String? in
                let norm = ProxyLogic.normalizeControllerURL(url)
                return norm.isEmpty ? nil : displayControllerEndpoint(norm)
            }
            emptyBox(
                icon: "key.fill",
                title: cleanDisplay != nil ? "已发现 \(cleanDisplay!)" : "未连接到 OpenClash",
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

    private func purityPill(_ purity: IPPurityInfo) -> some View {
        let expired = purity.isExpired(referenceDate: entry.date) || purity.isExpired(referenceDate: entry.timelineBaseDate)
        let c: Color = expired ? .secondary : PurityClassifier.color(for: purity)
        let label = expired
            ? (purity.countryCode.isEmpty ? "核验过期" : "核验过期·\(purity.countryCode)")
            : purity.shortBadgeText
        return Text(label)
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
                        Link(destination: SharedSnapshotStore.selectURL(group: group.groupName, node: candidate, token: snap.actionToken)) {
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
            Image(systemName: HealthStatus.fromRaw(raw).symbolName)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(raw == "standby" || raw == "offline" ? secondaryTextColor : .primary)
                .frame(width: size + 1, height: size + 1)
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
            Text("更新于 \(SharedFormatters.hmsString(from: snap.updatedAt))")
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
                let norm = ProxyLogic.normalizeControllerURL(api)
                if !norm.isEmpty {
                    Text(displayControllerEndpoint(norm))
                        .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(secondaryTextColor)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
        }
    }

    // MARK: - Helpers

    private func displayControllerEndpoint(_ normalizedURL: String) -> String {
        if normalizedURL.hasPrefix("http://") {
            return String(normalizedURL.dropFirst("http://".count))
        }
        return normalizedURL
    }

    private func statusSymbol(_ raw: String) -> String {
        HealthStatus.fromRaw(raw).symbolName
    }

    private func statusColor(_ raw: String) -> Color {
        HealthStatus.fromRaw(raw).color
    }

    private func diagColor(_ raw: String) -> Color {
        NetworkDiagSeverity.fromRaw(raw).color
    }

    private func diagIcon(_ raw: String) -> String {
        NetworkDiagSeverity.fromRaw(raw).iconName
    }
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
