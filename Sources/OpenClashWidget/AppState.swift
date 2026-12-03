import Foundation
import SharedKit
import SwiftUI
import UserNotifications
import WidgetKit

@MainActor
final class AppState: ObservableObject {
    @Published var config: AppConfig
    @Published var diagnostics: NetworkDiagnostics = .empty
    @Published var resolvedAPIURL: String? = nil
    @Published var kernelVersion: String? = nil
    @Published var currentMode: String = "rule" // "rule" | "global" | "direct"
    @Published var isSwitchingMode: Bool = false
    @Published var leafPurityMap: [String: IPPurityInfo] = [:]
    @Published var isProbingPurity: Bool = false
    @Published var allProxies: [String: ProxyNodeInfo] = [:]
    @Published var orderedGroups: [String] = []
    @Published var displayedGroups: [RuleGroupDisplay] = []
    @Published var overallStatus: HealthStatus = .standby
    @Published var statusBarDots: [HealthStatus] = [.standby]
    @Published var statusBarSummary: String = "OpenClash"
    @Published var lastUpdated: Date? = nil
    @Published var isRefreshing: Bool = false
    @Published var lastError: String? = nil
    @Published var statusBanner: String? = nil

    // 展开某分流组时的候选节点延迟缓存
    @Published var expandedGroupName: String? = nil
    @Published var candidateDelays: [String: Int?] = [:]
    @Published var isTestingCandidates: Bool = false
    @Published var switchingGroupName: String? = nil

    @Published var launchAtLogin: Bool

    let client = OpenClashClient()
    let networkMonitor = SystemNetworkMonitor()
    let purityChecker = IPPurityChecker()
    private var pollTask: Task<Void, Never>?
    private var previousDNSMissing: Bool = false
    private var lastFullDiagAt: Date = .distantPast
    private var lastPurityCheckAt: Date = .distantPast
    private var lastPublishedSnapshot: WidgetSnapshot? = nil

    init() {
        self.config = ConfigStore.shared.load()
        self.launchAtLogin = ConfigStore.shared.isLaunchAtLoginEnabled()

        networkMonitor.onNetworkChanged = { [weak self] in
            Task { @MainActor [weak self] in
                await self?.refreshAll(reason: "网络变化")
            }
        }
    }

    func start() {
        requestNotificationPermissionIfNeeded()
        networkMonitor.start()
        restartPollingLoop()
        Task {
            await refreshAll(reason: "启动")
        }
    }

    func stop() {
        pollTask?.cancel()
        networkMonitor.stop()
    }

    // MARK: - Active Profile & Auto Discovery

    var activeLocationName: String {
        if config.followSystemLocation {
            return diagnostics.currentLocation
        }
        return config.manualLocationName ?? diagnostics.currentLocation
    }

    var activeProfile: LocationProfile {
        let name = activeLocationName
        if let existing = config.profiles[name] {
            return existing
        }
        return LocationProfile.defaultProfile(for: name)
    }

    func profile(for locationName: String) -> LocationProfile {
        config.profiles[locationName] ?? LocationProfile.defaultProfile(for: locationName)
    }

    func resolveAPICandidates(for profile: LocationProfile, diag: NetworkDiagnostics) -> [String] {
        let manual = profile.apiBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !profile.autoDiscoverAPI {
            return manual.isEmpty ? [] : [manual]
        }

        var ips: [String] = []
        func appendIfValid(_ ip: String?) {
            guard let ip, Self.isRoutableLANIPv4(ip), !ips.contains(ip) else { return }
            ips.append(ip)
        }

        // 1. 系统默认网关与活跃物理网卡 Router（主路由/单软路由最直接，且抗 Tailscale MagicDNS 干扰）
        appendIfValid(diag.defaultGateway)
        if let defIface = diag.interfaces.first(where: { $0.isDefaultRouteInterface }) {
            appendIfValid(defIface.router)
            for dns in defIface.effectiveDNS { appendIfValid(dns) }
            for dns in defIface.manualDNS { appendIfValid(dns) }
        }
        for iface in diag.activeInterfaces {
            appendIfValid(iface.router)
            for dns in iface.effectiveDNS { appendIfValid(dns) }
            for dns in iface.manualDNS { appendIfValid(dns) }
        }
        // 2. 全局非虚拟局域网 DNS（兼容主路由当网关、旁路由仅作 DNS 的拓扑）
        for dns in diag.globalDNSServers {
            appendIfValid(dns)
        }

        var urls = ips.map { "http://\($0):\(profile.apiPort)" }
        if !manual.isEmpty && !urls.contains(manual) {
            urls.append(manual)
        }
        return urls
    }

