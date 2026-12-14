import SharedKit
import SwiftUI
import UniformTypeIdentifiers

struct CandidateDropDelegate: DropDelegate {
    let groupName: String
    let targetCandidate: String
    @Binding var draggingCandidate: String?
    let appState: AppState

    func dropEntered(info: DropInfo) {
        guard let dragged = draggingCandidate, dragged != targetCandidate else { return }
        withAnimation(.easeInOut(duration: 0.14)) {
            appState.moveCandidate(in: groupName, dragged: dragged, target: targetCandidate)
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        draggingCandidate = nil
        return true
    }
}

struct WidgetContentView: View {
    @ObservedObject var appState: AppState
    let openSettings: () -> Void
    var onPopoverHeightChange: ((CGFloat) -> Void)? = nil

    @State private var showNetworkDetails: Bool = false
    @State private var draggingCandidate: String? = nil
    @State private var candidateSearchText: String = ""
    @State private var expandedPurityGroup: String? = nil

    static func estimatedPopoverHeight(
        appState: AppState,
        showNetworkDetails: Bool,
        expandedPurityGroup: String?
    ) -> CGFloat {
        // 精准估算内容高度并限制在 [250, 620]，避免 NSPopover 布局抖动或越界
        var h: CGFloat = 28 // 上下 padding
        h += 42             // headerBar
        if appState.statusBanner != nil { h += 34 }
        h += 44             // networkDiagnosticSection 基础条
        if showNetworkDetails {
            let issueLines = CGFloat(appState.diagnostics.issues.count) * 18
            let ifaceLines = CGFloat(max(1, appState.diagnostics.interfaces.count)) * 34
            h += 95 + issueLines + ifaceLines
        }
        if appState.overallStatus != .standby && appState.overallStatus != .offline {
            h += 34         // modeSwitcherBar
        }
        h += 12             // divider
        if appState.overallStatus == .standby || appState.displayedGroups.isEmpty {
            h += 150
        } else {
            for g in appState.displayedGroups {
                h += 58     // 单条策略卡片高度 + spacing
                if expandedPurityGroup == g.groupName && appState.purityInfo(for: g) != nil {
                    h += 76
                }
                if appState.expandedGroupName == g.groupName {
                    h += 30 // 候选标题栏
                    if g.candidates.count > 15 { h += 36 }
                    let visibleRows = min(g.candidates.count, 10)
                    h += CGFloat(visibleRows) * 30 + 12
                }
            }
        }
        h += 28             // footerBar
        return min(620, max(250, h))
    }

    private var desiredPopoverHeight: CGFloat {
        Self.estimatedPopoverHeight(
            appState: appState,
            showNetworkDetails: showNetworkDetails,
            expandedPurityGroup: expandedPurityGroup
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            headerBar

            if let banner = appState.statusBanner {
                Text(banner)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.accentColor.opacity(0.85), in: RoundedRectangle(cornerRadius: 10))
            }

            networkDiagnosticSection

            if appState.overallStatus != .standby && appState.overallStatus != .offline {
                modeSwitcherBar
            }

            Divider()
                .opacity(0.35)

            mainContentSection

            footerBar
        }
        .padding(14)
        .frame(width: 376, alignment: .topLeading)
        .frame(maxWidth: 376, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            onPopoverHeightChange?(desiredPopoverHeight)
        }
        .onChange(of: desiredPopoverHeight) { _, newHeight in
            onPopoverHeightChange?(newHeight)
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(appState.diagnostics.hasDNSMissing ? HealthStatus.error.color : appState.overallStatus.color)
                .frame(width: 9, height: 9)
                .shadow(color: (appState.diagnostics.hasDNSMissing ? HealthStatus.error.color : appState.overallStatus.color).opacity(0.6), radius: 4)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text("OpenClash")
                        .font(.system(size: 13.5, weight: .semibold))
                    if let ver = appState.kernelVersion, !ver.isEmpty {
                        Text(ver)
                            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: 80, alignment: .leading)
                    }
                }
                Text(statusSubtitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 4)

            locationMenu

