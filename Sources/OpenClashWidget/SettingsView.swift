import SharedKit
import SwiftUI
import UniformTypeIdentifiers

struct RegionReorderDropDelegate: DropDelegate {
    let item: String
    @Binding var items: [String]
    @Binding var draggingItem: String?

    func dropEntered(info: DropInfo) {
        guard let dragging = draggingItem,
              dragging != item,
              let from = items.firstIndex(of: dragging),
              let to = items.firstIndex(of: item) else { return }
        withAnimation(.easeInOut(duration: 0.15)) {
            items.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        draggingItem = nil
        return true
    }
}

struct SettingsView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var updateManager: UpdateManager

    @State private var selectedLocation: String = ""
    @State private var enabled: Bool = true
    @State private var autoDiscoverAPI: Bool = true
    @State private var apiPortText: String = "9090"
    @State private var apiBaseURL: String = ""
    @State private var secret: String = ""
    @State private var dashboardPath: String = "/cgi-bin/luci/admin/services/openclash"
    @State private var testURL: String = "http://www.gstatic.com/generate_204"
    @State private var pinnedGroups: [String] = []
    @State private var statusBarGroups: [String] = []
    @State private var priorityKeywordsText: String = ""
    @State private var regionOrder: [String] = ["SG", "HK", "US", "JP", "TW"]
    @State private var draggingRegion: String? = nil

    @State private var fetchedGroups: [String] = []
    @State private var hasTestedGroupsForDraft: Bool = false
    private static let reloadMessage = "磁盘授权已变化或无法核验，请重新加载配置后再测试连接"
    @State private var testResultMessage: String? = nil
    @State private var testResultSuccess: Bool = false
    @State private var isTesting: Bool = false
    @State private var testTask: Task<Void, Never>? = nil
    @State private var confirmedEndpointURL: String = ""
    @State private var testRequestGeneration: UInt64 = 0
    @State private var secretLoadGeneration: UInt64 = 0
    @State private var isLoadingSecret: Bool = false
    @State private var saveRequestGeneration: UInt64 = 0
    @State private var secretEditedByUser: Bool = false
    @State private var secretLoadError: String? = nil
    @State private var loadedWhileProtected: Bool = false
    @State private var loadedControllerSignature: String = ""
    @State private var loadedAuthorizedAPIURL: String = ""
    @State private var loadedAutoDiscoverAPI: Bool = true

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                sidebar
                    .frame(width: 175)

                Divider()

                detailPane
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            Divider()