    func resolveAPIBaseURL(for profile: LocationProfile, diag: NetworkDiagnostics) -> String? {
        // 如果之前已经成功命中过且仍在当前候选中，优先沿用
        let candidates = resolveAPICandidates(for: profile, diag: diag)
        if let current = resolvedAPIURL, candidates.contains(current) {
            return current
        }
        return candidates.first
    }

    /// 排除 Tailscale MagicDNS (100.100.100.100) 与 Fake-IP (198.18.0.0/15)，仅接受真实局域网内网 IPv4
    static func isRoutableLANIPv4(_ ip: String) -> Bool {
        if ip == "100.100.100.100" { return false }
        let parts = ip.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        if parts[0] == 10 { return true }
        if parts[0] == 192 && parts[1] == 168 { return true }
        if parts[0] == 172 && (16...31).contains(parts[1]) { return true }
        return false
    }

    func updateProfile(_ profile: LocationProfile, secret: String? = nil) {
        config.profiles[profile.locationName] = profile
        if let secret {
            KeychainStore.saveSecret(secret, for: profile.locationName)
        }
        saveConfig()
        Task {
            await refreshAll(reason: "配置更新")
        }
    }

    func setFollowSystemLocation(_ follow: Bool, manualLocation: String? = nil) {
        config.followSystemLocation = follow
        if let manualLocation {
            config.manualLocationName = manualLocation
        }
        saveConfig()
        Task {
            await refreshAll(reason: "切换配置档案")
        }
    }

