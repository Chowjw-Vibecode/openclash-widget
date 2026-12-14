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

    private struct ControllerBindingIdentity: Equatable, Sendable {
        let location: String
        let target: BoundControllerTarget
    }

    let client = OpenClashClient()
    let networkMonitor = SystemNetworkMonitor()
    let purityChecker = IPPurityChecker()
    private var tokenTracker = ControllerTokenTracker<ControllerBindingIdentity>()
    /// 与当前已绑定控制器身份严格关联的小组件操作令牌，任何跨控制器切换、断线解绑或配置变更均立即轮换
    var widgetActionToken: String { tokenTracker.currentToken }

    private let snapshotWriteQueue = DispatchQueue(label: "io.github.openclashwidget.snapshot-io", qos: .utility)
    private var pollTask: Task<Void, Never>?
    private var actionTask: Task<Void, Never>?
    private var currentActionID: UUID? = nil
    private var bannerClearTask: Task<Void, Never>?
    private var previousDNSMissing: Bool = false
    private var lastFullDiagAt: Date = .distantPast
    private var lastPurityCheckAt: Date = .distantPast
    private var lastPublishedSnapshot: WidgetSnapshot? = nil
    private var pendingRefresh: Bool = false
    private var pendingFullDiag: Bool = false
    private(set) var configGeneration: UInt64 = 0
    private var refreshTracker = RefreshGenerationTracker()
    var completedRefreshGeneration: UInt64 { refreshTracker.completedCycleGen }
    private var refreshCompletionWaiters: [CheckedContinuation<Void, Never>] = []

    /// 当前已验证绑定的控制器归属位置、凭据令牌与状态代次，防止切档案或免认证时把密钥/指令错发给其他控制器
    private(set) var boundAPILocation: String? = nil
    private var boundTarget: BoundControllerTarget? = nil
    private var stateGeneration: UInt64 = 0
    private var authGeneration: UInt64 = 0
    private var modeAndProxyMutationGeneration: UInt64 = 0
    private var verifiedControllerByLocation: [String: String] = [:]
    private var pendingAuthControllerByLocation: [String: String] = [:]
    private var delayedPurityTask: Task<Void, Never>? = nil
    private var purityProbeTask: Task<Void, Never>? = nil
    private var purityProbeTaskID: UInt64 = 0
    private var refreshProbeTask: Task<(url: String, target: BoundControllerTarget?, version: String?, error: Error?), Never>? = nil
    private var refreshDataTask: Task<DataFetchCycleOutcome, Never>? = nil
    private var candidateTestTask: Task<Void, Never>? = nil
    private var candidateTestGeneration: UInt64 = 0
    /// 切直连隐私外联冻结状态机：在途及超时/同址断线后重新读回真实模式前全程阻断外联，拒绝超时前已启动的旧轮询或断线解绑提前解冻
    private var directFreezeGate = DirectModePurityFreezeGate()
    /// 用户在配置文件受保护（暂不可写）期间显式关闭 IP 纯净度外联的会话级覆盖标记：
    /// 配置恢复可读后绝不擅自回启探测，必须自动将关闭意图落盘后才解除该覆盖，除非用户再次显式开启。
    private var sessionPurityDisabledOverride: Bool = false
    /// 自动轮询与手动候选测速共用的单调递增延迟采样仲裁器，防止旧请求晚回覆盖较新测速结果
    private var delayTracker = MonotonicDelayTracker()
    private var lastDelayTrackerTestURL: String = ""

    private enum DataFetchCycleOutcome {
        case committed
        case failedSettled
        case abortedByExternalChange
    }

    var isPurityBlockedByMode: Bool {
        directFreezeGate.isBlocked(currentMode: currentMode)
    }

    /// 仅在开关开启、未被会话禁用覆盖、未被直连/切直连冻结、且当前已绑定在线控制器时才允许发起第三方 IP 纯净度外联
    var canRunPurityProbe: Bool {
        config.enableIPPurityCheck
            && !sessionPurityDisabledOverride
            && !isPurityBlockedByMode
            && boundTarget != nil
            && overallStatus != .offline
            && overallStatus != .standby
    }

    init() {
        switch ConfigStore.shared.loadOutcome() {
        case .loaded(let cfg):
            self.config = cfg
        case .corruptedBackedUp(let cfg, let backupName):
            self.config = cfg
            self.statusBanner = "原配置解析失败，已备份至 \(backupName) 并恢复安全默认配置（已默认暂停 IP 纯净度外联）"
        case .readFailed(let msg), .corruptedBackupFailed(let msg):
            self.config = ConfigStore.makePrivacySafeFallbackConfig()
            self.statusBanner = msg
        }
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
        cancelInFlightActions()
        refreshProbeTask?.cancel()
        refreshDataTask?.cancel()
        cancelCandidateTesting()
        delayedPurityTask?.cancel()
        purityProbeTask?.cancel()
        bannerClearTask?.cancel()
        networkMonitor.stop()
    }

    /// 统一收口所有配置恢复与合并落盘后的内存同步、纯净度开关同步、控制器身份核对与令牌轮换：
    /// 任何保护态恢复（包括修改刷新间隔/开关触发的合并保存）只要改变了当前活动控制器或使当前已绑定目标失配，立即解绑并轮换小组件令牌。
    func applyCommittedOrRecoveredConfig(
        _ newConfig: AppConfig,
        scheduleRefreshIfControllerChanged: Bool = true
    ) {
        let oldLoc = activeLocationName
        let oldProfile = activeProfile
        var effectiveConfig = newConfig
        if sessionPurityDisabledOverride {
            effectiveConfig.enableIPPurityCheck = false
            if !ConfigStore.shared.autoSaveBlocked,
               let persisted = ConfigStore.shared.saveMergedIfProtected({ $0.enableIPPurityCheck = false }, fallbackConfig: effectiveConfig) {
                effectiveConfig = persisted
                effectiveConfig.enableIPPurityCheck = false
                sessionPurityDisabledOverride = false
            }
        }
        self.config = effectiveConfig

        if !effectiveConfig.enableIPPurityCheck {
            delayedPurityTask?.cancel()
            delayedPurityTask = nil
            purityProbeTask?.cancel()
            leafPurityMap = [:]
            publishWidgetSnapshot(force: true)
        }

        let newLoc = activeLocationName
        let newProfile = activeProfile
        let profileEndpointChanged = (newLoc != oldLoc)
            || (newProfile.enabled != oldProfile.enabled)
            || (newProfile.autoDiscoverAPI != oldProfile.autoDiscoverAPI)
            || (newProfile.apiPort != oldProfile.apiPort)
            || (newProfile.apiBaseURL != oldProfile.apiBaseURL)
            || (newProfile.authorizedAPIURL != oldProfile.authorizedAPIURL)
            || (newProfile.secretKey != oldProfile.secretKey)

        let boundTargetMismatched: Bool = {
            guard let bt = boundTarget else { return false }
            if !newProfile.enabled || boundAPILocation != newLoc {
                return true
            }
            if !newProfile.autoDiscoverAPI {
                return OpenClashClient.normalizeControllerURL(newProfile.apiBaseURL) != bt.baseURL
            }
            if !OpenClashClient.matchesPort(bt.baseURL, expectedPort: newProfile.apiPort) {
                return true
            }
            let validAuth = effectiveAutoAuthorizedURL(for: newProfile)
            if !validAuth.isEmpty && validAuth != bt.baseURL {
                return true
            }
            if bt.requiresAuth && !isEndpointAuthorized(bt.baseURL, for: newProfile) {
                return true
            }
            return false
        }()

        if profileEndpointChanged || boundTargetMismatched {
            verifiedControllerByLocation.removeAll()
            pendingAuthControllerByLocation.removeAll()
            invalidateControllerBinding()
            publishWidgetSnapshot(force: true)
            if scheduleRefreshIfControllerChanged {
                configGeneration &+= 1
                Task {
                    await self.refreshAll(reason: "配置恢复重绑")
                }
            }
        }
    }

    /// 若用户曾在配置文件不可写期间关闭 IP 纯净度探测，在配置恢复可读且解锁后独立重试将该禁用意图持久化至磁盘，直至成功落盘或用户显式重新开启
    @discardableResult
    func flushPendingSessionPurityDisableIfNeeded(scheduleRefreshIfControllerChanged: Bool = true) -> Bool {
        guard sessionPurityDisabledOverride else { return true }
        guard !ConfigStore.shared.autoSaveBlocked else { return false }
        var next = config
        next.enableIPPurityCheck = false
        if let persisted = ConfigStore.shared.saveMergedIfProtected({ $0.enableIPPurityCheck = false }, fallbackConfig: next) {
            sessionPurityDisabledOverride = false
            var synced = persisted
            synced.enableIPPurityCheck = false
            applyCommittedOrRecoveredConfig(
                synced,
                scheduleRefreshIfControllerChanged: scheduleRefreshIfControllerChanged
            )
            return true
        }
        return false
    }

    @discardableResult
    func tryRecoverProtectedConfig(scheduleRefreshIfControllerChanged: Bool = true) -> Bool {
        if !ConfigStore.shared.autoSaveBlocked {
            _ = flushPendingSessionPurityDisableIfNeeded(
                scheduleRefreshIfControllerChanged: scheduleRefreshIfControllerChanged
            )
            return true
        }
        if let recovered = ConfigStore.shared.tryRecoverIfProtected() {
            applyCommittedOrRecoveredConfig(
                recovered,
                scheduleRefreshIfControllerChanged: scheduleRefreshIfControllerChanged
            )
            _ = flushPendingSessionPurityDisableIfNeeded(
                scheduleRefreshIfControllerChanged: scheduleRefreshIfControllerChanged
            )
            return true
        }
        return false
    }

    @discardableResult
    func commitConfigMutation(_ mutate: (inout AppConfig) -> Void) -> Bool {
        guard let committed = ConfigStore.shared.saveMergedIfProtected(mutate, fallbackConfig: config) else {
            if ConfigStore.shared.autoSaveBlocked {
                showBanner("原配置文件受保护且暂不可读，已阻止覆盖以保护原配置", autoClearAfter: 5.0)
            }
            return false
        }
        applyCommittedOrRecoveredConfig(committed, scheduleRefreshIfControllerChanged: true)
        return true
    }

    func setRefreshInterval(_ seconds: Int) {
        let clamped = min(3600, max(5, seconds))
        if commitConfigMutation({ $0.refreshIntervalSeconds = clamped }) {
            restartPollingLoop()
        }
    }

    func setIPPurityCheckEnabled(_ enabled: Bool) {
        if !enabled {
            // 关闭时立即置位会话禁用覆盖、取消当前会话全部外联探测并清缓存；若配置受保护暂未落盘，后续配置恢复时仍保持禁用并补落盘
            sessionPurityDisabledOverride = true
            config.enableIPPurityCheck = false
            delayedPurityTask?.cancel()
            delayedPurityTask = nil
            purityProbeTask?.cancel()
            leafPurityMap = [:]
            publishWidgetSnapshot(force: true)
            if let committed = ConfigStore.shared.saveMergedIfProtected({ $0.enableIPPurityCheck = false }, fallbackConfig: config) {
                sessionPurityDisabledOverride = false
                applyCommittedOrRecoveredConfig(committed, scheduleRefreshIfControllerChanged: true)
            } else {
                showBanner("已暂停本次会话的 IP 纯净度探测，但原配置文件受保护暂未落盘", autoClearAfter: 5.0)
            }
            return
        }
        var next = config
        next.enableIPPurityCheck = true
        guard let committed = ConfigStore.shared.saveMergedIfProtected({ $0.enableIPPurityCheck = true }, fallbackConfig: next) else {
            showBanner("原配置文件受保护且暂不可读，已阻止覆盖以保护原配置", autoClearAfter: 5.0)
            return
        }
        sessionPurityDisabledOverride = false
        applyCommittedOrRecoveredConfig(committed, scheduleRefreshIfControllerChanged: true)
        triggerIPPurityRefresh(force: true)
    }

    func triggerIPPurityRefresh(force: Bool = false) {
        guard canRunPurityProbe else { return }
        let reqMutationGen = modeAndProxyMutationGeneration
        if force {
            let previousTask = purityProbeTask
            previousTask?.cancel()
            purityProbeTaskID &+= 1
            let taskID = purityProbeTaskID
            purityProbeTask = Task { [weak self] in
                defer {
                    if let self, self.purityProbeTaskID == taskID {
                        self.purityProbeTask = nil
                    }
                }
                await previousTask?.value
                guard !Task.isCancelled,
                      let self,
                      self.canRunPurityProbe,
                      self.modeAndProxyMutationGeneration == reqMutationGen else { return }
                await self.refreshIPPurity(force: true)
            }
            return
        }
        if isProbingPurity { return }
        let previousTask = purityProbeTask
        purityProbeTaskID &+= 1
        let taskID = purityProbeTaskID
        purityProbeTask = Task { [weak self] in
            defer {
                if let self, self.purityProbeTaskID == taskID {
                    self.purityProbeTask = nil
                }
            }
            await previousTask?.value
            guard !Task.isCancelled,
                  let self,
                  self.canRunPurityProbe,
                  self.modeAndProxyMutationGeneration == reqMutationGen else { return }
            await self.refreshIPPurity(force: false)
        }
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

    func isValidWidgetSelectToken(_ token: String) -> Bool {
        guard let loc = boundAPILocation, let target = boundTarget else { return false }
        return tokenTracker.accepts(
            token: token,
            expectedTargetID: ControllerBindingIdentity(location: loc, target: target)
        )
    }

    private func cancelInFlightActions() {
        actionTask?.cancel()
        actionTask = nil
        currentActionID = nil
        isSwitchingMode = false
        switchingGroupName = nil
    }

    private func cancelCandidateTesting() {
        candidateTestTask?.cancel()
        candidateTestTask = nil
        candidateTestGeneration &+= 1
        isTestingCandidates = false
    }

    /// 断线、停用或同位置目标切换过渡期立即解绑当前控制器、取消在途读取/批量测速/纯净度探测、清空候选测速缓存并轮换小组件令牌
    private func detachCurrentControllerBinding() {
        authGeneration &+= 1
        cancelInFlightActions()
        refreshProbeTask?.cancel()
        refreshProbeTask = nil
        refreshDataTask?.cancel()
        refreshDataTask = nil
        cancelCandidateTesting()
        delayedPurityTask?.cancel()
        delayedPurityTask = nil
        purityProbeTask?.cancel()
        // 同址瞬时断线解绑绝不清除未确认的切直连外联冻结；仅切换位置或更换控制器地址时才在 invalidateControllerBinding() 中重置
        delayTracker.reset()
        lastDelayTrackerTestURL = ""
        _ = tokenTracker.unbind()
        boundAPILocation = nil
        boundTarget = nil
        expandedGroupName = nil
        candidateDelays = [:]
        leafPurityMap = [:]
        lastPurityCheckAt = .distantPast
    }

    /// 测速、模式切换或节点切换在运行期收到 401/403/未授权端点拒绝时，统一解绑控制器、清缓存、停探测并发布离线快照
    private func handleControllerAuthRejection(_ error: Error, target: BoundControllerTarget) {
        let loc = boundAPILocation ?? activeLocationName
        verifiedControllerByLocation.removeValue(forKey: loc)
        detachCurrentControllerBinding()
        resolvedAPIURL = target.baseURL
        kernelVersion = nil
        displayedGroups = []
        allProxies = [:]
        orderedGroups = []
        lastError = error.localizedDescription
        overallStatus = .offline
        lastUpdated = Date()
        recomputeStatusBarIndicator()
        publishWidgetSnapshot(force: true)
    }

    /// 切换位置或修改控制器地址时立即使旧控制器绑定、在途发现/写操作、旧小组件令牌与展示缓存全部失效
    private func invalidateControllerBinding() {
        stateGeneration &+= 1
        directFreezeGate.resetOnEndpointChange()
        detachCurrentControllerBinding()
        resolvedAPIURL = nil
        kernelVersion = nil
        displayedGroups = []
        allProxies = [:]
        orderedGroups = []
    }

    private func purityRouteBucket(for groupName: String) -> String {
        let traces = IPPurityChecker.traceURLs(for: groupName)
        if !traces.isEmpty {
            return traces.joined(separator: ",")
        }
        return IPPurityChecker.isDefaultLikeGroup(groupName) ? "DEFAULT" : "NONE"
    }

    private func purityCacheKey(baseURL: String?, groupName: String, leaf: String) -> String {
        "\(baseURL ?? "")|\(purityRouteBucket(for: groupName))|\(leaf)"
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

    private func effectiveAutoAuthorizedURL(for profile: LocationProfile) -> String {
        guard profile.autoDiscoverAPI else { return "" }
        let norm = OpenClashClient.normalizeControllerURL(profile.authorizedAPIURL)
        guard !norm.isEmpty, OpenClashClient.matchesPort(norm, expectedPort: profile.apiPort) else {
            return ""
        }
        return norm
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
        let boundAuth = effectiveAutoAuthorizedURL(for: profile)
        if !boundAuth.isEmpty {
            urls.removeAll { OpenClashClient.normalizeControllerURL($0) == boundAuth }
            urls.insert(boundAuth, at: 0)
        }
        if !manual.isEmpty && OpenClashClient.matchesPort(manual, expectedPort: profile.apiPort) {
            let normManual = OpenClashClient.normalizeControllerURL(manual)
            if !urls.contains(where: { OpenClashClient.normalizeControllerURL($0) == normManual }) {
                urls.append(normManual)
            }
        }
        return urls
    }

    func resolveAPIBaseURL(for profile: LocationProfile, diag: NetworkDiagnostics) -> String? {
        let candidates = resolveAPICandidates(for: profile, diag: diag)
        if let verified = verifiedControllerByLocation[profile.locationName], candidates.contains(verified) {
            return verified
        }
        if boundAPILocation == profile.locationName, let current = resolvedAPIURL, candidates.contains(current) {
            return current
        }
        if let pendingAuth = pendingAuthControllerByLocation[profile.locationName], candidates.contains(pendingAuth) {
            return pendingAuth
        }
        return candidates.first
    }

    func isEndpointAuthorized(_ url: String, for profile: LocationProfile) -> Bool {
        let norm = OpenClashClient.normalizeControllerURL(url)
        guard !norm.isEmpty else { return false }
        if !profile.autoDiscoverAPI {
            return OpenClashClient.normalizeControllerURL(profile.apiBaseURL) == norm
        }
        // 自动发现模式下仅接受显式绑定且端口与当前 apiPort 一致的 authorizedAPIURL
        let validAuth = effectiveAutoAuthorizedURL(for: profile)
        return !validAuth.isEmpty && validAuth == norm
    }

    static func profileBindingSignature(for p: LocationProfile) -> String {
        ControllerBinding.signature(location: p.locationName, enabled: p.enabled, automatic: p.autoDiscoverAPI,
                                    port: p.apiPort, base: p.apiBaseURL, authorized: p.authorizedAPIURL,
                                    secretKey: p.secretKey)
    }

    /// 测试按表单加载时的档案复核，后台请求还必须属于磁盘当前活动位置。
    func verifyControllerBinding(location: String, signature: String, requireActive: Bool, preparingLocations: Bool = false) -> Bool {
        let allowUnsavedDefault = config.profiles[location] == nil && (preparingLocations || !requireActive)
        let result = ConfigStore.shared.verifyDiskBinding(
            expected: signature,
            allowMissingAsDefault: allowUnsavedDefault
        ) { disk in
            let active = disk.followSystemLocation ? diagnostics.currentLocation
                : (disk.manualLocationName ?? diagnostics.currentLocation)
            guard !requireActive || active == location else { return nil }
            guard let stored = disk.profiles[location] else {
                // 允许首启/未保存新位置（内存与磁盘均无已存档案）按默认未授权档案比对；若内存曾有档案而磁盘已删则判定变更
                return allowUnsavedDefault
                    ? Self.profileBindingSignature(for: LocationProfile(locationName: location)) : nil
            }
            guard stored.locationName == location else { return nil }
            return Self.profileBindingSignature(for: stored)
        }
        switch result {
        case .matched:
            return Self.profileBindingSignature(for: profile(for: location)) == signature
        case .changed(let latest):
            applyCommittedOrRecoveredConfig(latest, scheduleRefreshIfControllerChanged: true)
        case .unavailable:
            verifiedControllerByLocation.removeAll()
            pendingAuthControllerByLocation.removeAll()
            detachCurrentControllerBinding()
            resolvedAPIURL = nil
            kernelVersion = nil
            displayedGroups = []
            allProxies = [:]
            orderedGroups = []
            overallStatus = .offline
            lastError = "无法核验磁盘授权，已断开连接，请重新加载配置"
            recomputeStatusBarIndicator()
            publishWidgetSnapshot(force: true)
        }
        return false
    }

    /// 彻底杜绝多实例旧内存回写冲掉其他位置的最新密钥键；未编辑 Secret 时同时校验同位置控制器身份与密钥引用未被外部篡改。
    @discardableResult
    func updateProfile(
        _ profile: LocationProfile,
        secret: String? = nil,
        priorityKeywords: [String]? = nil,
        regionOrder: [String]? = nil,
        expectedLoadedControllerSignature: String? = nil
    ) -> String? {
        let oldProfile = config.profiles[profile.locationName]
        let oldSecret: String? = secret != nil
            ? (oldProfile.map { SecretStore.loadSecret(for: $0) } ?? SecretStore.loadSecret(for: profile.locationName))
            : nil
        let secretChanged = (secret != nil && secret != oldSecret)
        let endpointChanged = oldProfile == nil
            || oldProfile?.enabled != profile.enabled
            || oldProfile?.autoDiscoverAPI != profile.autoDiscoverAPI
            || oldProfile?.apiPort != profile.apiPort
            || oldProfile?.apiBaseURL != profile.apiBaseURL
            || oldProfile?.authorizedAPIURL != profile.authorizedAPIURL

        if profile.locationName == activeLocationName && (endpointChanged || secretChanged) {
            verifiedControllerByLocation.removeValue(forKey: profile.locationName)
            invalidateControllerBinding()
        }

        // 保持 fallbackConfig 为修改前内存配置，避免首次无 config.json 落盘时把本次草稿误当成磁盘已有配置触发假冲突
        let fallbackConfig = config

        let txResult = ConfigStore.shared.commitProfileSecretTransaction(
            secretsURL: SecretStore.secretsURL,
            fallbackConfig: fallbackConfig,
            locationName: profile.locationName,
            explicitSecret: secret,
            validateBeforeMutation: { liveCfg in
                guard let expectedSig = expectedLoadedControllerSignature else { return nil }
                let liveProfile = liveCfg.profiles[profile.locationName] ?? LocationProfile(locationName: profile.locationName)
                let liveSig = Self.profileBindingSignature(for: liveProfile)
                if liveSig != expectedSig {
                    return "STALE_PROFILE_CONFLICT"
                }
                return nil
            },
            applyProfileMutation: { liveCfg, resolvedSecretKey in
                var mergedProfile = profile
                mergedProfile.secretKey = resolvedSecretKey
                if let existingOnDisk = liveCfg.profiles[profile.locationName],
                   mergedProfile.customCandidateOrders.isEmpty && !existingOnDisk.customCandidateOrders.isEmpty {
                    mergedProfile.customCandidateOrders = existingOnDisk.customCandidateOrders
                }
                liveCfg.profiles[profile.locationName] = mergedProfile
                if let priorityKeywords { liveCfg.priorityKeywords = priorityKeywords }
                if let regionOrder { liveCfg.regionOrder = regionOrder }
            }
        )

        let committedConfig: AppConfig
        switch txResult {
        case .failure(let err):
            return ConfigStore.shared.autoSaveBlocked
                ? "原配置文件受保护且暂不可读，已阻止覆盖以保护原配置"
                : err.localizedDescription
        case .success(let committed):
            committedConfig = committed.committed
            if let warn = committed.cleanupWarning {
                showBanner("配置已保存，但清理旧密钥失败：\(warn)", autoClearAfter: 5.0)
            }
        }

        // 将实际落盘的完整配置同步回内存并统一执行控制器身份核对，确保保护态恢复或跨实例合并后不会遗留旧控制器绑定
        applyCommittedOrRecoveredConfig(committedConfig, scheduleRefreshIfControllerChanged: false)
        configGeneration &+= 1
        Task {
            await refreshAll(reason: "配置更新")
        }
        return nil
    }

    func setFollowSystemLocation(_ follow: Bool, manualLocation: String? = nil) {
        let oldLoc = activeLocationName
        guard commitConfigMutation({ cfg in
            cfg.followSystemLocation = follow
            if let manualLocation {
                cfg.manualLocationName = manualLocation
            }
        }) else { return }
        if activeLocationName != oldLoc {
            invalidateControllerBinding()
        }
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
                _ = commitConfigMutation { $0.followSystemLocation = true }
                invalidateControllerBinding()
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                await refreshAll(reason: "系统位置已切换")
            }
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        if ConfigStore.shared.setLaunchAtLogin(enabled) {
            launchAtLogin = enabled
        } else {
            launchAtLogin = ConfigStore.shared.isLaunchAtLoginEnabled()
            showBanner("更新开机自启设置失败，请检查 ~/Library/LaunchAgents 权限")
        }
    }

    func toggleStatusBarGroup(_ groupName: String) {
        let locName = activeProfile.locationName
        guard commitConfigMutation({ cfg in
            var p = cfg.profiles[locName] ?? LocationProfile(locationName: locName)
            if let idx = p.statusBarGroups.firstIndex(of: groupName) {
                p.statusBarGroups.remove(at: idx)
            } else {
                p.statusBarGroups.append(groupName)
            }
            cfg.profiles[locName] = p
        }) else { return }
        recomputeStatusBarIndicator()
        Task { await refreshAll(reason: "更新状态栏监控目标") }
    }

    func clearStatusBarGroups() {
        let locName = activeProfile.locationName
        guard commitConfigMutation({ cfg in
            var p = cfg.profiles[locName] ?? LocationProfile(locationName: locName)
            p.statusBarGroups = []
            cfg.profiles[locName] = p
        }) else { return }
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
                    interval = min(3600, max(5, self.config.refreshIntervalSeconds))
                }
                try? await Task.sleep(nanoseconds: UInt64(interval) * 1_000_000_000)
                if Task.isCancelled { break }
                await self.refreshAll(reason: "定时轮询", fullNetworkDiag: false)
            }
        }
    }

    /// 零密钥身份预检 + 发送前实时授权复核：
    /// 1) 免认证控制器全程绑定空凭据；
    /// 2) 需认证控制器在零密钥预检返回后、发送 Secret 之前必须在主线程复核最新配置代次、位置与端点授权，撤销后绝不外发在途旧密钥。
    private func discoverAndVerifyController(
        for profile: LocationProfile,
        candidates: [String],
        secret: String,
        expectedStateGen: UInt64,
        expectedConfigGen: UInt64,
        expectedAuthGen: UInt64
    ) async -> (url: String, target: BoundControllerTarget?, version: String?, error: Error?) {
        let expectedLocation = profile.locationName
        let expectedSecretKey = profile.secretKey
        let signature = Self.profileBindingSignature(for: profile)
        let makeLiveAuthChecker: @Sendable (String) -> (@Sendable () async -> Bool) = { [weak self] boundURL in
            return { [weak self] in
                if Task.isCancelled { return false }
                return await MainActor.run { [weak self] in
                    guard !Task.isCancelled,
                          let self,
                          self.stateGeneration == expectedStateGen,
                          self.authGeneration == expectedAuthGen,
                          self.activeLocationName == expectedLocation else {
                        return false
                    }
                    let liveProfile = self.activeProfile
                    guard liveProfile.enabled, liveProfile.secretKey == expectedSecretKey else {
                        return false
                    }
                    return self.isEndpointAuthorized(boundURL, for: liveProfile)
                        && self.verifyControllerBinding(location: expectedLocation, signature: signature, requireActive: true)
                }
            }
        }
        let authorizeSecret: @Sendable (String) async throws -> String = { [weak self] normalizedURL in
            try Task.checkCancellation()
            return try await MainActor.run { [weak self] in
                try Task.checkCancellation()
                guard let self,
                      self.stateGeneration == expectedStateGen,
                      self.configGeneration == expectedConfigGen,
                      self.authGeneration == expectedAuthGen,
                      self.activeLocationName == expectedLocation else {
                    throw CancellationError()
                }
                let liveProfile = self.activeProfile
                guard liveProfile.enabled, liveProfile.secretKey == expectedSecretKey else {
                    throw CancellationError()
                }
                guard self.isEndpointAuthorized(normalizedURL, for: liveProfile) else {
                    throw OpenClashAPIError.unauthorizedEndpoint(normalizedURL)
                }
                guard !secret.isEmpty else {
                    throw OpenClashAPIError.httpError(401, "")
                }
                return secret
            }
        }
        let forbidSecretForOpenTarget: @Sendable (String) async throws -> String = { normalizedURL in
            throw OpenClashAPIError.unauthorizedEndpoint(normalizedURL)
        }

        // 1. 手动模式：用户显式指定控制器地址，统一经 connectAuthorizedTarget 入口校验（免认证仍走空凭据）
        if !profile.autoDiscoverAPI {
            let manualURL = OpenClashClient.normalizeControllerURL(candidates[0])
            do {
                let (target, ver) = try await client.connectAuthorizedTarget(
                    baseURL: manualURL,
                    authorizeSecretBeforeSend: authorizeSecret,
                    isStillAuthorized: makeLiveAuthChecker(manualURL)
                )
                guard !Task.isCancelled, self.stateGeneration == expectedStateGen, self.authGeneration == expectedAuthGen else {
                    return (manualURL, nil, nil, CancellationError())
                }
                verifiedControllerByLocation[profile.locationName] = target.baseURL
                return (target.baseURL, target, ver, nil)
            } catch {
                return (manualURL, nil, nil, error)
            }
        }

        // 2. 自动发现模式：仅当该档案已显式绑定且端口与当前 apiPort 一致时，严格优先连接该授信端点
        let boundAuthURL = effectiveAutoAuthorizedURL(for: profile)
        if !boundAuthURL.isEmpty {
            do {
                let (target, ver) = try await client.connectAuthorizedTarget(
                    baseURL: boundAuthURL,
                    authorizeSecretBeforeSend: authorizeSecret,
                    isStillAuthorized: makeLiveAuthChecker(boundAuthURL)
                )
                guard !Task.isCancelled, self.stateGeneration == expectedStateGen, self.authGeneration == expectedAuthGen else {
                    return (boundAuthURL, nil, nil, CancellationError())
                }
                verifiedControllerByLocation[profile.locationName] = target.baseURL
                return (target.baseURL, target, ver, nil)
            } catch {
                return (boundAuthURL, nil, nil, error)
            }
        }

        // 2a. 尚未显式绑定时，按候选优先级并发执行零密钥身份预检
        var orderedCandidates = candidates.map { OpenClashClient.normalizeControllerURL($0) }
        if let prevVerified = verifiedControllerByLocation[profile.locationName],
           let idx = orderedCandidates.firstIndex(of: prevVerified) {
            orderedCandidates.remove(at: idx)
            orderedCandidates.insert(prevVerified, at: 0)
        }

        let clientRef = self.client
        let outcomes: [(index: Int, url: String, outcome: ControllerProbeOutcome)] = await withTaskGroup(
            of: (Int, String, ControllerProbeOutcome).self
        ) { group in
            for (idx, url) in orderedCandidates.enumerated() {
                group.addTask {
                    let out = await clientRef.probeControllerIdentity(baseURL: url)
                    return (idx, url, out)
                }
            }
            var list: [(Int, String, ControllerProbeOutcome)] = []
            for await item in group {
                list.append(item)
            }
            return list.sorted { $0.0 < $1.0 }
        }
        guard !Task.isCancelled, self.stateGeneration == expectedStateGen else {
            return (orderedCandidates[0], nil, nil, CancellationError())
        }

        // 2a. 若存在免认证 OpenClash 控制器，按优先级通过 connectAuthorizedTarget 签发空凭据会话
        for item in outcomes {
            if case .openNoAuth = item.outcome {
                if let (target, ver) = try? await client.connectAuthorizedTarget(
                    baseURL: item.url,
                    authorizeSecretBeforeSend: forbidSecretForOpenTarget,
                    isStillAuthorized: { false }
                ) {
                    guard !Task.isCancelled, self.stateGeneration == expectedStateGen else {
                        return (item.url, nil, nil, CancellationError())
                    }
                    verifiedControllerByLocation[profile.locationName] = target.baseURL
                    return (target.baseURL, target, ver, nil)
                }
            }
        }

        // 2b. 仅对需认证候选按优先级调用 connectAuthorizedTarget：发送前再次实时核对当前授权与配置代次
        let authCandidates = outcomes.compactMap { item -> String? in
            if case .requiresClashAuth = item.outcome { return item.url }
            return nil
        }

        if !authCandidates.isEmpty {
            guard !Task.isCancelled, self.stateGeneration == expectedStateGen else {
                return (authCandidates[0], nil, nil, CancellationError())
            }
            // 只要零密钥预检发现需认证控制器，先清理可能失效的历史免密记录并登记待授权候选
            verifiedControllerByLocation.removeValue(forKey: profile.locationName)
            pendingAuthControllerByLocation[profile.locationName] = authCandidates[0]
            var firstErr: Error? = nil
            var firstURL = authCandidates[0]
            for url in authCandidates {
                guard !Task.isCancelled, self.stateGeneration == expectedStateGen else {
                    return (url, nil, nil, CancellationError())
                }
                do {
                    let (target, ver) = try await client.connectAuthorizedTarget(
                        baseURL: url,
                        authorizeSecretBeforeSend: authorizeSecret,
                        isStillAuthorized: makeLiveAuthChecker(url)
                    )
                    guard !Task.isCancelled, self.stateGeneration == expectedStateGen, self.authGeneration == expectedAuthGen else {
                        return (url, nil, nil, CancellationError())
                    }
                    verifiedControllerByLocation[profile.locationName] = target.baseURL
                    pendingAuthControllerByLocation.removeValue(forKey: profile.locationName)
                    return (target.baseURL, target, ver, nil)
                } catch {
                    if error is CancellationError {
                        return (url, nil, nil, error)
                    }
                    if case OpenClashAPIError.unauthorizedEndpoint = error {
                        pendingAuthControllerByLocation[profile.locationName] = url
                    }
                    if firstErr == nil {
                        firstErr = error
                        firstURL = url
                    }
                }
            }
            return (firstURL, nil, nil, firstErr ?? OpenClashAPIError.httpError(401, ""))
        }

        let firstErr: Error = outcomes.compactMap { item -> Error? in
            if case .notController(let err) = item.outcome { return err }
            return nil
        }.first ?? OpenClashAPIError.unreachable("局域网内未发现 OpenClash 控制器")
        return (orderedCandidates[0], nil, nil, firstErr)
    }

    func waitForRefresh(minGeneration: UInt64, reason: String = "保存配置同步") async {
        if completedRefreshGeneration < minGeneration {
            await refreshAll(reason: reason, fullNetworkDiag: true)
        }
        while completedRefreshGeneration < minGeneration {
            if !isRefreshing && !pendingRefresh {
                await refreshAll(reason: reason, fullNetworkDiag: false)
            } else {
                await withCheckedContinuation { cont in
                    refreshCompletionWaiters.append(cont)
                }
            }
        }
    }

    func refreshAll(reason: String = "手动", fullNetworkDiag: Bool = true) async {
        if isRefreshing {
            pendingRefresh = true
            if fullNetworkDiag { pendingFullDiag = true }
            return
        }
        isRefreshing = true
        let startedConfigGen = configGeneration

        let abortedByGenChange = await performRefreshCycle(
            reason: reason,
            fullNetworkDiag: fullNetworkDiag,
            startedConfigGen: startedConfigGen
        )

        isRefreshing = false
        let needsFollowUp = refreshTracker.finishCycle(
            startedConfigGen: startedConfigGen,
            liveConfigGen: configGeneration,
            abortedByGenerationChange: abortedByGenChange
        )
        if needsFollowUp {
            pendingRefresh = true
        }
        recomputeStatusBarIndicator()
        publishWidgetSnapshot()

        let waiters = refreshCompletionWaiters
        refreshCompletionWaiters.removeAll()
        for w in waiters {
            w.resume()
        }

        if pendingRefresh {
            let nextFull = pendingFullDiag
            pendingRefresh = false
            pendingFullDiag = false
            if Task.isCancelled {
                // 已取消的轮询任务绝不在取消上下文中递归补刷，交由独立主线程任务接管待处理补刷
                Task { @MainActor [weak self] in
                    await self?.refreshAll(reason: "合并补刷", fullNetworkDiag: nextFull)
                }
            } else {
                await refreshAll(reason: "合并补刷", fullNetworkDiag: nextFull)
            }
        }
    }

    private func performRefreshCycle(
        reason: String,
        fullNetworkDiag: Bool,
        startedConfigGen: UInt64
    ) async -> Bool {
        let diagElapsed = Date().timeIntervalSince(lastFullDiagAt)
        let needsFullDiag = fullNetworkDiag
            || diagnostics.allLocations.isEmpty
            || diagElapsed < 0
            || diagElapsed >= 60

        var diag = self.diagnostics
        if needsFullDiag {
            diag = await networkMonitor.collectDiagnostics(expectedSoftRouterHost: manualExpectedHost(for: activeProfile))
            self.diagnostics = diag
            self.lastFullDiagAt = Date()
        } else {
            if let quickDNS = await networkMonitor.quickCheckGlobalDNS(),
               quickDNS != diag.globalDNSServers {
                diag = await networkMonitor.collectDiagnostics(expectedSoftRouterHost: manualExpectedHost(for: activeProfile))
                self.diagnostics = diag
                self.lastFullDiagAt = Date()
            }
        }

        // 若系统位置已切换，立即作废旧位置绑定
        if let boundLoc = boundAPILocation, boundLoc != activeLocationName {
            invalidateControllerBinding()
        }

        // 若启动时原配置暂不可读，每轮刷新先尝试无损恢复原配置；若存在未落盘的会话级纯净度禁用意图，每轮自动重试持久化直至写盘成功
        if ConfigStore.shared.autoSaveBlocked {
            _ = tryRecoverProtectedConfig(scheduleRefreshIfControllerChanged: false)
        }
        // 先核验既有档案，避免配置消失后用旧内存自动补写并重新授权。
        if !config.profiles.isEmpty,
           !verifyControllerBinding(location: activeLocationName,
                                    signature: Self.profileBindingSignature(for: activeProfile),
                                    requireActive: true, preparingLocations: true) {
            return false
        }
        if !ConfigStore.shared.autoSaveBlocked {
            _ = flushPendingSessionPurityDisableIfNeeded()
            var missingLocs: [String] = []
            for loc in diag.allLocations where config.profiles[loc] == nil {
                missingLocs.append(loc)
            }
            if !diag.currentLocation.isEmpty && diag.currentLocation != "未知" && config.profiles[diag.currentLocation] == nil && !missingLocs.contains(diag.currentLocation) {
                missingLocs.append(diag.currentLocation)
            }
            if !missingLocs.isEmpty,
               let committed = ConfigStore.shared.saveMergedIfProtected({ liveCfg in
                   for loc in missingLocs where liveCfg.profiles[loc] == nil {
                       liveCfg.profiles[loc] = LocationProfile(locationName: loc)
                   }
               }, fallbackConfig: config) {
                applyCommittedOrRecoveredConfig(committed, scheduleRefreshIfControllerChanged: false)
            }
        }

        if diag.dnsCheckSucceeded {
            if diag.hasDNSMissing && !previousDNSMissing {
                sendDNSAlertNotification(issues: diag.issues)
            }
            previousDNSMissing = diag.hasDNSMissing
        }

        let profile = activeProfile
        let cycleGen = stateGeneration
        let cycleLocation = profile.locationName
        let candidates = resolveAPICandidates(for: profile, diag: diag)
        guard profile.enabled, !candidates.isEmpty else {
            guard self.stateGeneration == cycleGen, self.activeLocationName == cycleLocation else { return true }
            self.detachCurrentControllerBinding()
            self.resolvedAPIURL = nil
            self.kernelVersion = nil
            self.displayedGroups = []
            self.allProxies = [:]
            self.orderedGroups = []
            self.overallStatus = .standby
            self.lastError = nil
            self.lastUpdated = Date()
            return self.configGeneration != startedConfigGen
        }

        // 若当前尚未绑定目标（或上次绑定已断开），使用最新 authGeneration；若仍稳定绑定同一目标，保持当前 authGeneration 不变
        let cycleAuthGen = authGeneration
        let cycleConfigGen = configGeneration
        let secretState = await Task.detached(priority: .userInitiated) {
            SecretStore.loadSecretState(for: profile)
        }.value
        guard self.stateGeneration == cycleGen,
              self.configGeneration == cycleConfigGen,
              self.authGeneration == cycleAuthGen,
              self.activeLocationName == cycleLocation else { return true }
        let secret: String
        let secretReadError: String?
        switch secretState {
        case .loaded(let val):
            secret = val
            secretReadError = nil
        case .unavailable(let errMsg):
            secret = ""
            secretReadError = errMsg
        }
        let probeTask = Task { @MainActor [weak self] () -> (url: String, target: BoundControllerTarget?, version: String?, error: Error?) in
            guard let self else {
                return ("", nil, nil, CancellationError())
            }
            return await self.discoverAndVerifyController(
                for: profile,
                candidates: candidates,
                secret: secret,
                expectedStateGen: cycleGen,
                expectedConfigGen: cycleConfigGen,
                expectedAuthGen: cycleAuthGen
            )
        }
        self.refreshProbeTask = probeTask
        let probe = await probeTask.value
        if self.refreshProbeTask == probeTask {
            self.refreshProbeTask = nil
        }
        guard self.stateGeneration == cycleGen,
              self.configGeneration == cycleConfigGen,
              self.authGeneration == cycleAuthGen,
              self.activeLocationName == cycleLocation else { return true }

        guard let target = probe.target, let ver = probe.version else {
            if probe.error is CancellationError {
                return self.stateGeneration != cycleGen
                    || self.configGeneration != cycleConfigGen
                    || self.authGeneration != cycleAuthGen
                    || self.activeLocationName != cycleLocation
            }
            let endpointChanged = (self.resolvedAPIURL != probe.url)
            let isAuthRejected: Bool = {
                if case OpenClashAPIError.unauthorizedEndpoint? = probe.error as? OpenClashAPIError { return true }
                if case OpenClashAPIError.httpError(let code, _)? = probe.error as? OpenClashAPIError, (code == 401 || code == 403) { return true }
                return false
            }()
            self.detachCurrentControllerBinding()
            self.resolvedAPIURL = probe.url
            self.kernelVersion = nil
            if endpointChanged || isAuthRejected {
                self.displayedGroups = []
                self.allProxies = [:]
                self.orderedGroups = []
            }
            if let readErr = secretReadError,
               case OpenClashAPIError.httpError(let code, _)? = probe.error as? OpenClashAPIError,
               code == 401 || code == 403 {
                self.lastError = "密钥文件无法读取（\(readErr)），无法完成控制器认证"
            } else {
                self.lastError = probe.error?.localizedDescription ?? "无法连接软路由"
            }
            self.overallStatus = .offline
            self.lastUpdated = Date()
            return self.configGeneration != startedConfigGen
        }

        // 目标控制器或位置发生任何切换时立即解绑旧控制器、清空旧分组与节点历史，并为新目标重建专属绑定凭据
        var committedTarget = target
        if self.boundTarget != target || self.boundAPILocation != cycleLocation {
            let endpointChanged = (self.resolvedAPIURL != target.baseURL)
            self.detachCurrentControllerBinding()
            if endpointChanged {
                self.displayedGroups = []
                self.allProxies = [:]
                self.orderedGroups = []
            }
            let reboundAuthGen = self.authGeneration
            let signature = Self.profileBindingSignature(for: profile)
            let expectedLocation = profile.locationName
            let expectedSecretKey = profile.secretKey
            let targetURL = target.baseURL
            if target.requiresAuth {
                // 重新签发绑定到最新 reboundAuthGen 的会话令牌；若二次认证失败，必须统一清空旧节点并更新离线错误状态，绝不静默保留旧分组
                do {
                    let (freshTarget, _) = try await client.connectAuthorizedTarget(
                        baseURL: targetURL,
                        authorizeSecretBeforeSend: { [weak self] normURL in
                            try Task.checkCancellation()
                            return try await MainActor.run { [weak self] in
                                guard !Task.isCancelled,
                                      let self,
                                      self.stateGeneration == cycleGen,
                                      self.authGeneration == reboundAuthGen,
                                      self.activeLocationName == expectedLocation,
                                      self.activeProfile.enabled,
                                      self.activeProfile.secretKey == expectedSecretKey else {
                                    throw CancellationError()
                                }
                                guard self.isEndpointAuthorized(normURL, for: self.activeProfile) else {
                                    throw OpenClashAPIError.unauthorizedEndpoint(normURL)
                                }
                                guard !secret.isEmpty else {
                                    throw OpenClashAPIError.httpError(401, "")
                                }
                                return secret
                            }
                        },
                        isStillAuthorized: { [weak self] in
                            if Task.isCancelled { return false }
                            return await MainActor.run { [weak self] in
                                guard !Task.isCancelled,
                                      let self,
                                      self.stateGeneration == cycleGen,
                                      self.authGeneration == reboundAuthGen,
                                      self.activeLocationName == expectedLocation else {
                                    return false
                                }
                                let live = self.activeProfile
                                return live.enabled && live.secretKey == expectedSecretKey && self.isEndpointAuthorized(targetURL, for: live)
                                    && self.verifyControllerBinding(location: expectedLocation, signature: signature, requireActive: true)
                            }
                        }
                    )
                    committedTarget = freshTarget
                } catch {
                    if error is CancellationError {
                        return self.stateGeneration != cycleGen
                            || self.configGeneration != cycleConfigGen
                            || self.authGeneration != reboundAuthGen
                            || self.activeLocationName != cycleLocation
                    }
                    guard self.stateGeneration == cycleGen, self.activeLocationName == cycleLocation else { return true }
                    self.verifiedControllerByLocation.removeValue(forKey: cycleLocation)
                    self.detachCurrentControllerBinding()
                    self.resolvedAPIURL = targetURL
                    self.kernelVersion = nil
                    self.displayedGroups = []
                    self.allProxies = [:]
                    self.orderedGroups = []
                    self.lastError = error.localizedDescription
                    self.overallStatus = .offline
                    self.lastUpdated = Date()
                    return self.configGeneration != startedConfigGen
                }
            }
        }

        let activeFetchAuthGen = self.authGeneration
        let activeMutationGen = self.modeAndProxyMutationGeneration
        let dataTask = Task { @MainActor [weak self] () -> DataFetchCycleOutcome in
            guard let self else { return .abortedByExternalChange }
            return await self.fetchAndCommitControllerData(
                target: committedTarget,
                version: ver,
                profile: profile,
                cycleGen: cycleGen,
                cycleConfigGen: cycleConfigGen,
                cycleAuthGen: activeFetchAuthGen,
                cycleMutationGen: activeMutationGen,
                cycleLocation: cycleLocation
            )
        }
        self.refreshDataTask = dataTask
        let fetchOutcome = await dataTask.value
        if self.refreshDataTask == dataTask {
            self.refreshDataTask = nil
        }
        switch fetchOutcome {
        case .committed, .failedSettled:
            // 正常提交或已结算的失败周期（即使其内部解绑递增了 authGeneration）不得误判为外部中断，仅当外部改了 configGeneration 时才请求补刷
            return self.configGeneration != startedConfigGen
        case .abortedByExternalChange:
            return true
        }
    }

    private func fetchAndCommitControllerData(
        target: BoundControllerTarget,
        version ver: String,
        profile: LocationProfile,
        cycleGen: UInt64,
        cycleConfigGen: UInt64,
        cycleAuthGen: UInt64,
        cycleMutationGen: UInt64,
        cycleLocation: String
    ) async -> DataFetchCycleOutcome {
        do {
            async let modeTask = client.fetchMode(target: target)
            async let proxiesTask = client.fetchProxies(target: target)
            let mode = try await modeTask
            guard !Task.isCancelled,
                  self.stateGeneration == cycleGen,
                  self.configGeneration == cycleConfigGen,
                  self.authGeneration == cycleAuthGen,
                  self.modeAndProxyMutationGeneration == cycleMutationGen,
                  self.activeLocationName == cycleLocation else { return .abortedByExternalChange }

            // 一旦读回直连或非 rule/global 异常模式，不等节点列表与测速结束即刻冻结并取消全部纯净度探测，彻底封堵等待 /proxies 期间的外联窗口
            if DirectModePurityFreezeGate.normalizedAllowedProxyMode(mode) == nil {
                self.currentMode = mode
                self.delayedPurityTask?.cancel()
                self.delayedPurityTask = nil
                self.purityProbeTask?.cancel()
                self.leafPurityMap = [:]
            }

            let proxiesResult = try await proxiesTask
            guard !Task.isCancelled,
                  self.stateGeneration == cycleGen,
                  self.configGeneration == cycleConfigGen,
                  self.authGeneration == cycleAuthGen,
                  self.modeAndProxyMutationGeneration == cycleMutationGen,
                  self.activeLocationName == cycleLocation else { return .abortedByExternalChange }

            var targetGroups = profile.pinnedGroups.filter { proxiesResult.proxies[$0] != nil }
            if targetGroups.isEmpty {
                targetGroups = Array(proxiesResult.orderedGroups.prefix(6))
            }
            // 全局模式下始终将 GLOBAL 真实出口置于首位（即便已钉选在后排），确保中/大尺寸小组件均可见
            if mode.lowercased() == "global",
               proxiesResult.proxies["GLOBAL"] != nil {
                targetGroups.removeAll { $0 == "GLOBAL" }
                targetGroups.insert("GLOBAL", at: 0)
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

            if self.lastDelayTrackerTestURL != profile.testURL {
                self.delayTracker.reset()
                self.lastDelayTrackerTestURL = profile.testURL
            }
            let pollDelaySeq = self.delayTracker.issueRequestSequence()
            let delays = try await client.testDelays(
                nodeNames: targetsToTest,
                target: target,
                testURL: profile.testURL,
                timeoutMs: 3000
            )
            guard !Task.isCancelled,
                  self.stateGeneration == cycleGen,
                  self.configGeneration == cycleConfigGen,
                  self.authGeneration == cycleAuthGen,
                  self.modeAndProxyMutationGeneration == cycleMutationGen,
                  self.activeLocationName == cycleLocation else { return .abortedByExternalChange }

            let nextBinding = ControllerBindingIdentity(location: cycleLocation, target: target)
            if self.tokenTracker.bind(to: nextBinding) {
                self.cancelInFlightActions()
                self.cancelCandidateTesting()
                self.delayTracker.reset()
                self.lastDelayTrackerTestURL = profile.testURL
                self.expandedGroupName = nil
                self.candidateDelays = [:]
                self.leafPurityMap = [:]
                self.lastPurityCheckAt = .distantPast
            }

            var items: [RuleGroupDisplay] = []
            var worstStatus: HealthStatus = .healthy
            var anyProxyTested = false

            for groupName in targetGroups {
                guard let groupInfo = proxiesResult.proxies[groupName],
                      let res = resolvedMap[groupName] else { continue }

                let delayVal: Int?
                if ProxyLogic.isSpecialNode(res.testableTarget) {
                    delayVal = nil
                } else if let testedResult = delays[res.testableTarget] {
                    let (_, effective) = self.delayTracker.recordOrKeepNewer(
                        target: res.testableTarget,
                        delay: testedResult,
                        requestSeq: pollDelaySeq
                    )
                    delayVal = effective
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

            // 最后一个异步等待结束后原子提交控制器目标、运行模式与界面分组，彻底杜绝测速窗口跨设备错配
            self.resolvedAPIURL = target.baseURL
            self.boundAPILocation = cycleLocation
            self.boundTarget = target
            self.kernelVersion = ver
            self.currentMode = mode
            self.directFreezeGate.reconcileVerifiedControllerMode(mode, cycleMutationGeneration: cycleMutationGen)
            self.allProxies = proxiesResult.proxies
            self.orderedGroups = proxiesResult.orderedGroups
            self.lastError = nil
            self.displayedGroups = items
            self.overallStatus = anyProxyTested ? worstStatus : .healthy
            self.lastUpdated = Date()
            self.refreshTracker.recordDataCommitted(cycleConfigGen: cycleConfigGen, cycleMutationGen: cycleMutationGen)

            if let exp = expandedGroupName,
               let expGroup = items.first(where: { $0.groupName == exp }) {
                self.candidateDelays[expGroup.selectedChild] = expGroup.delayMs
            }

            if self.isPurityBlockedByMode {
                delayedPurityTask?.cancel()
                delayedPurityTask = nil
                purityProbeTask?.cancel()
                leafPurityMap = [:]
            } else if config.enableIPPurityCheck {
                let hasMissingPurity = items.contains { g in
                    guard !ProxyLogic.isSpecialNode(g.resolvedLeaf), g.resolvedLeaf != "--" else { return false }
                    if mode.lowercased() == "global" {
                        guard g.groupName.uppercased() == "GLOBAL" else { return false }
                        let key = globalPurityCacheKey(baseURL: target.baseURL, leaf: g.resolvedLeaf)
                        return leafPurityMap[key] == nil
                    }
                    let isTestable = IPPurityChecker.isDefaultLikeGroup(g.groupName) || !IPPurityChecker.traceURLs(for: g.groupName).isEmpty
                    let key = purityCacheKey(baseURL: target.baseURL, groupName: g.groupName, leaf: g.resolvedLeaf)
                    return isTestable && leafPurityMap[key] == nil
                }
                let elapsed = Date().timeIntervalSince(lastPurityCheckAt)
                if elapsed < 0 || (hasMissingPurity && elapsed >= 25) || elapsed >= 300 {
                    triggerIPPurityRefresh(force: false)
                }
            }
            return .committed
        } catch {
            if error is CancellationError { return .abortedByExternalChange }
            guard !Task.isCancelled,
                  self.stateGeneration == cycleGen,
                  self.configGeneration == cycleConfigGen,
                  self.authGeneration == cycleAuthGen,
                  self.modeAndProxyMutationGeneration == cycleMutationGen,
                  self.activeLocationName == cycleLocation else { return .abortedByExternalChange }
            let targetChanged = (self.resolvedAPIURL != target.baseURL)
            let isAuthRejected: Bool = {
                if case OpenClashAPIError.unauthorizedEndpoint? = error as? OpenClashAPIError { return true }
                if case OpenClashAPIError.httpError(let code, _)? = error as? OpenClashAPIError, (code == 401 || code == 403) { return true }
                return false
            }()
            if isAuthRejected {
                self.verifiedControllerByLocation.removeValue(forKey: cycleLocation)
            }
            self.detachCurrentControllerBinding()
            self.resolvedAPIURL = target.baseURL
            self.kernelVersion = nil
            if targetChanged || isAuthRejected {
                self.displayedGroups = []
                self.allProxies = [:]
                self.orderedGroups = []
            }
            self.lastError = error.localizedDescription
            self.overallStatus = .offline
            self.lastUpdated = Date()
            return .failedSettled
        }
    }

    // MARK: - 推送快照到原生 WidgetKit 小组件（差分去重 + 落盘确认后更新去重记录）

    private func buildWidgetSnapshot() -> WidgetSnapshot {
        let widgetGroups: [WidgetRuleItem] = displayedGroups.map { g in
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

        let cleanResolvedURL: String? = {
            guard let raw = resolvedAPIURL else { return nil }
            let norm = ProxyLogic.normalizeControllerURL(raw)
            return norm.isEmpty ? nil : norm
        }()

        return WidgetSnapshot(
            updatedAt: lastUpdated ?? Date(),
            activeLocation: activeLocationName,
            systemLocation: diagnostics.currentLocation,
            followSystemLocation: config.followSystemLocation,
            resolvedAPIURL: cleanResolvedURL,
            kernelVersion: kernelVersion,
            overallStatusRaw: overallStatus.rawValue,
            lastError: ProxyLogic.sanitizeSnapshotErrorMessage(lastError),
            networkSummary: diagnostics.summaryLine,
            diagSeverityRaw: diagnostics.severity.rawValue,
            hasDNSMissing: diagnostics.hasDNSMissing,
            issues: diagnostics.issues,
            groups: widgetGroups,
            actionToken: widgetActionToken
        )
    }

    func publishWidgetSnapshot(force: Bool = false) {
        let snapshot = buildWidgetSnapshot()
        if !force,
           let prev = lastPublishedSnapshot,
           snapshot.isSubstantiallyEqual(to: prev) {
            let delta = snapshot.updatedAt.timeIntervalSince(prev.updatedAt)
            if delta >= 0 && delta < 60 {
                return
            }
        }

        snapshotWriteQueue.async { [weak self] in
            if SharedSnapshotStore.save(snapshot) {
                WidgetCenter.shared.reloadAllTimelines()
                Task { @MainActor [weak self] in
                    self?.lastPublishedSnapshot = snapshot
                }
            }
        }
    }

    func publishWidgetSnapshotAsync(force: Bool = false) async -> Bool {
        let snapshot = buildWidgetSnapshot()
        let saved: Bool = await withCheckedContinuation { continuation in
            snapshotWriteQueue.async {
                let ok = SharedSnapshotStore.save(snapshot)
                if ok {
                    WidgetCenter.shared.reloadAllTimelines()
                }
                continuation.resume(returning: ok)
            }
        }
        if saved {
            self.lastPublishedSnapshot = snapshot
        }
        return saved
    }

    private func globalPurityCacheKey(baseURL: String?, leaf: String) -> String {
        "GLOBAL::\(baseURL ?? "")::\(leaf)"
    }

    func purityInfo(for group: RuleGroupDisplay) -> IPPurityInfo? {
        guard config.enableIPPurityCheck, !isPurityBlockedByMode else { return nil }
        if ProxyLogic.isSpecialNode(group.resolvedLeaf) {
            return nil
        }
        if currentMode.lowercased() == "global" {
            // 全局模式下所有代理流量均经由 GLOBAL 出口，按真实 GLOBAL 叶节点索引缓存
            guard group.groupName.uppercased() == "GLOBAL" else { return nil }
            return leafPurityMap[globalPurityCacheKey(baseURL: resolvedAPIURL, leaf: group.resolvedLeaf)]
        }
        if purityRouteBucket(for: group.groupName) == "NONE" {
            return nil
        }
        return leafPurityMap[purityCacheKey(baseURL: resolvedAPIURL, groupName: group.groupName, leaf: group.resolvedLeaf)]
    }

    func refreshIPPurity(force: Bool = false) async {
        // 功能开关、直连/切直连冻结与在线控制器绑定门禁始终最高优先：离线或冻结态绝不发起任何公网 IP 探测
        guard canRunPurityProbe else { return }
        if isProbingPurity { return }
        let sinceLastProbe = Date().timeIntervalSince(lastPurityCheckAt)
        if !force && sinceLastProbe >= 0 && sinceLastProbe < 25 { return }

        let reqGen = stateGeneration
        let reqAuthGen = authGeneration
        let reqMutationGen = modeAndProxyMutationGeneration
        let reqAPI = resolvedAPIURL
        let reqMode = currentMode.lowercased()
        isProbingPurity = true
        lastPurityCheckAt = Date()
        defer { isProbingPurity = false }

        var updated: [String: IPPurityInfo] = force ? [:] : leafPurityMap
        let groupsSnapshot = displayedGroups
        let proxiesSnapshot = allProxies
        let orderedSnapshot = orderedGroups
        let now = Date()

        let checker = self.purityChecker
        var groupTargets: [(groupName: String, key: String)] = []
        var seenKeys = Set<String>()
        let defaultKey: String?

        if reqMode == "global" {
            let globalLeaf = ProxyLogic.resolveLeaf(for: "GLOBAL", proxies: proxiesSnapshot).leaf
            if !ProxyLogic.isSpecialNode(globalLeaf) && globalLeaf != "--" && !globalLeaf.isEmpty {
                defaultKey = globalPurityCacheKey(baseURL: reqAPI, leaf: globalLeaf)
            } else {
                defaultKey = nil
            }
        } else {
            let defaultGroupName = groupsSnapshot.first(where: { IPPurityChecker.isDefaultLikeGroup($0.groupName) })?.groupName
                ?? orderedSnapshot.first(where: { IPPurityChecker.isDefaultLikeGroup($0) })
            let defaultLeaf: String? = defaultGroupName.flatMap { name in
                let leaf = ProxyLogic.resolveLeaf(for: name, proxies: proxiesSnapshot).leaf
                return (!ProxyLogic.isSpecialNode(leaf) && leaf != "--") ? leaf : nil
            }
            defaultKey = defaultLeaf.map { "\(reqAPI ?? "")|DEFAULT|\($0)" }
            if let dk = defaultKey {
                seenKeys.insert(dk)
            }
            for group in groupsSnapshot {
                let leaf = group.resolvedLeaf
                guard !ProxyLogic.isSpecialNode(leaf), leaf != "--" else { continue }
                guard !IPPurityChecker.traceURLs(for: group.groupName).isEmpty else { continue }
                let key = purityCacheKey(baseURL: reqAPI, groupName: group.groupName, leaf: leaf)
                guard !seenKeys.contains(key) else { continue }
                let isFresh = !force && (updated[key].map {
                    let age = now.timeIntervalSince($0.checkedAt)
                    return age >= 0 && age < 300
                } ?? false)
                if !isFresh {
                    seenKeys.insert(key)
                    groupTargets.append((group.groupName, key))
                }
            }
        }

        let needDefaultProbe: Bool = {
            guard let dk = defaultKey else { return false }
            if force { return true }
            return updated[dk].map {
                let age = now.timeIntervalSince($0.checkedAt)
                return age < 0 || age >= 300
            } ?? true
        }()

        let results = await withTaskGroup(of: (String, IPPurityInfo?).self) { group in
            if needDefaultProbe, let dk = defaultKey {
                group.addTask {
                    let info = await checker.probeDefault(forceRefreshCache: force)
                    return (dk, info)
                }
            }
            for target in groupTargets {
                group.addTask {
                    let info = await checker.probeForGroup(target.groupName, forceRefreshCache: force)
                    return (target.key, info)
                }
            }
            var collected: [(String, IPPurityInfo)] = []
            for await (key, info) in group {
                if let info {
                    collected.append((key, info))
                }
            }
            return collected
        }

        guard !Task.isCancelled,
              self.canRunPurityProbe,
              self.stateGeneration == reqGen,
              self.authGeneration == reqAuthGen,
              self.modeAndProxyMutationGeneration == reqMutationGen,
              self.resolvedAPIURL == reqAPI,
              self.currentMode.lowercased() == reqMode else { return }

        for (key, info) in results {
            updated[key] = info
        }

        let activeKeys = Set(groupsSnapshot.map { purityCacheKey(baseURL: reqAPI, groupName: $0.groupName, leaf: $0.resolvedLeaf) })
            .union(defaultKey.map { [$0] } ?? [])
            .union(results.map { $0.0 })
        updated = updated.filter { activeKeys.contains($0.key) }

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

    private func recomputeOverallStatusFromDisplayedGroups() {
        guard overallStatus != .standby, overallStatus != .offline else { return }
        var worst: HealthStatus = .healthy
        var anyProxy = false
        for item in displayedGroups where item.status != .direct {
            anyProxy = true
            if item.status == .error {
                worst = .error
            } else if item.status == .slow && worst == .healthy {
                worst = .slow
            }
        }
        self.overallStatus = anyProxy ? worst : .healthy
    }

    func testCandidates(for groupName: String) async {
        guard let groupInfo = allProxies[groupName] else { return }
        let profile = activeProfile
        guard profile.enabled,
              boundAPILocation == profile.locationName,
              let target = boundTarget else {
            showBanner("正在连接当前位置控制器，请稍候重试")
            return
        }
        // 每次启动新测速立即统一取消上一轮候选测速（含复位加载态）并递增独立代次，同时分配共用单调测速序号
        cancelCandidateTesting()
        let reqGen = stateGeneration
        let reqAuthGen = authGeneration
        let reqMutationGen = modeAndProxyMutationGeneration
        let reqCandGen = candidateTestGeneration
        let reqTestURL = profile.testURL
        if self.lastDelayTrackerTestURL != reqTestURL {
            self.delayTracker.reset()
            self.lastDelayTrackerTestURL = reqTestURL
        }
        let manualDelaySeq = self.delayTracker.issueRequestSequence()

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
                let targetLeaf = ProxyLogic.resolveLeaf(for: c, proxies: allProxies).testableTarget
                targetToLeaf[c] = targetLeaf
                leaves.append(targetLeaf)
            } else {
                targetToLeaf[c] = c
                leaves.append(c)
            }
        }

        // 同步置位加载态，并在异步任务首行校验取消状态与代次：即使任务尚未排上主线程执行就被 cancelCandidateTesting() 取消，也绝不会重新置回 true
        self.isTestingCandidates = true
        let task = Task { @MainActor [weak self] in
            guard let self,
                  !Task.isCancelled,
                  self.candidateTestGeneration == reqCandGen else { return }
            defer {
                if self.candidateTestGeneration == reqCandGen {
                    self.isTestingCandidates = false
                    self.candidateTestTask = nil
                }
            }

            let delays: [String: Int?]
            do {
                delays = try await self.client.testDelays(
                    nodeNames: leaves,
                    target: target,
                    testURL: reqTestURL
                )
            } catch {
                if error is CancellationError { return }
                guard self.stateGeneration == reqGen, self.authGeneration == reqAuthGen else { return }
                if (error as? OpenClashAPIError)?.isAuthenticationRejection == true {
                    self.handleControllerAuthRejection(error, target: target)
                    self.showBanner("控制器认证失败：\(error.localizedDescription)")
                }
                return
            }

            guard !Task.isCancelled,
                  self.stateGeneration == reqGen,
                  self.authGeneration == reqAuthGen,
                  self.modeAndProxyMutationGeneration == reqMutationGen,
                  self.candidateTestGeneration == reqCandGen,
                  self.boundTarget == target,
                  self.activeProfile.testURL == reqTestURL else { return }

            var effectiveLeafDelays: [String: (accepted: Bool, delay: Int?)] = [:]
            for (leafKey, rawDelay) in delays {
                let res = self.delayTracker.recordOrKeepNewer(
                    target: leafKey,
                    delay: rawDelay,
                    requestSeq: manualDelaySeq
                )
                effectiveLeafDelays[leafKey] = (res.accepted, res.effectiveDelay)
            }

            var mapped: [String: Int?] = [:]
            var acceptedCandidates = Set<String>()
            for c in candidates {
                let expectedLeaf = targetToLeaf[c] ?? c
                let liveLeaf: String
                if let info = self.allProxies[c], info.isGroup {
                    liveLeaf = ProxyLogic.resolveLeaf(for: c, proxies: self.allProxies).testableTarget
                } else {
                    liveLeaf = c
                }
                // 仅当嵌套子组当前实际落地出口未在并发轮询中发生切换时才采纳本次测速结果；若已有更新轮询序号则保留新值
                if liveLeaf == expectedLeaf, let entry = effectiveLeafDelays[expectedLeaf] {
                    mapped[c] = entry.delay
                    if entry.accepted {
                        acceptedCandidates.insert(c)
                    }
                }
            }
            if self.expandedGroupName == groupName {
                var nextDelays = self.candidateDelays
                for (k, v) in mapped where acceptedCandidates.contains(k) || nextDelays[k] == nil {
                    nextDelays[k] = v
                }
                self.candidateDelays = nextDelays
            }

            if let gIdx = self.displayedGroups.firstIndex(where: { $0.groupName == groupName }) {
                let selected = self.displayedGroups[gIdx].selectedChild
                let liveGroupTarget = ProxyLogic.resolveLeaf(for: groupName, proxies: self.allProxies)
                if liveGroupTarget.selectedChild == selected,
                   liveGroupTarget.leaf == self.displayedGroups[gIdx].resolvedLeaf,
                   acceptedCandidates.contains(selected),
                   let freshDelay = mapped[selected] {
                    self.displayedGroups[gIdx].delayMs = freshDelay
                    self.displayedGroups[gIdx].status = ProxyLogic.evaluateHealth(for: self.displayedGroups[gIdx].resolvedLeaf, delayMs: freshDelay)
                    self.recomputeOverallStatusFromDisplayedGroups()
                    self.recomputeStatusBarIndicator()
                    self.publishWidgetSnapshot(force: true)
                }
            }
        }
        candidateTestTask = task
        await task.value
    }

    func hasCustomOrder(for groupName: String) -> Bool {
        !(activeProfile.customCandidateOrders[groupName]?.isEmpty ?? true)
    }

    func moveCandidate(in groupName: String, dragged: String, target: String) {
        guard dragged != target,
              let initialIdx = displayedGroups.firstIndex(where: { $0.groupName == groupName }) else { return }
        var list = displayedGroups[initialIdx].candidates
        guard let from = list.firstIndex(of: dragged),
              let to = list.firstIndex(of: target),
              from != to else { return }
        let item = list.remove(at: from)
        list.insert(item, at: to)

        let beforeGen = stateGeneration
        let locName = activeProfile.locationName
        guard commitConfigMutation({ cfg in
            var p = cfg.profiles[locName] ?? LocationProfile(locationName: locName)
            p.customCandidateOrders[groupName] = list
            cfg.profiles[locName] = p
        }) else { return }
        // 若保护态恢复合并改变了活动控制器并触发解绑清空了 displayedGroups，直接放弃旧界面回写以防下标越界
        guard self.stateGeneration == beforeGen,
              let currentIdx = displayedGroups.firstIndex(where: { $0.groupName == groupName }) else { return }
        displayedGroups[currentIdx].candidates = list
        publishWidgetSnapshot(force: true)
    }

    func resetCandidateOrder(for groupName: String) {
        let beforeGen = stateGeneration
        let locName = activeProfile.locationName
        guard commitConfigMutation({ cfg in
            var p = cfg.profiles[locName] ?? LocationProfile(locationName: locName)
            p.customCandidateOrders.removeValue(forKey: groupName)
            cfg.profiles[locName] = p
        }) else { return }

        guard self.stateGeneration == beforeGen,
              let gIdx = displayedGroups.firstIndex(where: { $0.groupName == groupName }),
              let groupInfo = allProxies[groupName] else { return }
        displayedGroups[gIdx].candidates = ProxyLogic.sortCandidates(
            groupInfo.all,
            proxies: allProxies,
            priorityKeywords: config.priorityKeywords,
            regionOrder: config.regionOrder,
            customOrder: []
        )
        publishWidgetSnapshot(force: true)
    }

    var resolvedDashboardURL: URL? {
        let raw = activeProfile.dashboardPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = raw.isEmpty ? "/cgi-bin/luci/admin/services/openclash" : raw
        let lowerTarget = target.lowercased()
        if lowerTarget.hasPrefix("http://") || lowerTarget.hasPrefix("https://") {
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
        guard !isSwitchingMode else { return }
        let profile = activeProfile
        guard profile.enabled,
              boundAPILocation == profile.locationName,
              let target = boundTarget else {
            showBanner("正在连接当前位置控制器，请稍候重试")
            return
        }
        let opID = UUID()
        let reqGen = stateGeneration
        let reqAuthGen = authGeneration
        actionTask?.cancel()
        switchingGroupName = nil
        currentActionID = opID
        isSwitchingMode = true

        // 发出直连切换请求前立即进入 inFlightDirectRequest 冻结态、递增变更代次并取消在途轮询/探测，杜绝请求窗口内继续外联
        if mode.lowercased() == "direct" {
            directFreezeGate.beginDirectTransition(mutationGeneration: &modeAndProxyMutationGeneration)
            refreshProbeTask?.cancel()
            refreshProbeTask = nil
            refreshDataTask?.cancel()
            refreshDataTask = nil
            delayedPurityTask?.cancel()
            delayedPurityTask = nil
            purityProbeTask?.cancel()
            leafPurityMap = [:]
            publishWidgetSnapshot(force: true)
        }

        actionTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.currentActionID == opID {
                    self.isSwitchingMode = false
                    self.currentActionID = nil
                }
                if mode.lowercased() == "direct",
                   self.directFreezeGate.isInFlightDirectRequest {
                    self.directFreezeGate.markDirectTransitionUncertain(mutationGeneration: &self.modeAndProxyMutationGeneration)
                    self.refreshProbeTask?.cancel()
                    self.refreshProbeTask = nil
                    self.refreshDataTask?.cancel()
                    self.refreshDataTask = nil
                }
            }
            do {
                try await self.client.setMode(mode, target: target)
                guard !Task.isCancelled,
                      self.stateGeneration == reqGen,
                      self.authGeneration == reqAuthGen,
                      self.boundTarget == target else { return }
                // 模式切换成功立即递增变更代次并取消在途旧轮询与候选测速，杜绝旧轮询回写旧模式
                if mode.lowercased() == "direct" {
                    self.directFreezeGate.markDirectTransitionConfirmed(mutationGeneration: &self.modeAndProxyMutationGeneration)
                } else {
                    self.modeAndProxyMutationGeneration &+= 1
                }
                self.refreshProbeTask?.cancel()
                self.refreshProbeTask = nil
                self.refreshDataTask?.cancel()
                self.refreshDataTask = nil
                self.cancelCandidateTesting()
                self.currentMode = mode
                if mode.lowercased() == "direct" {
                    self.delayedPurityTask?.cancel()
                    self.delayedPurityTask = nil
                    self.purityProbeTask?.cancel()
                    self.leafPurityMap = [:]
                }
                if self.currentActionID == opID {
                    self.isSwitchingMode = false
                    self.currentActionID = nil
                }
                self.configGeneration &+= 1
                let modeRefreshGen = self.configGeneration
                await self.waitForRefresh(minGeneration: modeRefreshGen, reason: "切换运行模式")
            } catch {
                if error is CancellationError { return }
                guard self.stateGeneration == reqGen, self.authGeneration == reqAuthGen else { return }
                if (error as? OpenClashAPIError)?.isAuthenticationRejection == true {
                    self.handleControllerAuthRejection(error, target: target)
                    self.showBanner("控制器认证失败：\(error.localizedDescription)")
                    return
                }
                // 切直连请求超时或结果不明：再次递增变更代次并取消所有超时前启动的在途轮询，将解冻门槛锁定为本次异常之后重新发起的刷新
                if mode.lowercased() == "direct" {
                    self.directFreezeGate.markDirectTransitionUncertain(mutationGeneration: &self.modeAndProxyMutationGeneration)
                    self.refreshProbeTask?.cancel()
                    self.refreshProbeTask = nil
                    self.refreshDataTask?.cancel()
                    self.refreshDataTask = nil
                }
                self.showBanner("切换模式失败：\(error.localizedDescription)")
                if self.currentActionID == opID {
                    self.isSwitchingMode = false
                    self.currentActionID = nil
                }
                if mode.lowercased() == "direct" {
                    self.configGeneration &+= 1
                    let verifyGen = self.configGeneration
                    await self.waitForRefresh(minGeneration: verifyGen, reason: "核实运行模式")
                }
            }
        }
    }

    func selectNode(_ nodeName: String, in groupName: String) {
        // 模式切换在途时严禁取消切模式任务（防止切直连收尾逻辑被跳过），串行拒绝并发选节点
        guard !isSwitchingMode else {
            showBanner("正在切换运行模式，请稍候重试")
            return
        }
        let profile = activeProfile
        guard profile.enabled,
              boundAPILocation == profile.locationName,
              let target = boundTarget else {
            showBanner("正在连接当前位置控制器，请稍候重试")
            return
        }
        let opID = UUID()
        let reqGen = stateGeneration
        let reqAuthGen = authGeneration
        actionTask?.cancel()
        currentActionID = opID
        switchingGroupName = groupName

        actionTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.currentActionID == opID {
                    self.switchingGroupName = nil
                    self.currentActionID = nil
                }
            }
            do {
                try await self.client.selectProxy(
                    groupName: groupName,
                    nodeName: nodeName,
                    target: target
                )
                guard !Task.isCancelled,
                      self.stateGeneration == reqGen,
                      self.authGeneration == reqAuthGen,
                      self.boundTarget == target else { return }
                self.modeAndProxyMutationGeneration &+= 1
                let requiredMutationGen = self.modeAndProxyMutationGeneration
                self.refreshProbeTask?.cancel()
                self.refreshProbeTask = nil
                self.refreshDataTask?.cancel()
                self.refreshDataTask = nil
                self.cancelCandidateTesting()
                self.expandedGroupName = nil
                if self.currentActionID == opID {
                    self.switchingGroupName = nil
                    self.currentActionID = nil
                }
                // 必须等待本次节点切换发起的刷新周期跑完，且确认 >= switchRefreshGen 与 >= requiredMutationGen 的控制器数据已真实提交（而非断线或代次变化提前返回）后才安排纯净度复测
                self.configGeneration &+= 1
                let switchRefreshGen = self.configGeneration
                await self.waitForRefresh(minGeneration: switchRefreshGen, reason: "切换节点")

                let postSwitchMutationGen = self.modeAndProxyMutationGeneration
                let refreshedGroupNow = self.allProxies[groupName]?.now
                let refreshedLeaf = ProxyLogic.resolveLeaf(for: groupName, proxies: self.allProxies).leaf
                guard self.refreshTracker.hasCommittedData(minConfigGen: switchRefreshGen, minMutationGen: requiredMutationGen),
                      self.config.enableIPPurityCheck,
                      !self.isPurityBlockedByMode,
                      self.stateGeneration == reqGen,
                      self.authGeneration == reqAuthGen,
                      self.boundTarget == target,
                      self.boundAPILocation == profile.locationName,
                      self.overallStatus != .offline,
                      self.overallStatus != .standby,
                      refreshedGroupNow == nodeName,
                      !refreshedLeaf.isEmpty,
                      refreshedLeaf != "--" else { return }

                self.delayedPurityTask?.cancel()
                self.delayedPurityTask = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 1_200_000_000)
                    guard !Task.isCancelled,
                          let self,
                          self.config.enableIPPurityCheck,
                          !self.isPurityBlockedByMode,
                          self.stateGeneration == reqGen,
                          self.authGeneration == reqAuthGen,
                          self.modeAndProxyMutationGeneration == postSwitchMutationGen,
                          self.boundTarget == target,
                          self.boundAPILocation == profile.locationName,
                          self.overallStatus != .offline,
                          self.overallStatus != .standby,
                          self.allProxies[groupName]?.now == nodeName,
                          ProxyLogic.resolveLeaf(for: groupName, proxies: self.allProxies).leaf == refreshedLeaf else { return }
                    self.triggerIPPurityRefresh(force: true)
                }
            } catch {
                if error is CancellationError { return }
                guard self.stateGeneration == reqGen, self.authGeneration == reqAuthGen else { return }
                if (error as? OpenClashAPIError)?.isAuthenticationRejection == true {
                    self.handleControllerAuthRejection(error, target: target)
                    self.showBanner("控制器认证失败：\(error.localizedDescription)")
                    return
                }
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
