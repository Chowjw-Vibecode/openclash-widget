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
    /// 每次启动生成的进程级随机令牌，用于校验来自原生 WidgetKit 的 openclashwidget:// 写操作回调
    let widgetActionToken: String = UUID().uuidString.replacingOccurrences(of: "-", with: "")

    private let snapshotWriteQueue = DispatchQueue(label: "io.github.openclashwidget.snapshot-io", qos: .utility)
    private var pollTask: Task<Void, Never>?
    private var actionTask: Task<Void, Never>?
    private var bannerClearTask: Task<Void, Never>?
    private var previousDNSMissing: Bool = false
    private var lastFullDiagAt: Date = .distantPast
    private var lastPurityCheckAt: Date = .distantPast
    private var lastPublishedSnapshot: WidgetSnapshot? = nil
    private var pendingRefresh: Bool = false
    private var pendingFullDiag: Bool = false

    init() {
        self.config = ConfigStore.shared.load()
        self.launchAtLogin = ConfigStore.shared.isLaunchAtLoginEnabled()

        networkMonitor.setOnNetworkChanged { [weak self] in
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
        actionTask?.cancel()
        bannerClearTask?.cancel()
        networkMonitor.stop()
    }

    func showBanner(_ message: String, autoClearAfter seconds: TimeInterval = 3.0) {
        bannerClearTask?.cancel()
        statusBanner = message
        bannerClearTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0.5, seconds) * 1_000_000_000))
            guard !Task.isCancelled, let self, self.statusBanner == message else { return }
            self.statusBanner = nil
        }
    }

    // MARK: - Active Profile & Auto Discovery

    var availableLocationNames: [String] {
        var set = Set(diagnostics.allLocations)
        for key in config.profiles.keys {
            set.insert(key)
        }
        return Array(set).sorted()
    }

    var activeLocationName: String {
        if config.followSystemLocation {
            return diagnostics.currentLocation
        }
        return config.manualLocationName ?? diagnostics.currentLocation
    }

    var activeProfile: LocationProfile {
        let name = activeLocationName
        return config.profiles[name] ?? LocationProfile(locationName: name)
    }

    func profile(for locationName: String) -> LocationProfile {
        config.profiles[locationName] ?? LocationProfile(locationName: locationName)
    }

    private func manualExpectedHost(for profile: LocationProfile) -> String? {
        (!profile.autoDiscoverAPI && !profile.apiBaseURL.isEmpty)
            ? client.extractHost(from: profile.apiBaseURL)
            : nil
    }

    func resolveAPICandidates(for profile: LocationProfile, diag: NetworkDiagnostics) -> [String] {
        let manual = profile.apiBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !profile.autoDiscoverAPI {
            return manual.isEmpty ? [] : [manual]
        }

        var ips: [String] = []
        func appendIfValid(_ ip: String?) {
            guard let ip, ProxyLogic.isRoutableLANIPv4(ip), !ips.contains(ip) else { return }
            ips.append(ip)
        }

        // 1. 系统默认网关与活跃物理网卡 Router（抗 Tailscale MagicDNS 干扰）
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
        // 2. 全局非虚拟局域网 DNS（兼容旁路由仅作 DNS 拓扑）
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
        let candidates = resolveAPICandidates(for: profile, diag: diag)
        if let current = resolvedAPIURL, candidates.contains(current) {
            return current
        }
        return candidates.first
    }

    func updateProfile(_ profile: LocationProfile, secret: String? = nil) {
        config.profiles[profile.locationName] = profile
        if let secret {
            SecretStore.saveSecret(secret, for: profile.locationName)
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
            showBanner("正在切换系统网络位置到 \(locationName)...", autoClearAfter: 35.0)
            let (ok, message) = await networkMonitor.switchSystemLocation(to: locationName)
            showBanner(message, autoClearAfter: 3.0)
            if ok {
                config.followSystemLocation = true
                saveConfig()
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                await refreshAll(reason: "系统位置已切换")
            }
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        launchAtLogin = enabled
        ConfigStore.shared.setLaunchAtLogin(enabled)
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

    private func probeFirstWorkingAPI(
        candidates: [String],
        preferred: String,
        secret: String
    ) async -> (url: String, version: String?, error: Error?) {
        // 先快速直试当前已记住的首选地址，命中则零额外探测开销
        do {
            let ver = try await client.fetchVersion(baseURL: preferred, secret: secret)
            return (preferred, ver, nil)
        } catch OpenClashAPIError.httpError(401, _) {
            return (preferred, nil, OpenClashAPIError.httpError(401, ""))
        } catch {
            let rest = candidates.filter { $0 != preferred }
            guard !rest.isEmpty else {
                return (preferred, nil, error)
            }
            // 其余候选并发探测，首个成功或返回 401 即取消剩余任务，避免串行超时叠加
            let clientRef = self.client
            return await withTaskGroup(of: (String, String?, Error?).self) { group in
                for url in rest {
                    group.addTask {
                        do {
                            let ver = try await clientRef.fetchVersion(baseURL: url, secret: secret)
                            return (url, ver, nil)
                        } catch OpenClashAPIError.httpError(401, _) {
                            return (url, nil, OpenClashAPIError.httpError(401, ""))
                        } catch {
                            return (url, nil, error)
                        }
                    }
                }
                var lastErr: Error? = error
                for await result in group {
                    if result.1 != nil {
                        group.cancelAll()
                        return result
                    }
                    if case OpenClashAPIError.httpError(401, _)? = result.2 {
                        group.cancelAll()
                        return result
                    }
                    if let err = result.2 { lastErr = err }
                }
                return (preferred, nil, lastErr)
            }
        }
    }

    func refreshAll(reason: String = "手动", fullNetworkDiag: Bool = true) async {
        if isRefreshing {
            // 合并高优刷新请求，防止切节点/改配置/网络变化触发的刷新被静默丢弃
            pendingRefresh = true
            if fullNetworkDiag { pendingFullDiag = true }
            return
        }
        isRefreshing = true

        await performRefreshCycle(reason: reason, fullNetworkDiag: fullNetworkDiag)

        isRefreshing = false
        recomputeStatusBarIndicator()
        publishWidgetSnapshot()

        if pendingRefresh {
            let nextFull = pendingFullDiag
            pendingRefresh = false
            pendingFullDiag = false
            await refreshAll(reason: "合并补刷", fullNetworkDiag: nextFull)
        }
    }

    private func performRefreshCycle(reason: String, fullNetworkDiag: Bool) async {
        let needsFullDiag = fullNetworkDiag
            || diagnostics.allLocations.isEmpty
            || Date().timeIntervalSince(lastFullDiagAt) >= 60

        var diag = self.diagnostics
        if needsFullDiag {
            diag = await networkMonitor.collectDiagnostics(expectedSoftRouterHost: manualExpectedHost(for: activeProfile))
            self.diagnostics = diag
            self.lastFullDiagAt = Date()
        } else {
            let quickDNS = await networkMonitor.quickCheckGlobalDNS()
            if quickDNS != diag.globalDNSServers {
                diag = await networkMonitor.collectDiagnostics(expectedSoftRouterHost: manualExpectedHost(for: activeProfile))
                self.diagnostics = diag
                self.lastFullDiagAt = Date()
            }
        }

        // 同步系统全部网络位置到 config.profiles
        var changed = false
        for loc in diag.allLocations where config.profiles[loc] == nil {
            config.profiles[loc] = LocationProfile(locationName: loc)
            changed = true
        }
        if !diag.currentLocation.isEmpty && diag.currentLocation != "未知" && config.profiles[diag.currentLocation] == nil {
            config.profiles[diag.currentLocation] = LocationProfile(locationName: diag.currentLocation)
            changed = true
        }
        if changed {
            saveConfig()
        }

        if diag.hasDNSMissing && !previousDNSMissing {
            sendDNSAlertNotification(issues: diag.issues)
        }
        previousDNSMissing = diag.hasDNSMissing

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

        let secret = SecretStore.loadSecret(for: profile.locationName)
        let preferredURL = resolveAPIBaseURL(for: profile, diag: diag) ?? candidates[0]
        let probe = await probeFirstWorkingAPI(candidates: candidates, preferred: preferredURL, secret: secret)
        self.resolvedAPIURL = probe.url

        guard let ver = probe.version else {
            self.kernelVersion = nil
            self.lastError = probe.error?.localizedDescription ?? "无法连接软路由"
            self.overallStatus = .offline
            self.lastUpdated = Date()
            return
        }

        do {
            async let modeTask = client.fetchMode(baseURL: probe.url, secret: secret)
            async let proxiesTask = client.fetchProxies(baseURL: probe.url, secret: secret)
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
                let res = ProxyLogic.resolveLeaf(for: groupName, proxies: proxiesResult.proxies)
                resolvedMap[groupName] = res
                targetsToTest.append(res.testableTarget)
            }

            let delays = await client.testDelays(
                nodeNames: targetsToTest,
                baseURL: probe.url,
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

                // 区分“实时测速超时（返回 nil，绝不回退过期 lastDelay）”与“特殊/未测速节点”
                let delayVal: Int?
                if ProxyLogic.isSpecialNode(res.testableTarget) {
                    delayVal = nil
                } else if let testedResult = delays[res.testableTarget] {
                    delayVal = testedResult
                } else {
                    delayVal = proxiesResult.proxies[res.testableTarget]?.lastDelay
                }

                let status = ProxyLogic.evaluateHealth(for: res.leaf, delayMs: delayVal)
                if status != .direct {
                    anyProxyTested = true
                    if status == .error {
                        worstStatus = .error
                    } else if status == .slow && worstStatus == .healthy {
                        worstStatus = .slow
                    }
                }
                let sortedCandidates = ProxyLogic.sortCandidates(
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

            if let exp = expandedGroupName,
               let expGroup = items.first(where: { $0.groupName == exp }) {
                self.candidateDelays[expGroup.selectedChild] = expGroup.delayMs
            }

            // 直连模式下不发海外出口探针；仅在规则/全局模式下按 5 分钟周期或缺失纯净度时触发探测
            if config.enableIPPurityCheck && mode != "direct" {
                let hasMissingPurity = items.contains { g in
                    guard !ProxyLogic.isSpecialNode(g.resolvedLeaf), g.resolvedLeaf != "--" else { return false }
                    let isTestable = IPPurityChecker.isDefaultLikeGroup(g.groupName) || !IPPurityChecker.traceURLs(for: g.groupName).isEmpty
                    return isTestable && leafPurityMap[g.resolvedLeaf] == nil
                }
                let elapsed = Date().timeIntervalSince(lastPurityCheckAt)
                if (hasMissingPurity && elapsed >= 25) || elapsed >= 300 {
                    Task { await refreshIPPurity(force: false) }
                }
            }
        } catch {
            self.kernelVersion = nil
            self.lastError = error.localizedDescription
            self.overallStatus = .offline
            self.lastUpdated = Date()
        }
    }

    // MARK: - 推送快照到原生 WidgetKit 小组件（差分去重 + 后台写盘）

    func publishWidgetSnapshot(force: Bool = false) {
        let widgetGroups: [WidgetRuleItem] = displayedGroups.map { g in
            // 选取最多 3 个高频候选（与大号小组件 3 按钮严格对齐，确保当前选中项一定在内）
            var quick = Array(g.candidates.prefix(3))
            if !quick.contains(g.selectedChild), !g.selectedChild.isEmpty, g.selectedChild != "--" {
                if quick.count >= 3 { quick.removeLast() }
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
            diagSeverityRaw: diagnostics.severity.rawValue,
            hasDNSMissing: diagnostics.hasDNSMissing,
            issues: diagnostics.issues,
            groups: widgetGroups,
            actionToken: widgetActionToken
        )

        if !force,
           let prev = lastPublishedSnapshot,
           snapshot.isSubstantiallyEqual(to: prev),
           snapshot.updatedAt.timeIntervalSince(prev.updatedAt) < 60 {
            return
        }

        lastPublishedSnapshot = snapshot
        snapshotWriteQueue.async {
            if SharedSnapshotStore.save(snapshot) {
                WidgetCenter.shared.reloadAllTimelines()
            }
        }
    }

    func purityInfo(for group: RuleGroupDisplay) -> IPPurityInfo? {
        guard config.enableIPPurityCheck, currentMode != "direct" else { return nil }
        if ProxyLogic.isSpecialNode(group.resolvedLeaf) {
            return nil
        }
        return leafPurityMap[group.resolvedLeaf]
    }

    func refreshIPPurity(force: Bool = false) async {
        guard config.enableIPPurityCheck || force else { return }
        guard currentMode != "direct" else { return }
        if isProbingPurity { return }
        if !force && Date().timeIntervalSince(lastPurityCheckAt) < 25 { return }

        isProbingPurity = true
        // 无论本次探测是否成功，均先记录冷却时间戳，避免离线/故障时每 10 秒重复发外网请求风暴
        lastPurityCheckAt = Date()
        defer { isProbingPurity = false }

        var updated: [String: IPPurityInfo] = force ? [:] : leafPurityMap
        let groupsSnapshot = displayedGroups
        let proxiesSnapshot = allProxies
        let orderedSnapshot = orderedGroups
        let now = Date()

        // 1. 从全部策略组中精准定位默认出口组（绝不盲猜回退 groupsSnapshot.first）
        let defaultGroupName = groupsSnapshot.first(where: { IPPurityChecker.isDefaultLikeGroup($0.groupName) })?.groupName
            ?? orderedSnapshot.first(where: { IPPurityChecker.isDefaultLikeGroup($0) })
        let defaultLeaf: String? = defaultGroupName.flatMap { name in
            let leaf = ProxyLogic.resolveLeaf(for: name, proxies: proxiesSnapshot).leaf
            return (!ProxyLogic.isSpecialNode(leaf) && leaf != "--") ? leaf : nil
        }

        // 2. 并发探测默认出口 + 带有专属分流探针的策略组（基于 checkedAt 300s TTL 正常周期复测）
        let checker = self.purityChecker
        var groupTargets: [(groupName: String, leaf: String)] = []
        var seenLeaves = Set<String>()
        if let defLeaf = defaultLeaf {
            seenLeaves.insert(defLeaf)
        }
        for group in groupsSnapshot {
            let leaf = group.resolvedLeaf
            guard !ProxyLogic.isSpecialNode(leaf), leaf != "--" else { continue }
            guard !IPPurityChecker.traceURLs(for: group.groupName).isEmpty else { continue }
            guard !seenLeaves.contains(leaf) else { continue }
            let isFresh = !force && (updated[leaf].map { now.timeIntervalSince($0.checkedAt) < 300 } ?? false)
            if !isFresh {
                seenLeaves.insert(leaf)
                groupTargets.append((group.groupName, leaf))
            }
        }

        let needDefaultProbe: Bool = {
            guard let defLeaf = defaultLeaf else { return false }
            if force { return true }
            return updated[defLeaf].map { now.timeIntervalSince($0.checkedAt) >= 300 } ?? true
        }()

        let results = await withTaskGroup(of: (String, IPPurityInfo?).self) { group in
            if needDefaultProbe, let defLeaf = defaultLeaf {
                group.addTask {
                    let info = await checker.probeDefault(forceRefreshCache: force)
                    return (defLeaf, info)
                }
            }
            for target in groupTargets {
                group.addTask {
                    let info = await checker.probeForGroup(target.groupName, forceRefreshCache: force)
                    return (target.leaf, info)
                }
            }
            var collected: [(String, IPPurityInfo)] = []
            for await (leaf, info) in group {
                if let info {
                    collected.append((leaf, info))
                }
            }
            return collected
        }

        for (leaf, info) in results {
            updated[leaf] = info
        }

        // 清理已不在当前节点集中的历史键，防止内存无限增长
        let activeLeaves = Set(groupsSnapshot.map(\.resolvedLeaf))
            .union(defaultLeaf.map { [$0] } ?? [])
            .union(proxiesSnapshot.keys)
        updated = updated.filter { activeLeaves.contains($0.key) }

        self.leafPurityMap = updated
        if !results.isEmpty || force {
            publishWidgetSnapshot(force: true)
        }
    }

    // MARK: - 展开切换与候选测速

    func toggleExpand(groupName: String) {
        if expandedGroupName == groupName {
            expandedGroupName = nil
            return
        }
        expandedGroupName = groupName
        if let groupInfo = allProxies[groupName] {
            var cached: [String: Int?] = [:]
            for c in groupInfo.all.prefix(40) {
                if let info = allProxies[c], info.isGroup {
                    let target = ProxyLogic.resolveLeaf(for: c, proxies: allProxies).testableTarget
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
        let secret = SecretStore.loadSecret(for: profile.locationName)

        isTestingCandidates = true
        defer { isTestingCandidates = false }

        let sortedAll = ProxyLogic.sortCandidates(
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
                let target = ProxyLogic.resolveLeaf(for: c, proxies: allProxies).testableTarget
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

        if let gIdx = displayedGroups.firstIndex(where: { $0.groupName == groupName }) {
            let selected = displayedGroups[gIdx].selectedChild
            if let freshDelay = mapped[selected] {
                displayedGroups[gIdx].delayMs = freshDelay
                displayedGroups[gIdx].status = ProxyLogic.evaluateHealth(for: displayedGroups[gIdx].resolvedLeaf, delayMs: freshDelay)
                recomputeStatusBarIndicator()
                publishWidgetSnapshot(force: true)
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

        displayedGroups[gIdx].candidates = list

        var p = activeProfile
        p.customCandidateOrders[groupName] = list
        config.profiles[p.locationName] = p
        saveConfig()
        publishWidgetSnapshot(force: true)
    }

    func resetCandidateOrder(for groupName: String) {
        var p = activeProfile
        p.customCandidateOrders.removeValue(forKey: groupName)
        config.profiles[p.locationName] = p
        saveConfig()

        if let gIdx = displayedGroups.firstIndex(where: { $0.groupName == groupName }),
           let groupInfo = allProxies[groupName] {
            displayedGroups[gIdx].candidates = ProxyLogic.sortCandidates(
                groupInfo.all,
                proxies: allProxies,
                priorityKeywords: config.priorityKeywords,
                regionOrder: config.regionOrder,
                customOrder: []
            )
            publishWidgetSnapshot(force: true)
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
            if let host = client.extractHost(from: cleanBase) {
                return URL(string: "http://\(host)\(target)")
            }
        }
        let suffix = target.hasPrefix("/") ? target : "/\(target)"
        return URL(string: "\(cleanBase)\(suffix)")
    }

    func openDashboardInBrowser() {
        guard let url = resolvedDashboardURL else {
            showBanner("未检测到软路由地址，无法打开后台")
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
        let secret = SecretStore.loadSecret(for: profile.locationName)
        actionTask?.cancel()
        isSwitchingMode = true
        actionTask = Task {
            do {
                try await client.setMode(mode, baseURL: baseURL, secret: secret)
                guard !Task.isCancelled else { return }
                self.currentMode = mode
                self.isSwitchingMode = false
                await self.refreshAll(reason: "切换运行模式", fullNetworkDiag: false)
            } catch {
                guard !Task.isCancelled else { return }
                self.isSwitchingMode = false
                self.showBanner("切换模式失败：\(error.localizedDescription)")
            }
        }
    }

    func selectNode(_ nodeName: String, in groupName: String) {
        let profile = activeProfile
        guard profile.enabled, let baseURL = resolvedAPIURL ?? resolveAPIBaseURL(for: profile, diag: diagnostics), !baseURL.isEmpty else {
            return
        }
        let secret = SecretStore.loadSecret(for: profile.locationName)

        actionTask?.cancel()
        switchingGroupName = groupName
        actionTask = Task {
            do {
                try await client.selectProxy(
                    groupName: groupName,
                    nodeName: nodeName,
                    baseURL: baseURL,
                    secret: secret
                )
                guard !Task.isCancelled else { return }
                self.expandedGroupName = nil
                self.switchingGroupName = nil
                await self.refreshAll(reason: "切换节点")
                if self.config.enableIPPurityCheck && self.currentMode != "direct" {
                    Task {
                        try? await Task.sleep(nanoseconds: 1_200_000_000)
                        await self.refreshIPPurity(force: true)
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                self.switchingGroupName = nil
                self.showBanner("切换失败：\(error.localizedDescription)")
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