    func switchSystemLocation(to locationName: String) {
        Task {
            statusBanner = "正在切换系统网络位置到 \(locationName)..."
            let (ok, message) = await networkMonitor.switchSystemLocation(to: locationName)
            statusBanner = message
            if ok {
                config.followSystemLocation = true
                saveConfig()
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                await refreshAll(reason: "系统位置已切换")
            }
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if statusBanner == message {
                statusBanner = nil
            }
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        launchAtLogin = enabled
        ConfigStore.shared.setLaunchAtLogin(enabled)
    }

    func setLockWidgetPosition(_ locked: Bool) {
        config.lockWidgetPosition = locked
        saveConfig()
    }

    func saveWindowFrame(_ frame: NSRect) {
        config.widgetFrame = WindowFrameConfig(
            x: frame.origin.x,
            y: frame.origin.y,
            width: frame.size.width,
            height: frame.size.height
        )
        saveConfig()
    }

    func toggleStatusBarGroup(_ groupName: String) {
        var p = activeProfile
        if let idx = p.statusBarGroups.firstIndex(of: groupName) {
            p.statusBarGroups.remove(at: idx)
        } else {
            p.statusBarGroups.append(groupName)
        }
        config.profiles[p.locationName] = p
        saveConfig()
        recomputeStatusBarIndicator()
        Task { await refreshAll(reason: "更新状态栏监控目标") }
    }

    func clearStatusBarGroups() {
        var p = activeProfile
        p.statusBarGroups = []
        config.profiles[p.locationName] = p
        saveConfig()
        recomputeStatusBarIndicator()
    }

    func recomputeStatusBarIndicator() {
        let profile = activeProfile
        if overallStatus == .standby || overallStatus == .offline {
            statusBarDots = [overallStatus]
            statusBarSummary = "OpenClash（\(activeLocationName)）：\(overallStatus.label)"
            return
        }
        if !profile.statusBarGroups.isEmpty {
            var dots: [HealthStatus] = []
            var lines: [String] = []
            for targetName in profile.statusBarGroups {
                if let group = displayedGroups.first(where: { $0.groupName == targetName }) {
                    dots.append(group.status)
                    lines.append("\(group.groupName)：\(group.delayText)（\(group.displaySubtitle)）")
                } else {
                    dots.append(.offline)
                    lines.append("\(targetName)：未找到")
                }
            }
            if !dots.isEmpty {
                statusBarDots = dots
                statusBarSummary = lines.joined(separator: "\n")
                return
            }
        }
        statusBarDots = [overallStatus]
        statusBarSummary = "OpenClash（\(activeLocationName) · 全部规则汇总）：\(overallStatus.label)"
    }

    func saveConfig() {
        ConfigStore.shared.save(config)
    }

    // MARK: - Polling & Refresh

    func restartPollingLoop() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let interval: Int
                switch self.overallStatus {
                case .offline:
                    interval = 90
                case .standby:
                    interval = 60
                default:
                    interval = max(5, self.config.refreshIntervalSeconds)
                }
                try? await Task.sleep(nanoseconds: UInt64(interval) * 1_000_000_000)
                if Task.isCancelled { break }
                await self.refreshAll(reason: "定时轮询", fullNetworkDiag: false)
            }
        }
    }

    func refreshAll(reason: String = "手动", fullNetworkDiag: Bool = true) async {
        if isRefreshing { return }
        isRefreshing = true
        defer {
            isRefreshing = false
            recomputeStatusBarIndicator()
            publishWidgetSnapshot()
        }

        // 1. 分层网络体检：启动/网络变化/手动/超过60秒跑完整多网卡体检；高频轮询只跑单次轻量 DNS 检查
        let needsFullDiag = fullNetworkDiag
            || diagnostics.allLocations.isEmpty
            || Date().timeIntervalSince(lastFullDiagAt) >= 60

        var diag = self.diagnostics
        if needsFullDiag {
            let provisionalProfile = activeProfile
            let manualHost: String? = (!provisionalProfile.autoDiscoverAPI && !provisionalProfile.apiBaseURL.isEmpty)
                ? client.extractHost(from: provisionalProfile.apiBaseURL)
                : nil

            diag = await networkMonitor.collectDiagnostics(expectedSoftRouterHost: manualHost)
            self.diagnostics = diag
            self.lastFullDiagAt = Date()
        } else {
            let quickDNS = await networkMonitor.quickCheckGlobalDNS()
            if quickDNS != diag.globalDNSServers {
                // DNS 发生变动（例如突发丢失或恢复），立即升级跑一次完整体检
                let provisionalProfile = activeProfile
                let manualHost: String? = (!provisionalProfile.autoDiscoverAPI && !provisionalProfile.apiBaseURL.isEmpty)
                    ? client.extractHost(from: provisionalProfile.apiBaseURL)
                    : nil
                diag = await networkMonitor.collectDiagnostics(expectedSoftRouterHost: manualHost)
                self.diagnostics = diag
                self.lastFullDiagAt = Date()
            }
        }

        // 同步系统全部网络位置到 config.profiles
        var changed = false
        for loc in diag.allLocations where config.profiles[loc] == nil {
            config.profiles[loc] = LocationProfile.defaultProfile(for: loc)
            changed = true
        }
        if !diag.currentLocation.isEmpty && diag.currentLocation != "未知" && config.profiles[diag.currentLocation] == nil {
            config.profiles[diag.currentLocation] = LocationProfile.defaultProfile(for: diag.currentLocation)
            changed = true
        }
        if changed {
            saveConfig()
        }

        // 如果检测到新的 DNS 丢失，发本地通知提醒
        if diag.hasDNSMissing && !previousDNSMissing {
            sendDNSAlertNotification(issues: diag.issues)
        }
        previousDNSMissing = diag.hasDNSMissing

        // 2. 确定当前生效的配置档案和自动发现的 API 地址（多候选自动回退，兼容 Tailscale / 旁路由）
        let profile = activeProfile
        let candidates = resolveAPICandidates(for: profile, diag: diag)
        guard profile.enabled, !candidates.isEmpty else {
            self.resolvedAPIURL = nil
            self.kernelVersion = nil
            self.displayedGroups = []
            self.overallStatus = .standby
            self.lastError = nil
            self.lastUpdated = Date()
            return
        }

        let secret = KeychainStore.loadSecret(for: profile.locationName)
        var baseURL = resolveAPIBaseURL(for: profile, diag: diag) ?? candidates[0]
        var detectedVersion: String? = nil

        // 若有多个候选 IP 且尚未确定可用地址，或当前地址连不上时，自动尝试其他候选
        if candidates.count > 1 {
            let orderedTry = [baseURL] + candidates.filter { $0 != baseURL }
            var lastErr: Error? = nil
            for candidateURL in orderedTry {
                do {
                    let ver = try await client.fetchVersion(baseURL: candidateURL, secret: secret)
                    baseURL = candidateURL
                    detectedVersion = ver
                    lastErr = nil
                    break
                } catch OpenClashAPIError.httpError(401, _) {
                    // 401 说明端口和地址已精准命中 OpenClash，只是 Secret 不对，立刻锁定该地址
                    baseURL = candidateURL
                    lastErr = OpenClashAPIError.httpError(401, "")
                    break
                } catch {
                    lastErr = error
                }
            }
            if detectedVersion == nil, let err = lastErr {
                self.resolvedAPIURL = baseURL
                self.kernelVersion = nil
                self.lastError = err.localizedDescription
                self.overallStatus = .offline
                self.lastUpdated = Date()
                return
            }
        }

        let finalBaseURL = baseURL
        self.resolvedAPIURL = finalBaseURL

        // 3. 查询 OpenClash API
        do {
            let ver: String
            if let already = detectedVersion {
                ver = already
            } else {
                ver = try await client.fetchVersion(baseURL: finalBaseURL, secret: secret)
            }
            async let modeTask = client.fetchMode(baseURL: finalBaseURL, secret: secret)
            async let proxiesTask = client.fetchProxies(baseURL: finalBaseURL, secret: secret)
            let (mode, proxiesResult) = try await (modeTask, proxiesTask)

            self.kernelVersion = ver
            self.currentMode = mode
            self.allProxies = proxiesResult.proxies
            self.orderedGroups = proxiesResult.orderedGroups
            self.lastError = nil

            var targetGroups = profile.pinnedGroups.filter { proxiesResult.proxies[$0] != nil }
            if targetGroups.isEmpty {
                targetGroups = Array(proxiesResult.orderedGroups.prefix(6))
            }
            // 若菜单栏指定了多个分流规则，确保它们都被拉取测速
            for sbGroup in profile.statusBarGroups {
                if !sbGroup.isEmpty,
                   proxiesResult.proxies[sbGroup] != nil,
                   !targetGroups.contains(sbGroup) {
                    targetGroups.append(sbGroup)
                }
            }

            var resolvedMap: [String: (selectedChild: String, leaf: String, testableTarget: String, isNested: Bool)] = [:]
            var targetsToTest: [String] = []
            for groupName in targetGroups {
                let res = OpenClashClient.resolveLeaf(for: groupName, proxies: proxiesResult.proxies)
                resolvedMap[groupName] = res
                targetsToTest.append(res.testableTarget)
            }

            let delays = await client.testDelays(
                nodeNames: targetsToTest,
                baseURL: finalBaseURL,
                secret: secret,
                testURL: profile.testURL,
                timeoutMs: 3000
            )

            var items: [RuleGroupDisplay] = []
            var worstStatus: HealthStatus = .healthy
            var anyProxyTested = false

            for groupName in targetGroups {
                guard let groupInfo = proxiesResult.proxies[groupName],
                      let res = resolvedMap[groupName] else { continue }
                let delayVal = (delays[res.testableTarget] ?? nil) ?? proxiesResult.proxies[res.testableTarget]?.lastDelay
                let status = OpenClashClient.evaluateHealth(for: res.leaf, delayMs: delayVal)
                if status != .direct {
                    anyProxyTested = true
                    if status == .error {
                        worstStatus = .error
                    } else if status == .slow && worstStatus == .healthy {
                        worstStatus = .slow
                    }
                }
                let sortedCandidates = OpenClashClient.sortCandidates(
                    groupInfo.all,
                    proxies: proxiesResult.proxies,
                    priorityKeywords: config.priorityKeywords,
                    regionOrder: config.regionOrder,
                    customOrder: profile.customCandidateOrders[groupName] ?? []
                )
                items.append(RuleGroupDisplay(
                    groupName: groupName,
                    selectedChild: res.selectedChild,
                    resolvedLeaf: res.leaf,
                    isNested: res.isNested,
                    delayMs: delayVal,
                    status: status,
                    candidates: sortedCandidates,
                    groupType: groupInfo.type
                ))
            }

            self.displayedGroups = items
            self.overallStatus = anyProxyTested ? worstStatus : .healthy
            self.lastUpdated = Date()

            // 若当前正展开某个分流组，同步更新展开列表里当前选中项的延迟，保证上下 100% 一致
            if let exp = expandedGroupName,
               let expGroup = items.first(where: { $0.groupName == exp }),
               let liveDelay = expGroup.delayMs {
                self.candidateDelays[expGroup.selectedChild] = liveDelay
            }

            // 长周期（每 5 分钟）重测，或检测到任意展示策略组缺失纯净度（含 URLTest 切换了新底层节点）时自动补测
            let hasMissingPurity = items.contains { g in
                let u = g.resolvedLeaf.uppercased()
                guard u != "DIRECT" && u != "REJECT" && u != "REJECT-DROP" && u != "PASS" && u != "--" else { return false }
                let isTestable = IPPurityChecker.isDefaultLikeGroup(g.groupName) || !IPPurityChecker.traceURLs(for: g.groupName).isEmpty
                return isTestable && leafPurityMap[g.resolvedLeaf] == nil
            }
            if config.enableIPPurityCheck && (hasMissingPurity || Date().timeIntervalSince(lastPurityCheckAt) >= 300) {
                Task { await refreshIPPurity(force: false) }
            }
        } catch {
            self.kernelVersion = nil
            self.lastError = error.localizedDescription
            self.overallStatus = .offline
            self.lastUpdated = Date()
        }
    }

    // MARK: - 推送快照到原生 WidgetKit 小组件

    func publishWidgetSnapshot() {
        let severityRaw: String
        switch diagnostics.severity {
        case .ok: severityRaw = "ok"
        case .warning: severityRaw = "warning"
        case .critical: severityRaw = "critical"
        }

        let widgetGroups: [WidgetRuleItem] = displayedGroups.map { g in
            // 选取最多 4 个高频候选（确保当前选中的一定包含在内）
            var quick = Array(g.candidates.prefix(4))
            if !quick.contains(g.selectedChild), !g.selectedChild.isEmpty, g.selectedChild != "--" {
                if quick.count >= 4 { quick.removeLast() }
                quick.insert(g.selectedChild, at: 0)
            }
            return WidgetRuleItem(
                groupName: g.groupName,
                selectedChild: g.selectedChild,
                resolvedLeaf: g.resolvedLeaf,
                isNested: g.isNested,
                delayMs: g.delayMs,
                statusRaw: g.status.rawValue,
                quickCandidates: quick,
                ipPurity: config.enableIPPurityCheck ? purityInfo(for: g) : nil
            )
        }

        let snapshot = WidgetSnapshot(
            updatedAt: lastUpdated ?? Date(),
            activeLocation: activeLocationName,
            systemLocation: diagnostics.currentLocation,
            followSystemLocation: config.followSystemLocation,
            resolvedAPIURL: resolvedAPIURL,
            kernelVersion: kernelVersion,
            overallStatusRaw: overallStatus.rawValue,
            lastError: lastError,
            networkSummary: diagnostics.summaryLine,
            diagSeverityRaw: severityRaw,
            hasDNSMissing: diagnostics.hasDNSMissing,
            issues: diagnostics.issues,
            groups: widgetGroups,
            ipPurity: nil
        )
        SharedSnapshotStore.save(snapshot)
        WidgetCenter.shared.reloadAllTimelines()
    }

    func purityInfo(for group: RuleGroupDisplay) -> IPPurityInfo? {
        guard config.enableIPPurityCheck else { return nil }
        let upper = group.resolvedLeaf.uppercased()
        if upper == "DIRECT" || upper == "REJECT" || upper == "REJECT-DROP" || upper == "PASS" {
            return nil
        }
        return leafPurityMap[group.resolvedLeaf]
    }

    func refreshIPPurity(force: Bool = false) async {
        guard config.enableIPPurityCheck || force else { return }
        if isProbingPurity { return }
        if !force && Date().timeIntervalSince(lastPurityCheckAt) < 25 { return }
        isProbingPurity = true
        defer { isProbingPurity = false }

        var updated = force ? [:] : leafPurityMap
        let groupsSnapshot = displayedGroups

        // 1. 探测默认策略出口并绑定到其最终底层节点
        if let defGroup = groupsSnapshot.first(where: { IPPurityChecker.isDefaultLikeGroup($0.groupName) }) ?? groupsSnapshot.first {
            let upper = defGroup.resolvedLeaf.uppercased()
            if upper != "DIRECT" && upper != "REJECT" && upper != "REJECT-DROP" {
                if let info = await purityChecker.probeDefault() {
                    updated[defGroup.resolvedLeaf] = info
                }
            }
        }

        // 2. 对带有专属分流探针的策略组（如 AI / Discord 等），独立探测其真实落地 IP 并按底层节点缓存
        for group in groupsSnapshot {
            let leaf = group.resolvedLeaf
            let upper = leaf.uppercased()
            if upper == "DIRECT" || upper == "REJECT" || upper == "REJECT-DROP" { continue }
            if updated[leaf] != nil { continue }
            if !IPPurityChecker.traceURLs(for: group.groupName).isEmpty {
                if let info = await purityChecker.probeForGroup(group.groupName) {
                    updated[leaf] = info
                }
            }
        }

        if !updated.isEmpty {
            self.leafPurityMap = updated
            self.lastPurityCheckAt = Date()
            publishWidgetSnapshot()
        }
    }

    // MARK: - 展开切换与候选测速

    func toggleExpand(groupName: String) {
        if expandedGroupName == groupName {
            expandedGroupName = nil
            return
        }
        expandedGroupName = groupName
        // 不自动批量测速，先读取 OpenClash 历史延迟；但当前选中项优先对齐顶部卡片的最新实时延迟，避免上下数值分裂
        if let groupInfo = allProxies[groupName] {
            var cached: [String: Int?] = [:]
            for c in groupInfo.all.prefix(40) {
                if let info = allProxies[c], info.isGroup {
                    let target = OpenClashClient.resolveLeaf(for: c, proxies: allProxies).testableTarget
                    cached[c] = allProxies[target]?.lastDelay
                } else {
                    cached[c] = allProxies[c]?.lastDelay
                }
            }
            if let currentGroup = displayedGroups.first(where: { $0.groupName == groupName }),
               let liveDelay = currentGroup.delayMs {
                cached[currentGroup.selectedChild] = liveDelay
            }
            self.candidateDelays = cached
        }
    }

    func testCandidates(for groupName: String) async {
        guard let groupInfo = allProxies[groupName] else { return }
        let profile = activeProfile
        guard profile.enabled, let baseURL = resolvedAPIURL, !baseURL.isEmpty else { return }
        let secret = KeychainStore.loadSecret(for: profile.locationName)

        isTestingCandidates = true
        defer { isTestingCandidates = false }

        let sortedAll = OpenClashClient.sortCandidates(
            groupInfo.all,
            proxies: allProxies,
            priorityKeywords: config.priorityKeywords,
            regionOrder: config.regionOrder,
            customOrder: profile.customCandidateOrders[groupName] ?? []
        )
        let candidates = Array(sortedAll.prefix(24))
        var targetToLeaf: [String: String] = [:]
        var leaves: [String] = []
        for c in candidates {
            if let info = allProxies[c], info.isGroup {
                let target = OpenClashClient.resolveLeaf(for: c, proxies: allProxies).testableTarget
                targetToLeaf[c] = target
                leaves.append(target)
            } else {
                targetToLeaf[c] = c
                leaves.append(c)
            }
        }

        let delays = await client.testDelays(
            nodeNames: leaves,
            baseURL: baseURL,
            secret: secret,
            testURL: profile.testURL
        )

        var mapped: [String: Int?] = [:]
        for c in candidates {
            let leaf = targetToLeaf[c] ?? c
            mapped[c] = delays[leaf] ?? nil
        }
        self.candidateDelays = mapped

        // 将手动测速结果同步回顶部卡片、菜单栏状态灯与桌面小组件，保持上下 100% 一致
        if let gIdx = displayedGroups.firstIndex(where: { $0.groupName == groupName }) {
            let old = displayedGroups[gIdx]
            if let freshDelay = mapped[old.selectedChild] {
                let newStatus = OpenClashClient.evaluateHealth(for: old.resolvedLeaf, delayMs: freshDelay)
                displayedGroups[gIdx] = RuleGroupDisplay(
                    groupName: old.groupName,
                    selectedChild: old.selectedChild,
                    resolvedLeaf: old.resolvedLeaf,
                    isNested: old.isNested,
                    delayMs: freshDelay,
                    status: newStatus,
                    candidates: old.candidates,
                    groupType: old.groupType
                )
                recomputeStatusBarIndicator()
                publishWidgetSnapshot()
            }
        }
    }

    func hasCustomOrder(for groupName: String) -> Bool {
        !(activeProfile.customCandidateOrders[groupName]?.isEmpty ?? true)
    }

    func moveCandidate(in groupName: String, dragged: String, target: String) {
        guard dragged != target,
              let gIdx = displayedGroups.firstIndex(where: { $0.groupName == groupName }) else { return }
        var list = displayedGroups[gIdx].candidates
        guard let from = list.firstIndex(of: dragged),
              let to = list.firstIndex(of: target),
              from != to else { return }
        let item = list.remove(at: from)
        list.insert(item, at: to)

        let old = displayedGroups[gIdx]
        displayedGroups[gIdx] = RuleGroupDisplay(
            groupName: old.groupName,
            selectedChild: old.selectedChild,
            resolvedLeaf: old.resolvedLeaf,
            isNested: old.isNested,
            delayMs: old.delayMs,
            status: old.status,
            candidates: list,
            groupType: old.groupType
        )

        var p = activeProfile
        p.customCandidateOrders[groupName] = list
        config.profiles[p.locationName] = p
        saveConfig()
        publishWidgetSnapshot()
    }

    func resetCandidateOrder(for groupName: String) {
        var p = activeProfile
        p.customCandidateOrders.removeValue(forKey: groupName)
        config.profiles[p.locationName] = p
        saveConfig()

        if let gIdx = displayedGroups.firstIndex(where: { $0.groupName == groupName }),
           let groupInfo = allProxies[groupName] {
            let resorted = OpenClashClient.sortCandidates(
                groupInfo.all,
                proxies: allProxies,
                priorityKeywords: config.priorityKeywords,
                regionOrder: config.regionOrder,
                customOrder: []
            )
            let old = displayedGroups[gIdx]
            displayedGroups[gIdx] = RuleGroupDisplay(
                groupName: old.groupName,
                selectedChild: old.selectedChild,
                resolvedLeaf: old.resolvedLeaf,
                isNested: old.isNested,
                delayMs: old.delayMs,
                status: old.status,
                candidates: resorted,
                groupType: old.groupType
            )
            publishWidgetSnapshot()
        }
    }

    var resolvedDashboardURL: URL? {
        let raw = activeProfile.dashboardPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = raw.isEmpty ? "/cgi-bin/luci/admin/services/openclash" : raw
        if target.hasPrefix("http://") || target.hasPrefix("https://") {
            return URL(string: target)
        }
        guard let base = resolvedAPIURL ?? resolveAPIBaseURL(for: activeProfile, diag: diagnostics), !base.isEmpty else {
            return nil
        }
        var cleanBase = base
        while cleanBase.hasSuffix("/") { cleanBase.removeLast() }
        if target.hasPrefix("/cgi-bin/") {
            // OpenWrt LuCI 走 80 端口（不带 9090）
            if let host = client.extractHost(from: cleanBase) {
                return URL(string: "http://\(host)\(target)")
            }
        }
        let suffix = target.hasPrefix("/") ? target : "/\(target)"
        return URL(string: "\(cleanBase)\(suffix)")
    }

    func openDashboardInBrowser() {
        guard let url = resolvedDashboardURL else {
            statusBanner = "未检测到软路由地址，无法打开后台"
            return
        }
        NSWorkspace.shared.open(url)
    }

    func openSystemNetworkSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Network-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    func setMode(_ mode: String) {
        let profile = activeProfile
        guard profile.enabled, let baseURL = resolvedAPIURL ?? resolveAPIBaseURL(for: profile, diag: diagnostics), !baseURL.isEmpty else {
            return
        }
        let secret = KeychainStore.loadSecret(for: profile.locationName)
        isSwitchingMode = true
        Task {
            do {
                try await client.setMode(mode, baseURL: baseURL, secret: secret)
                self.currentMode = mode
                self.isSwitchingMode = false
                await self.refreshAll(reason: "切换运行模式", fullNetworkDiag: false)
            } catch {
                self.isSwitchingMode = false
                self.statusBanner = "切换模式失败：\(error.localizedDescription)"
            }
        }
    }

    func selectNode(_ nodeName: String, in groupName: String) {
        let profile = activeProfile
        guard profile.enabled, let baseURL = resolvedAPIURL ?? resolveAPIBaseURL(for: profile, diag: diagnostics), !baseURL.isEmpty else {
            return
        }
        let secret = KeychainStore.loadSecret(for: profile.locationName)

        switchingGroupName = groupName
        Task {
            do {
                try await client.selectProxy(
                    groupName: groupName,
                    nodeName: nodeName,
                    baseURL: baseURL,
                    secret: secret
                )
                self.expandedGroupName = nil
                self.switchingGroupName = nil
                await self.refreshAll(reason: "切换节点")
                if self.config.enableIPPurityCheck {
                    Task {
                        try? await Task.sleep(nanoseconds: 1_200_000_000)
                        await self.refreshIPPurity(force: true)
                    }
                }
            } catch {
                self.switchingGroupName = nil
                self.statusBanner = "切换失败：\(error.localizedDescription)"
            }
        }
    }

    // MARK: - Notifications

    private func requestNotificationPermissionIfNeeded() {
        guard Bundle.main.bundlePath.hasSuffix(".app") else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func sendDNSAlertNotification(issues: [String]) {
        guard Bundle.main.bundlePath.hasSuffix(".app") else { return }
        let content = UNMutableNotificationContent()
        content.title = "OpenClash 小组件：检测到 DNS 异常"
        content.body = issues.prefix(2).joined(separator: "；")
        content.sound = .default
        let req = UNNotificationRequest(identifier: "dns-alert-\(Int(Date().timeIntervalSince1970))", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }
}