            globalFooter
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
        }
        .frame(width: 690, height: 530)
        .onAppear {
            if selectedLocation.isEmpty {
                selectedLocation = appState.activeLocationName
            }
            loadFields(for: selectedLocation)
        }
        .onChange(of: effectiveTestBaseURL) { _, _ in
            // 解绑也会改变识别地址，保留本次核验失败的重新加载提示。
            let needsReload = testResultMessage == Self.reloadMessage
            invalidateConnectionTestState()
            if needsReload { testResultMessage = Self.reloadMessage }
        }
    }

    private var allLocations: [String] {
        appState.availableLocationNames
    }

    private var parsedValidDraftPort: Int? {
        ProxyLogic.parseValidPort(apiPortText)
    }

    private var draftMatchingConfirmedEndpointURL: String {
        guard autoDiscoverAPI else { return confirmedEndpointURL }
        guard let validPort = parsedValidDraftPort,
              !confirmedEndpointURL.isEmpty,
              OpenClashClient.matchesPort(confirmedEndpointURL, expectedPort: validPort) else {
            return ""
        }
        return confirmedEndpointURL
    }

    private var effectiveTestBaseURL: String {
        if autoDiscoverAPI {
            guard let validPort = parsedValidDraftPort else { return "" }
            let draft = LocationProfile(
                locationName: selectedLocation,
                enabled: enabled,
                autoDiscoverAPI: true,
                apiPort: validPort,
                apiBaseURL: "",
                authorizedAPIURL: draftMatchingConfirmedEndpointURL,
                pinnedGroups: pinnedGroups,
                testURL: testURL
            )
            return appState.resolveAPIBaseURL(for: draft, diag: appState.diagnostics) ?? ""
        } else {
            let trimmed = apiBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "" : OpenClashClient.normalizeControllerURL(trimmed)
        }
    }

    private func invalidateConnectionTestState() {
        testRequestGeneration &+= 1
        saveRequestGeneration &+= 1
        testTask?.cancel()
        testTask = nil
        isTesting = false
        testResultMessage = nil
        testResultSuccess = false
        fetchedGroups = []
        hasTestedGroupsForDraft = false
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("系统网络位置")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.top, 12)

            List(allLocations, id: \.self, selection: $selectedLocation) { loc in
                HStack(spacing: 6) {
                    Circle()
                        .fill(appState.profile(for: loc).enabled ? HealthStatus.healthy.color : Color.secondary.opacity(0.4))
                        .frame(width: 7, height: 7)
                    Text(loc)
                        .font(.system(size: 12.5))
                        .lineLimit(1)
                    Spacer()
                    if loc == appState.diagnostics.currentLocation {
                        Text("当前")
                            .font(.system(size: 9.5, weight: .semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.accentColor.opacity(0.2), in: Capsule())
                    }
                }
                .padding(.vertical, 2)
                .tag(loc)
            }
            .listStyle(.sidebar)
            .onChange(of: selectedLocation) { _, newValue in
                loadFields(for: newValue)
            }
        }
    }

    private var detailPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("位置「\(selectedLocation)」配置")
                        .font(.system(size: 15, weight: .semibold))
                    Spacer()
                    Toggle("启用监控", isOn: $enabled)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }

                GroupBox("OpenClash External Controller") {
                    VStack(alignment: .leading, spacing: 10) {
                        Toggle("自动从当前 DNS / 默认网关识别 API 地址（推荐）", isOn: $autoDiscoverAPI)
                            .toggleStyle(.checkbox)
                            .onChange(of: autoDiscoverAPI) { _, isAuto in
                                invalidateConnectionTestState()
                                if isAuto == loadedAutoDiscoverAPI,
                                   !isAuto || (parsedValidDraftPort.map { OpenClashClient.matchesPort(loadedAuthorizedAPIURL, expectedPort: $0) } ?? false) {
                                    confirmedEndpointURL = loadedAuthorizedAPIURL
                                } else {
                                    confirmedEndpointURL = ""
                                }
                            }

                        if autoDiscoverAPI {
                            LabeledContent("控制端端口") {
                                HStack(spacing: 8) {
                                    TextField("9090", text: $apiPortText)
                                        .textFieldStyle(.roundedBorder)
                                        .frame(width: 80)
                                        .onChange(of: apiPortText) { _, _ in
                                            invalidateConnectionTestState()
                                            if let validPort = parsedValidDraftPort {
                                                if loadedAutoDiscoverAPI,
                                                   OpenClashClient.matchesPort(loadedAuthorizedAPIURL, expectedPort: validPort) {
                                                    confirmedEndpointURL = loadedAuthorizedAPIURL
                                                } else if !OpenClashClient.matchesPort(confirmedEndpointURL, expectedPort: validPort) {
                                                    confirmedEndpointURL = ""
                                                }
                                            } else {
                                                confirmedEndpointURL = ""
                                            }
                                        }
                                    Text(parsedValidDraftPort == nil ? "端口无效（请输入 1–65535 整数）" : "当前识别：\(effectiveTestBaseURL.isEmpty ? "暂无内网 DNS/网关" : effectiveTestBaseURL)")
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(parsedValidDraftPort == nil ? HealthStatus.error.color : .secondary)
                                        .lineLimit(1)
                                }
                            }
                        } else {
                            LabeledContent("手动 API 地址") {
                                TextField("http://192.168.1.2:9090", text: $apiBaseURL)
                                    .textFieldStyle(.roundedBorder)
                                    .onChange(of: apiBaseURL) { _, _ in
                                        invalidateConnectionTestState()
                                    }
                            }
                        }

                        LabeledContent("Secret 密钥") {
                            VStack(alignment: .leading, spacing: 4) {
                                SecureField(
                                    "如软路由设了密码请填入（仅本用户可读）",
                                    text: Binding(
                                        get: { secret },
                                        set: { newVal in
                                            if secret != newVal {
                                                secret = newVal
                                                secretEditedByUser = true
                                                isLoadingSecret = false
                                                secretLoadError = nil
                                                invalidateConnectionTestState()
                                            }
                                        }
                                    )
                                )
                                .textFieldStyle(.roundedBorder)
                                if let loadErr = secretLoadError, !secretEditedByUser {
                                    Text("密钥存储暂不可读（\(loadErr)）；未修改此项时保存不会清空原密钥。")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(HealthStatus.slow.color)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                        LabeledContent("Web 后台地址") {
                            VStack(alignment: .leading, spacing: 5) {
                                TextField("/cgi-bin/luci/admin/services/openclash 或完整 URL", text: $dashboardPath)
                                    .textFieldStyle(.roundedBorder)
                                HStack(spacing: 5) {
                                    ForEach([
                                        ("OpenClash LuCI", "/cgi-bin/luci/admin/services/openclash"),
                                        ("Zashboard", "/ui/zashboard/"),
                                        ("MetaCubeXD", "/ui/metacubexd/")
                                    ], id: \.0) { label, val in
                                        Button(label) {
                                            dashboardPath = val
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.mini)
                                    }
                                }
                            }
                        }
                        LabeledContent("测速地址") {
                            TextField("http://www.gstatic.com/generate_204", text: $testURL)
                                .textFieldStyle(.roundedBorder)
                        }
                        LabeledContent("置顶关键词") {
                            TextField("可选，逗号分隔（如 IEPL, IPLC）", text: $priorityKeywordsText)
                                .textFieldStyle(.roundedBorder)
                        }
                        LabeledContent("地区排序") {
                            HStack(spacing: 6) {
                                ForEach(regionOrder, id: \.self) { region in
                                    HStack(spacing: 3) {
                                        Image(systemName: "line.3.horizontal")
                                            .font(.system(size: 9))
                                            .foregroundStyle(.secondary)
                                        Text(regionDisplayLabel(region))
                                            .font(.system(size: 11, weight: .medium))
                                    }
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 4)
                                    .background(
                                        Color.primary.opacity(draggingRegion == region ? 0.18 : 0.08),
                                        in: RoundedRectangle(cornerRadius: 6)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6)
                                            .stroke(Color.primary.opacity(0.15), lineWidth: 0.6)
                                    )
                                    .onDrag {
                                        draggingRegion = region
                                        return NSItemProvider(object: region as NSString)
                                    }
                                    .onDrop(
                                        of: [.text],
                                        delegate: RegionReorderDropDelegate(
                                            item: region,
                                            items: $regionOrder,
                                            draggingItem: $draggingRegion
                                        )
                                    )
                                }
                                Spacer()
                            }
                            .help("按住地区胶囊左右拖动即可调整排序")
                        }

                        HStack(spacing: 10) {
                            Button {
                                testConnectionAndFetchGroups()
                            } label: {
                                if isTesting {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Text("测试连接并拉取分流组")
                                }
                            }
                            .disabled(effectiveTestBaseURL.isEmpty || isTesting || isLoadingSecret)

                            if let msg = testResultMessage {
                                Text(msg)
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(testResultSuccess ? HealthStatus.healthy.color : HealthStatus.error.color)
                                    .lineLimit(2)
                            }
                            Spacer()
                        }
                    }
                    .padding(6)
                }

                GroupBox("桌面小组件展示的分流规则（策略组）") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("勾选要展示在原生桌面小组件上的分流组（中号展示前 3 条，大号展示前 4 条并附快捷节点按钮）；不勾选则自动展示前 6 条。")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)

                        if !pinnedGroups.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("已钉选（可调整顺序）")
                                    .font(.system(size: 11, weight: .semibold))
                                ForEach(Array(pinnedGroups.enumerated()), id: \.element) { idx, group in
                                    HStack(spacing: 6) {
                                        Text("\(idx + 1).")
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                            .frame(width: 20, alignment: .trailing)
                                        Text(group)
                                            .font(.system(size: 12))
                                        Spacer()
                                        Button {
                                            movePinned(from: idx, delta: -1)
                                        } label: {
                                            Image(systemName: "arrow.up")
                                        }
                                        .buttonStyle(.borderless)
                                        .disabled(idx == 0)

                                        Button {
                                            movePinned(from: idx, delta: 1)
                                        } label: {
                                            Image(systemName: "arrow.down")
                                        }
                                        .buttonStyle(.borderless)
                                        .disabled(idx == pinnedGroups.count - 1)

                                        Button {
                                            pinnedGroups.remove(at: idx)
                                        } label: {
                                            Image(systemName: "minus.circle")
                                                .foregroundStyle(.red)
                                        }
                                        .buttonStyle(.borderless)
                                    }
                                    .padding(.vertical, 2)
                                }
                            }
                            .padding(8)
                            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
                        }

                        let candidatePool = mergedCandidateGroups
                        if candidatePool.isEmpty {
                            Text("点击上方「测试连接并拉取分流组」即可获取该软路由上的全部策略组。")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 4)
                        } else {
                            groupSelectionGrid(
                                pool: candidatePool,
                                selection: $pinnedGroups,
                                selectedIcon: "checkmark.square.fill",
                                unselectedIcon: "square",
                                activeColor: .accentColor
                            )
                        }
                    }
                    .padding(6)
                }

                GroupBox("顶部菜单栏状态圆点（可多选）") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("勾选 1 个或多个分流规则，顶部菜单栏会按顺序并排显示多个独立状态点；不勾选则默认显示 1 个汇总点。")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                            Spacer()
                            if !statusBarGroups.isEmpty {
                                Button("清空恢复单点") {
                                    statusBarGroups.removeAll()
                                }
                                .controlSize(.small)
                            }
                        }

                        let candidatePool = mergedCandidateGroups
                        if candidatePool.isEmpty {
                            Text("请先点击上方「测试连接并拉取分流组」。")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        } else {
                            groupSelectionGrid(
                                pool: candidatePool,
                                selection: $statusBarGroups,
                                selectedIcon: "circle.inset.filled",
                                unselectedIcon: "circle",
                                activeColor: HealthStatus.healthy.color
                            )
                        }
                    }
                    .padding(6)
                }

                HStack {
                    Spacer()
                    Button("保存当前位置配置") {
                        saveCurrentProfile()
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding(16)
        }
    }

    private var globalFooter: some View {
        HStack(spacing: 14) {
            Toggle("开机自启", isOn: Binding(
                get: { appState.launchAtLogin },
                set: { appState.setLaunchAtLogin($0) }
            ))
            .toggleStyle(.checkbox)

            Toggle("IP 纯净度", isOn: Binding(
                get: { appState.config.enableIPPurityCheck },
                set: { val in
                    appState.setIPPurityCheckEnabled(val)
                }
            ))
            .toggleStyle(.checkbox)
            .help("每 5 分钟通过 HTTPS 探测当前出口 IP 纯净度（住宅/机房/代理风险）")

            Picker("刷新", selection: Binding(
                get: { appState.config.refreshIntervalSeconds },
                set: { val in
                    appState.setRefreshInterval(val)
                }
            )) {
                Text("5秒").tag(5)
                Text("10秒").tag(10)
                Text("15秒").tag(15)
                Text("30秒").tag(30)
            }
            .frame(width: 115)

            Spacer()

            if let update = updateManager.availableUpdate {
                Button("升级到 v\(update.version)") {
                    Task { await updateManager.downloadAndInstall(update) }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(updateManager.isInstalling)
            } else {
                Button {
                    Task { await updateManager.checkForUpdates(presentAlertIfManual: true) }
                } label: {
                    if updateManager.isChecking {
                        ProgressView().controlSize(.mini)
                    } else {
                        Text("检查更新 (v\(updateManager.currentVersion))")
                    }
                }
                .controlSize(.small)
                .disabled(updateManager.isChecking)
                .help(updateManager.statusMessage ?? "仅手动点击时请求 GitHub Releases 检查更新")
            }
        }
    }

    private func groupSelectionGrid(
        pool: [String],
        selection: Binding<[String]>,
        selectedIcon: String,
        unselectedIcon: String,
        activeColor: Color
    ) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: 6)], alignment: .leading, spacing: 6) {
            ForEach(pool, id: \.self) { group in
                let isSelected = selection.wrappedValue.contains(group)
                Button {
                    if isSelected {
                        selection.wrappedValue.removeAll { $0 == group }
                    } else {
                        selection.wrappedValue.append(group)
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: isSelected ? selectedIcon : unselectedIcon)
                            .foregroundStyle(isSelected ? activeColor : .secondary)
                        Text(group)
                            .font(.system(size: 11.5))
                            .lineLimit(1)
                        Spacer()
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(Color.primary.opacity(isSelected ? 0.1 : 0.04), in: RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var mergedCandidateGroups: [String] {
        if hasTestedGroupsForDraft { return fetchedGroups }
        if selectedLocation == appState.activeLocationName && !appState.orderedGroups.isEmpty {
            return appState.orderedGroups
        }
        return pinnedGroups
    }

    private func regionDisplayLabel(_ code: String) -> String {
        switch code.uppercased() {
        case "SG": return "🇸🇬 SG"
        case "HK": return "🇭🇰 HK"
        case "US": return "🇺🇸 US"
        case "JP": return "🇯🇵 JP"
        case "TW": return "🇨🇳 TW"
        default: return code
        }
    }

    private func loadFields(for location: String) {
        _ = appState.tryRecoverProtectedConfig()
        loadedWhileProtected = ConfigStore.shared.autoSaveBlocked
        let p = appState.profile(for: location)
        loadedControllerSignature = AppState.profileBindingSignature(for: p)
        loadedAuthorizedAPIURL = OpenClashClient.normalizeControllerURL(p.authorizedAPIURL)
        loadedAutoDiscoverAPI = p.autoDiscoverAPI
        enabled = p.enabled
        autoDiscoverAPI = p.autoDiscoverAPI
        apiPortText = String(p.apiPort)
        apiBaseURL = p.apiBaseURL
        dashboardPath = p.dashboardPath.isEmpty ? "/cgi-bin/luci/admin/services/openclash" : p.dashboardPath
        testURL = p.testURL.isEmpty ? "http://www.gstatic.com/generate_204" : p.testURL
        pinnedGroups = p.pinnedGroups
        statusBarGroups = p.statusBarGroups
        priorityKeywordsText = appState.config.priorityKeywords.joined(separator: ", ")
        regionOrder = appState.config.regionOrder.isEmpty ? ["SG", "HK", "US", "JP", "TW"] : appState.config.regionOrder
        secretEditedByUser = false
        secret = ""
        secretLoadError = nil
        isLoadingSecret = true
        confirmedEndpointURL = OpenClashClient.normalizeControllerURL(p.authorizedAPIURL)
        testRequestGeneration &+= 1
        saveRequestGeneration &+= 1
        secretLoadGeneration &+= 1
        let loadGen = secretLoadGeneration
        Task.detached(priority: .userInitiated) {
            let state = SecretStore.loadSecretState(for: p, lockTimeout: 0.3)
            await MainActor.run {
                guard self.selectedLocation == location,
                      self.secretLoadGeneration == loadGen else { return }
                self.isLoadingSecret = false
                guard !self.secretEditedByUser else { return }
                switch state {
                case .loaded(let val):
                    self.secret = val
                    self.secretLoadError = nil
                case .unavailable(let err):
                    self.secret = ""
                    self.secretLoadError = err
                }
            }
        }
        testTask?.cancel()
        testTask = nil
        isTesting = false
        fetchedGroups = (location == appState.activeLocationName) ? appState.orderedGroups : []
        hasTestedGroupsForDraft = false
        testResultMessage = nil
    }

    private func movePinned(from index: Int, delta: Int) {
        let target = index + delta
        guard target >= 0 && target < pinnedGroups.count else { return }
        pinnedGroups.swapAt(index, target)
    }

    @MainActor
    private func requestEndpointAuthConfirmation(baseURL: String, locationName: String) -> Bool {
        let norm = OpenClashClient.normalizeControllerURL(baseURL)
        let alert = NSAlert()
        alert.messageText = "确认绑定授信控制器"
        alert.informativeText = "检测到局域网地址 \(norm) 需要密钥认证。是否确认将其绑定为位置「\(locationName)」的授信控制器并发送 Secret？"
        alert.addButton(withTitle: "确认绑定并连接")
        alert.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func saveCurrentProfile() {
        // 在保存尝试最开头递增代次，确保同步失败提前返回时，前一次保存的晚到异步回执已失效
        saveRequestGeneration &+= 1
        let saveReqGen = saveRequestGeneration
        let targetLocation = selectedLocation

        // 若打开设置页时原配置处于保护不可读状态，严禁用空白默认表单直接覆盖原档案未编辑字段：
        // 先尝试重读恢复原配置并刷新表单供用户核对确认；若仍不可读则直接拒绝覆盖。
        if loadedWhileProtected || ConfigStore.shared.autoSaveBlocked {
            if appState.tryRecoverProtectedConfig() {
                loadFields(for: selectedLocation)
                testResultSuccess = false
                testResultMessage = "原配置文件已恢复可读并重新载入，请核对当前表单后再次点击保存"
            } else {
                testResultSuccess = false
                testResultMessage = "原配置文件受保护且暂不可读，已阻止覆盖以保护原配置"
            }
            return
        }

        let existingProfile = appState.profile(for: selectedLocation)
        let port: Int
        if autoDiscoverAPI {
            guard let validPort = parsedValidDraftPort else {
                testResultSuccess = false
                testResultMessage = "控制端端口无效，请输入 1–65535 之间的整数"
                return
            }
            port = validPort
        } else {
            port = parsedValidDraftPort ?? existingProfile.apiPort
        }
        let existingCustomOrders = existingProfile.customCandidateOrders
        let rawTrimmedManual = apiBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedManual: String
        if !autoDiscoverAPI {
            let normalizedManual = OpenClashClient.normalizeControllerURL(rawTrimmedManual)
            guard !normalizedManual.isEmpty else {
                testResultSuccess = false
                testResultMessage = "手动 API 地址无效，请输入合法的 http:// 或 https:// 控制器地址（端口 1–65535）"
                return
            }
            trimmedManual = normalizedManual
        } else {
            trimmedManual = rawTrimmedManual.isEmpty ? "" : OpenClashClient.normalizeControllerURL(rawTrimmedManual)
        }

        // 仅在用户显式手动填写地址、或已确认与当前端口一致的自动发现地址时持久化 authorizedAPIURL；
        // 若自动发现端口已变更且尚未确认新端口端点，清空旧端口授权以触发新端口发现与确认（保存前不影响原运行配置）。
        let nextAuthorized: String
        if secretEditedByUser && secret.isEmpty {
            nextAuthorized = ""
        } else if !autoDiscoverAPI {
            nextAuthorized = trimmedManual.isEmpty ? "" : OpenClashClient.normalizeControllerURL(trimmedManual)
        } else if !draftMatchingConfirmedEndpointURL.isEmpty {
            nextAuthorized = draftMatchingConfirmedEndpointURL
        } else if loadedAutoDiscoverAPI,
                  OpenClashClient.matchesPort(loadedAuthorizedAPIURL, expectedPort: port) {
            nextAuthorized = loadedAuthorizedAPIURL
        } else {
            nextAuthorized = ""
        }

        let updated = LocationProfile(
            locationName: selectedLocation,
            enabled: enabled,
            autoDiscoverAPI: autoDiscoverAPI,
            apiPort: port,
            apiBaseURL: trimmedManual,
            authorizedAPIURL: nextAuthorized,
            pinnedGroups: pinnedGroups,
            statusBarGroups: statusBarGroups,
            customCandidateOrders: existingCustomOrders,
            dashboardPath: dashboardPath.trimmingCharacters(in: .whitespacesAndNewlines),
            testURL: testURL.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        let keywords = priorityKeywordsText
            .split(whereSeparator: { $0 == "," || $0 == "，" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        // 无论是否编辑 Secret 字段，均在原子保存事务内校验磁盘上的控制器身份与密钥引用未被外部篡改，防止旧表单将新/旧密钥绑定到外部新增控制器
        let secretToSave: String? = secretEditedByUser ? secret : nil
        if let err = appState.updateProfile(
            updated,
            secret: secretToSave,
            priorityKeywords: keywords,
            regionOrder: regionOrder,
            expectedLoadedControllerSignature: loadedControllerSignature
        ) {
            if err == "STALE_PROFILE_CONFLICT" {
                if let latest = ConfigStore.shared.tryRecoverIfProtected() ?? (ConfigStore.shared.autoSaveBlocked ? nil : ConfigStore.shared.load()) {
                    appState.applyCommittedOrRecoveredConfig(latest, scheduleRefreshIfControllerChanged: true)
                }
                loadFields(for: selectedLocation)
                testResultSuccess = false
                testResultMessage = "当前位置的磁盘配置或密钥已在外部更新，已重新加载最新配置，请核对后再保存"
            } else {
                testResultSuccess = false
                testResultMessage = err
            }
            return
        }
        let committedAfterSave = appState.profile(for: selectedLocation)
        loadedControllerSignature = AppState.profileBindingSignature(for: committedAfterSave)
        loadedAuthorizedAPIURL = OpenClashClient.normalizeControllerURL(committedAfterSave.authorizedAPIURL)
        loadedAutoDiscoverAPI = committedAfterSave.autoDiscoverAPI
        let didEditSecret = secretEditedByUser
        secretEditedByUser = false
        secretLoadGeneration &+= 1
        // 每次保存成功后同步窗口授权草稿，并立即作废旧测试任务与在途旧密钥回填（防止迟到的旧密钥覆盖刚保存的新密钥）；
        // 若用户未编辑密钥即提前保存，立即按已提交档案重新异步加载当前密钥，并在回填完成前暂停认证测试避免误报 401。
        if !didEditSecret {
            isLoadingSecret = true
            let committedProfile = appState.profile(for: targetLocation)
            let reloadGen = secretLoadGeneration
            Task.detached(priority: .userInitiated) {
                let state = SecretStore.loadSecretState(for: committedProfile, lockTimeout: 0.3)
                await MainActor.run {
                    guard self.selectedLocation == targetLocation,
                          self.secretLoadGeneration == reloadGen else { return }
                    self.isLoadingSecret = false
                    guard !self.secretEditedByUser else { return }
                    switch state {
                    case .loaded(let val):
                        self.secret = val
                        self.secretLoadError = nil
                    case .unavailable(let err):
                        self.secret = ""
                        self.secretLoadError = err
                    }
                }
            }
        } else {
            isLoadingSecret = false
        }
        confirmedEndpointURL = OpenClashClient.normalizeControllerURL(nextAuthorized)
        testRequestGeneration &+= 1
        testTask?.cancel()
        testTask = nil
        isTesting = false

        let savedGeneration = appState.configGeneration
        testResultSuccess = true
        testResultMessage = "配置已保存，正在同步状态..."
        Task {
            await appState.waitForRefresh(minGeneration: savedGeneration, reason: "保存配置同步")
            let synced = await appState.publishWidgetSnapshotAsync(force: true)
            await MainActor.run {
                guard self.saveRequestGeneration == saveReqGen && self.selectedLocation == targetLocation else {
                    return
                }
                if synced {
                    self.testResultSuccess = true
                    self.testResultMessage = "已保存并同步到原生小组件"
                } else {
                    self.testResultSuccess = false
                    self.testResultMessage = "配置已保存，但写入原生小组件快照失败"
                }
            }
        }
    }

    private func testConnectionAndFetchGroups() {
        guard !isLoadingSecret else {
            testResultSuccess = false
            testResultMessage = "正在加载已保存的 Secret，请稍候再测试连接"
            return
        }
        guard secretLoadError == nil || secretEditedByUser else {
            testResultSuccess = false
            testResultMessage = "本地密钥读取失败，无法使用已保存 Secret 测试；请先排查密钥权限或手动重新输入 Secret"
            return
        }
        let signature = loadedControllerSignature
        guard !loadedWhileProtected,
              appState.verifyControllerBinding(location: selectedLocation, signature: signature, requireActive: false) else {
            invalidateConnectionTestState()
            if !ConfigStore.shared.autoSaveBlocked,
               loadedWhileProtected || AppState.profileBindingSignature(for: appState.profile(for: selectedLocation)) != signature {
                loadFields(for: selectedLocation)
            }
            testResultMessage = Self.reloadMessage
            return
        }
        // 新发起连接测试立即作废前一次保存的迟到同步回执，防止旧保存成功提示覆盖本次测试失败
        saveRequestGeneration &+= 1
        if autoDiscoverAPI && parsedValidDraftPort == nil {
            invalidateConnectionTestState()
            testResultSuccess = false
            testResultMessage = "控制端端口无效，请输入 1–65535 之间的整数"
            return
        }
        if !autoDiscoverAPI {
            let rawManual = apiBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            if rawManual.isEmpty || !ProxyLogic.isValidControllerBaseURL(rawManual) {
                invalidateConnectionTestState()
                testResultSuccess = false
                testResultMessage = rawManual.isEmpty
                    ? "请先输入手动 API 地址"
                    : "手动 API 地址无效，请输入合法的 http:// 或 https:// 控制器地址（端口 1–65535）"
                return
            }
        }
        // 锁定本次测试的档案、实际解析地址、端口、模式、密钥、初始授权态与单调请求编号，任何参数或识别地址变动立即作废在途测试
        testRequestGeneration &+= 1
        let reqGen = testRequestGeneration
        let targetLocation = selectedLocation
        let testedAutoMode = autoDiscoverAPI
        let testedPortText = apiPortText
        let testedManualURL = apiBaseURL
        let base = OpenClashClient.normalizeControllerURL(effectiveTestBaseURL)
        let sec = secret
        let isManual = !autoDiscoverAPI
        let initialConfirmed = draftMatchingConfirmedEndpointURL

        testTask?.cancel()
        if base.isEmpty {
            isTesting = false
            testResultSuccess = false
            testResultMessage = isManual ? "手动 API 地址无效" : "暂未识别到可用内网控制器地址"
            return
        }
        isTesting = true
        testResultMessage = nil
        testTask = Task {
            let finishIfCurrentGeneration: () async -> Void = {
                await MainActor.run {
                    if self.testRequestGeneration == reqGen {
                        self.isTesting = false
                        self.testTask = nil
                    }
                }
            }
            let matchesCurrentForm: @MainActor () -> Bool = {
                guard self.testRequestGeneration == reqGen
                    && self.selectedLocation == targetLocation
                    && self.autoDiscoverAPI == testedAutoMode
                    && self.apiPortText == testedPortText
                    && self.apiBaseURL == testedManualURL
                    && self.secret == sec
                    && self.loadedControllerSignature == signature
                    && OpenClashClient.normalizeControllerURL(self.effectiveTestBaseURL) == base else { return false }
                guard self.appState.verifyControllerBinding(location: targetLocation, signature: signature, requireActive: false) else {
                    self.invalidateConnectionTestState()
                    self.testResultMessage = Self.reloadMessage
                    return false
                }
                return true
            }
            do {
                let probe = await appState.client.probeControllerIdentity(baseURL: base)
                let stillValidBeforeAuth = await MainActor.run { matchesCurrentForm() }
                guard stillValidBeforeAuth else {
                    await finishIfCurrentGeneration()
                    return
                }

                var isAuthorized = isManual || (!initialConfirmed.isEmpty && initialConfirmed == base)
                if case .requiresClashAuth = probe, !sec.isEmpty, !isAuthorized {
                    let approved = await MainActor.run { () -> Bool in
                        guard matchesCurrentForm() else { return false }
                        return self.requestEndpointAuthConfirmation(baseURL: base, locationName: targetLocation)
                    }
                    let stillValidAfterModal = await MainActor.run { matchesCurrentForm() }
                    guard stillValidAfterModal else {
                        await finishIfCurrentGeneration()
                        return
                    }
                    guard approved else {
                        await MainActor.run {
                            guard matchesCurrentForm() else { return }
                            self.testResultSuccess = false
                            self.testResultMessage = "已取消向未授信地址发送密钥"
                        }
                        await finishIfCurrentGeneration()
                        return
                    }
                    isAuthorized = true
                    await MainActor.run {
                        guard matchesCurrentForm() else { return }
                        self.confirmedEndpointURL = base
                    }
                }

                let stillValidBeforeSend = await MainActor.run { matchesCurrentForm() }
                guard stillValidBeforeSend else {
                    await finishIfCurrentGeneration()
                    return
                }

                let confirmedNow = isAuthorized
                let (target, ver) = try await appState.client.connectAuthorizedTarget(
                    baseURL: base,
                    authorizeSecretBeforeSend: { normalizedURL in
                        try Task.checkCancellation()
                        return try await MainActor.run {
                            try Task.checkCancellation()
                            guard matchesCurrentForm() else {
                                throw CancellationError()
                            }
                            let allowed = isManual || (confirmedNow && self.draftMatchingConfirmedEndpointURL == normalizedURL)
                            guard allowed else {
                                throw OpenClashAPIError.unauthorizedEndpoint(normalizedURL)
                            }
                            guard !sec.isEmpty else {
                                throw OpenClashAPIError.httpError(401, "")
                            }
                            return sec
                        }
                    },
                    isStillAuthorized: {
                        if Task.isCancelled { return false }
                        return await MainActor.run {
                            !Task.isCancelled && matchesCurrentForm()
                        }
                    }
                )
                let res = try await appState.client.fetchProxies(target: target)
                await MainActor.run {
                    guard matchesCurrentForm() else { return }
                    self.fetchedGroups = res.orderedGroups
                    self.hasTestedGroupsForDraft = true
                    self.testResultSuccess = true
                    let authNote = target.requiresAuth ? "已授信认证" : "免密钥连接"
                    self.testResultMessage = "连接成功（\(ver)，\(authNote)，发现 \(res.orderedGroups.count) 个分流组）"
                }
                await finishIfCurrentGeneration()
            } catch {
                if !(error is CancellationError) {
                    await MainActor.run {
                        guard matchesCurrentForm() else { return }
                        self.testResultSuccess = false
                        self.testResultMessage = error.localizedDescription
                    }
                }
                await finishIfCurrentGeneration()
            }
        }
    }
}