            Button {
                Task { await appState.refreshAll(reason: "手动刷新") }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11.5, weight: .medium))
                    .rotationEffect(.degrees(appState.isRefreshing ? 360 : 0))
                    .animation(appState.isRefreshing ? .linear(duration: 0.9).repeatForever(autoreverses: false) : .default, value: appState.isRefreshing)
                    .frame(width: 24, height: 24)
                    .background(Color.primary.opacity(0.07), in: Circle())
            }
            .buttonStyle(.plain)
            .help("立即刷新状态与 DNS/路由检查")

            Button(action: openSettings) {
                Image(systemName: "gearshape")
                    .font(.system(size: 11.5, weight: .medium))
                    .frame(width: 24, height: 24)
                    .background(Color.primary.opacity(0.07), in: Circle())
            }
            .buttonStyle(.plain)
            .help("打开设置")
        }
    }

    private var statusSubtitle: String {
        if appState.diagnostics.hasDNSMissing {
            return "检测到 DNS 丢失"
        }
        switch appState.overallStatus {
        case .healthy: return "运行健康"
        case .slow: return "部分规则延迟偏高"
        case .error: return "部分规则节点异常"
        case .offline: return "软路由未连接"
        case .standby: return "当前位置待机"
        case .direct: return "直连模式"
        }
    }

    private var locationMenu: some View {
        Menu {
            Section("同步方式") {
                Button {
                    appState.setFollowSystemLocation(true)
                } label: {
                    Label(
                        "跟随系统位置（当前：\(appState.diagnostics.currentLocation)）",
                        systemImage: appState.config.followSystemLocation ? "checkmark" : "circle"
                    )
                }
            }

            Section("手动选用配置档案") {
                ForEach(availableLocationNames, id: \.self) { loc in
                    let isSelected = !appState.config.followSystemLocation && appState.activeLocationName == loc
                    let enabled = appState.profile(for: loc).enabled
                    Button {
                        appState.setFollowSystemLocation(false, manualLocation: loc)
                    } label: {
                        Label(
                            "\(loc)\(enabled ? "" : "（待机）")",
                            systemImage: isSelected ? "checkmark" : "slider.horizontal.3"
                        )
                    }
                }
            }

            if !appState.diagnostics.allLocations.isEmpty {
                Section("切换 macOS 系统网络位置") {
                    ForEach(appState.diagnostics.allLocations, id: \.self) { loc in
                        Button {
                            appState.switchSystemLocation(to: loc)
                        } label: {
                            Label(
                                loc == appState.diagnostics.currentLocation ? "\(loc)（当前系统）" : "切到系统位置：\(loc)",
                                systemImage: loc == appState.diagnostics.currentLocation ? "network" : "arrow.triangle.2.circlepath"
                            )
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: appState.config.followSystemLocation ? "location.fill" : "pin.fill")
                    .font(.system(size: 9.5))
                Text(appState.activeLocationName)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.primary.opacity(0.08), in: Capsule())
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("切换网络位置或 OpenClash 配置档案")
    }

    private var availableLocationNames: [String] {
        appState.availableLocationNames
    }

    // MARK: - DNS & Route Diagnostics

    private var networkDiagnosticSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    showNetworkDetails.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: diagIcon)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(diagTint)

                    if appState.diagnostics.severity != .ok, let firstIssue = appState.diagnostics.issues.first {
                        Text(firstIssue)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(diagTint)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    } else {
                        Text(appState.diagnostics.summaryLine)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    Spacer(minLength: 4)

                    if appState.diagnostics.issues.count > 1 {
                        Text("+\(appState.diagnostics.issues.count - 1)")
                            .font(.system(size: 9.5, weight: .bold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(diagTint.opacity(0.2), in: Capsule())
                            .foregroundStyle(diagTint)
                    }

                    Image(systemName: showNetworkDetails ? "chevron.up" : "chevron.down")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(diagBackground, in: RoundedRectangle(cornerRadius: 11))
                .overlay(
                    RoundedRectangle(cornerRadius: 11)
                        .stroke(diagTint.opacity(appState.diagnostics.severity == .ok ? 0.12 : 0.45), lineWidth: 0.8)
                )
            }
            .buttonStyle(.plain)

            if showNetworkDetails {
                networkDetailsCard
            }
        }
    }

    private var diagIcon: String {
        appState.diagnostics.severity.iconName
    }

    private var diagTint: Color {
        appState.diagnostics.severity.color
    }

    private var diagBackground: Color {
        switch appState.diagnostics.severity {
        case .ok: return Color.primary.opacity(0.05)
        case .warning: return HealthStatus.slow.color.opacity(0.14)
        case .critical: return HealthStatus.error.color.opacity(0.16)
        }
    }

    private var networkDetailsCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !appState.diagnostics.issues.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(appState.diagnostics.issues, id: \.self) { issue in
                        HStack(alignment: .top, spacing: 5) {
                            Text("•")
                            Text(issue)
                        }
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(diagTint)
                    }
                }
                Divider().opacity(0.25)
            }

            HStack {
                Text("全局生效 DNS")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                let dnsDisplay: (text: String, color: Color) = {
                    switch appState.diagnostics.dnsCheckState {
                    case .notChecked:
                        return ("检测中...", .secondary)
                    case .failed:
                        return ("采集失败", HealthStatus.slow.color)
                    case .ok:
                        if appState.diagnostics.globalDNSServers.isEmpty {
                            return ("丢失（空）", HealthStatus.error.color)
                        }
                        return (appState.diagnostics.globalDNSServers.joined(separator: ", "), .primary)
                    }
                }()
                Text(dnsDisplay.text)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(dnsDisplay.color)
            }

            HStack {
                Text("默认路由网关")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                let routeDisplay: (text: String, color: Color) = {
                    let iface = appState.diagnostics.defaultInterface ?? "--"
                    switch appState.diagnostics.routeCheckState {
                    case .notChecked:
                        return ("检测中...", .secondary)
                    case .failed:
                        return ("采集失败", HealthStatus.slow.color)
                    case .confirmedNoRoute:
                        return ("无默认路由", HealthStatus.error.color)
                    case .hasRoute:
                        if let gw = appState.diagnostics.defaultGateway {
                            return ("\(gw) (\(iface))", .primary)
                        } else if appState.diagnostics.hasIPv6DefaultRoute {
                            return ("IPv6 (\(iface))", .primary)
                        } else {
                            return ("隧道直连 (\(iface))", .primary)
                        }
                    }
                }()
                Text(routeDisplay.text)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(routeDisplay.color)
            }

            if !appState.diagnostics.interfaces.isEmpty {
                Divider().opacity(0.25)
                ForEach(appState.diagnostics.interfaces) { iface in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Image(systemName: iface.kind == .wifi ? "wifi" : "cable.connector")
                                .font(.system(size: 10))
                                .foregroundStyle(iface.isActive ? .primary : .secondary)
                            Text("\(iface.serviceName) (\(iface.device))")
                                .font(.system(size: 10.5, weight: .medium))
                                .lineLimit(1)
                            if iface.isDefaultRouteInterface {
                                Text("默认")
                                    .font(.system(size: 9, weight: .semibold))
                                    .padding(.horizontal, 4)
                                    .padding(.vertical, 1)
                                    .background(Color.accentColor.opacity(0.22), in: Capsule())
                            }
                            Spacer()
                            Text(iface.isActive ? (iface.ipAddress ?? "已连接") : "未连接")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        if iface.isActive {
                            HStack(spacing: 8) {
                                Text("GW: \(iface.router ?? "无")")
                                    .foregroundStyle(iface.routerMissing ? HealthStatus.slow.color : .secondary)
                                let ifaceDNSDisplay: (text: String, color: Color) = {
                                    if !iface.effectiveDNS.isEmpty {
                                        return ("DNS: \(iface.effectiveDNS.joined(separator: ","))", .secondary)
                                    }
                                    switch appState.diagnostics.dnsCheckState {
                                    case .notChecked:
                                        return ("DNS: 检测中", .secondary)
                                    case .failed:
                                        return ("DNS: 采集失败", HealthStatus.slow.color)
                                    case .ok:
                                        return ("DNS: 丢失", HealthStatus.error.color)
                                    }
                                }()
                                Text(ifaceDNSDisplay.text)
                                    .foregroundStyle(ifaceDNSDisplay.color)
                            }
                            .font(.system(size: 9.8, design: .monospaced))
                            .padding(.leading, 15)
                        }
                    }
                }
            }

            Divider().opacity(0.25)

            HStack(spacing: 8) {
                Button {
                    appState.openSystemNetworkSettings()
                } label: {
                    Label("系统网络设置", systemImage: "network")
                        .font(.system(size: 10.5, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)

                if !appState.diagnostics.currentLocation.isEmpty && appState.diagnostics.currentLocation != "未知" {
                    Button {
                        appState.switchSystemLocation(to: appState.diagnostics.currentLocation)
                    } label: {
                        Label("重载当前位置", systemImage: "arrow.triangle.2.circlepath")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .help("重新应用当前 macOS 网络位置，常用于 DNS 丢失时快速恢复")
                }

                Spacer()
            }
        }
        .padding(9)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - Mode Switcher (Rule / Global / Direct)

    private var modeSwitcherBar: some View {
        let modes: [(id: String, label: String)] = [
            ("rule", "规则"),
            ("global", "全局"),
            ("direct", "直连")
        ]
        return HStack(spacing: 4) {
            Text("模式")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.trailing, 2)

            ForEach(modes, id: \.id) { item in
                let isActive = appState.currentMode.lowercased() == item.id
                Button {
                    if !isActive {
                        appState.setMode(item.id)
                    }
                } label: {
                    Text(item.label)
                        .font(.system(size: 10.5, weight: isActive ? .semibold : .regular))
                        .foregroundStyle(isActive ? Color.white : Color.primary.opacity(0.82))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 3.5)
                        .frame(maxWidth: .infinity)
                        .background(
                            isActive ? Color.accentColor : Color.primary.opacity(0.06),
                            in: RoundedRectangle(cornerRadius: 7)
                        )
                }
                .buttonStyle(.plain)
                .disabled(appState.isSwitchingMode)
            }
        }
    }

    // MARK: - Main Rule Groups Content

    @ViewBuilder
    private var mainContentSection: some View {
        if appState.overallStatus == .standby {
            emptyStateView(
                icon: "moon.zzz.fill",
                title: "当前位置「\(appState.activeLocationName)」处于待机",
                message: "该网络位置尚未启用软路由监控。如需在此位置监控 OpenClash，请在设置中填入 API 地址并启用。"
            )
        } else if appState.overallStatus == .offline && appState.displayedGroups.isEmpty {
            emptyStateView(
                icon: "wifi.exclamationmark",
                title: "无法连接 OpenClash",
                message: appState.lastError ?? "请确认已连接到对应局域网，且 API 地址与 Secret 正确。"
            )
        } else if appState.displayedGroups.isEmpty {
            emptyStateView(
                icon: "list.bullet.rectangle",
                title: "暂无可展示的分流规则",
                message: "请点击右上角设置，勾选你希望在桌面展示的分流策略组。"
            )
        } else {
            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(spacing: 7) {
                    ForEach(appState.displayedGroups) { group in
                        ruleGroupCard(group)
                    }
                }
                .padding(.vertical, 1)
            }
        }
    }

    private func ruleGroupCard(_ group: RuleGroupDisplay) -> some View {
        let isExpanded = appState.expandedGroupName == group.groupName
        let isSwitching = appState.switchingGroupName == group.groupName

        return VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    candidateSearchText = ""
                    appState.toggleExpand(groupName: group.groupName)
                }
            } label: {
                HStack(spacing: 8) {
                    Circle()
                        .fill(group.status.color)
                        .frame(width: 7.5, height: 7.5)

                    VStack(alignment: .leading, spacing: 2.5) {
                        HStack(spacing: 5) {
                            Text(group.groupName)
                                .font(.system(size: 13.5, weight: .semibold))
                                .lineLimit(1)
                            if let purity = appState.purityInfo(for: group) {
                                Button {
                                    withAnimation(.easeInOut(duration: 0.16)) {
                                        expandedPurityGroup = (expandedPurityGroup == group.groupName) ? nil : group.groupName
                                    }
                                } label: {
                                    let expired = purity.isExpired()
                                    let badgeColor = expired ? .secondary : PurityClassifier.color(for: purity)
                                    Text(expired ? "核验过期·\(purity.countryCode)" : purity.richBadgeText)
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundStyle(badgeColor)
                                        .lineLimit(1)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(badgeColor.opacity(0.14), in: Capsule())
                                }
                                .buttonStyle(.plain)
                                .help("点击展开 ASN / 风险标记 / 出口 IP 明细")
                            }
                        }
                        Text(group.displaySubtitle)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }

                    Spacer(minLength: 6)

                    if isSwitching {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Text(group.delayText)
                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(group.status.color)
                            .padding(.horizontal, 7.5)
                            .padding(.vertical, 3)
                            .background(group.status.color.opacity(0.14), in: Capsule())
                    }

                    Image(systemName: isExpanded ? "chevron.up" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8.5)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expandedPurityGroup == group.groupName, let purity = appState.purityInfo(for: group) {
                purityDetailStrip(purity)
            }

            if isExpanded {
                Divider()
                    .opacity(0.25)
                    .padding(.horizontal, 10)

                candidateListView(for: group)
            }
        }
        .background(Color.primary.opacity(isExpanded ? 0.09 : 0.055), in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.primary.opacity(isExpanded ? 0.16 : 0.06), lineWidth: 0.7)
        )
    }

    private func candidateListView(for group: RuleGroupDisplay) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text("选择出口节点（\(group.candidates.count) · 可拖动排序）")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                if appState.hasCustomOrder(for: group.groupName) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            appState.resetCandidateOrder(for: group.groupName)
                        }
                    } label: {
                        Text("重置")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("恢复默认排序")
                }
                Button {
                    Task { await appState.testCandidates(for: group.groupName) }
                } label: {
                    HStack(spacing: 3) {
                        if appState.isTestingCandidates {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "bolt.horizontal.fill")
                                .font(.system(size: 9))
                        }
                        Text(group.candidates.count > 24 ? "测速(前24)" : "测速")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
            .padding(.top, 6)

            if group.candidates.count > 15 {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    TextField("搜索节点（如 jp、香港、03）", text: $candidateSearchText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11))
                    if !candidateSearchText.isEmpty {
                        Button {
                            candidateSearchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4.5)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
                .padding(.horizontal, 8)
                .padding(.top, 2)
            }

            let trimmedQuery = candidateSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
            let filteredCandidates = trimmedQuery.isEmpty
                ? group.candidates
                : group.candidates.filter { $0.localizedCaseInsensitiveContains(trimmedQuery) }

            LazyVStack(spacing: 2) {
                ForEach(filteredCandidates, id: \.self) { candidate in
                    let isSelected = (candidate == group.selectedChild)
                    let isDragging = (draggingCandidate == candidate)
                    let delayOpt = appState.candidateDelays[candidate] ?? nil
                    HStack(spacing: 6) {
                        Image(systemName: "line.3.horizontal")
                            .font(.system(size: 9))
                            .foregroundStyle(.secondary.opacity(0.45))

                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 10.5))
                            .foregroundStyle(isSelected ? Color.accentColor : Color.secondary.opacity(0.5))

                        Text(candidate)
                            .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                            .lineLimit(1)
                            .truncationMode(.tail)

                        Spacer(minLength: 4)

                        candidateDelayBadge(candidate: candidate, delay: delayOpt)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(
                        isDragging
                            ? Color.accentColor.opacity(0.24)
                            : (isSelected ? Color.accentColor.opacity(0.14) : Color.clear),
                        in: RoundedRectangle(cornerRadius: 7)
                    )
                    .contentShape(Rectangle())
                    .allowsHitTesting(!appState.isSwitchingMode && appState.switchingGroupName == nil)
                    .onTapGesture {
                        guard !appState.isSwitchingMode, appState.switchingGroupName == nil else { return }
                        appState.selectNode(candidate, in: group.groupName)
                    }
                    .onDrag {
                        draggingCandidate = candidate
                        return NSItemProvider(object: candidate as NSString)
                    }
                    .onDrop(
                        of: [.text],
                        delegate: CandidateDropDelegate(
                            groupName: group.groupName,
                            targetCandidate: candidate,
                            draggingCandidate: $draggingCandidate,
                            appState: appState
                        )
                    )
                }
            }
            .padding(.horizontal, 6)
            .padding(.bottom, 6)
        }
    }

    @ViewBuilder
    private func candidateDelayBadge(candidate: String, delay: Int?) -> some View {
        let upper = candidate.uppercased()
        if upper == "DIRECT" {
            Text("直连")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(HealthStatus.direct.color)
        } else if upper == "REJECT" || upper == "REJECT-DROP" {
            Text("拦截")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
        } else if upper == "PASS" {
            Text("放行")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(HealthStatus.direct.color)
        } else if let ms = delay, ms > 0 {
            let color = ProxyLogic.evaluateHealth(for: candidate, delayMs: ms).color
            Text("\(ms) ms")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(color)
        } else {
            Text("--")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary.opacity(0.6))
        }
    }

    private func purityDetailStrip(_ purity: IPPurityInfo) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Divider().opacity(0.25)
            HStack(spacing: 6) {
                Text("性质：\(purity.ispType.isEmpty ? purity.levelLabel : purity.ispType)")
                Spacer()
                let expired = purity.isExpired()
                let riskText: String = {
                    if expired {
                        return "核验过期（上次 \(SharedFormatters.hmsString(from: purity.checkedAt))）"
                    }
                    if purity.riskFlags.isEmpty {
                        return purity.riskVerified ? "无风险" : "未核验（仅 ASN 归属）"
                    }
                    return purity.riskFlags.joined(separator: "、")
                }()
                Text("风险：\(riskText)")
                    .foregroundStyle(
                        expired
                            ? .secondary
                            : (purity.riskFlags.isEmpty
                                ? (purity.riskVerified ? HealthStatus.healthy.color : .secondary)
                                : purityColor(purity.levelRaw))
                    )
            }
            .font(.system(size: 11, weight: .medium))

            if !purity.asn.isEmpty || !purity.isp.isEmpty {
                Text("ASN：\(purity.asn.isEmpty ? purity.isp : purity.asn)")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            HStack(spacing: 8) {
                Text("出口：\([purity.countryCode, purity.city].filter { !$0.isEmpty }.joined(separator: " ")) · \(purity.ip)")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button("复制IP") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(purity.ip, forType: .string)
                    appState.showBanner("已复制出口 IP：\(purity.ip)")
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)

                Button("复测") {
                    appState.triggerIPPurityRefresh(force: true)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 8)
    }

    private func purityColor(_ levelRaw: String) -> Color {
        PurityClassifier.color(for: levelRaw)
    }

    private func emptyStateView(icon: String, title: String, message: String) -> some View {
        VStack(spacing: 8) {
            Spacer(minLength: 10)
            Image(systemName: icon)
                .font(.system(size: 24))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.system(size: 12.5, weight: .semibold))
            Text(message)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 12)
            Button("打开设置") {
                openSettings()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .padding(.top, 2)
            Spacer(minLength: 10)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Footer

    private var footerBar: some View {
        HStack(spacing: 6) {
            if let ts = appState.lastUpdated {
                Text("更新于 \(SharedFormatters.hmsString(from: ts))")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
            } else {
                Text("准备就绪")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if appState.resolvedDashboardURL != nil {
                Button {
                    appState.openDashboardInBrowser()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "safari")
                            .font(.system(size: 10))
                        Text("打开后台")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("在浏览器中打开 OpenClash Web 后台")
            }
        }
        .padding(.top, 2)
    }
}
