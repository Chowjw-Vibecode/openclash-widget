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
    @State private var testResultMessage: String? = nil
    @State private var testResultSuccess: Bool = false
    @State private var isTesting: Bool = false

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
    }

    private var allLocations: [String] {
        var set = Set(appState.diagnostics.allLocations)
        for key in appState.config.profiles.keys {
            set.insert(key)
        }
        return Array(set).sorted()
    }

    private var effectiveTestBaseURL: String {
        let port = Int(apiPortText.trimmingCharacters(in: .whitespaces)) ?? 9090
        let draft = LocationProfile(
            locationName: selectedLocation,
            enabled: enabled,
            autoDiscoverAPI: autoDiscoverAPI,
            apiPort: port,
            apiBaseURL: apiBaseURL.trimmingCharacters(in: .whitespacesAndNewlines),
            pinnedGroups: pinnedGroups,
            testURL: testURL
        )
        return appState.resolveAPIBaseURL(for: draft, diag: appState.diagnostics) ?? ""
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

                        if autoDiscoverAPI {
                            LabeledContent("控制端端口") {
                                HStack(spacing: 8) {
                                    TextField("9090", text: $apiPortText)
                                        .textFieldStyle(.roundedBorder)
                                        .frame(width: 80)
                                    Text("当前识别：\(effectiveTestBaseURL.isEmpty ? "暂无内网 DNS/网关" : effectiveTestBaseURL)")
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                        } else {
                            LabeledContent("手动 API 地址") {
                                TextField("http://192.168.1.2:9090", text: $apiBaseURL)
                                    .textFieldStyle(.roundedBorder)
                            }
                        }

                        LabeledContent("Secret 密钥") {
                            SecureField("如软路由设了密码请填入（仅本用户可读）", text: $secret)
                                .textFieldStyle(.roundedBorder)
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
                            .disabled(effectiveTestBaseURL.isEmpty || isTesting)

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
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: 6)], alignment: .leading, spacing: 6) {
                                ForEach(candidatePool, id: \.self) { group in
                                    let isPinned = pinnedGroups.contains(group)
                                    Button {
                                        if isPinned {
                                            pinnedGroups.removeAll { $0 == group }
                                        } else {
                                            pinnedGroups.append(group)
                                        }
                                    } label: {
                                        HStack(spacing: 5) {
                                            Image(systemName: isPinned ? "checkmark.square.fill" : "square")
                                                .foregroundStyle(isPinned ? Color.accentColor : .secondary)
                                            Text(group)
                                                .font(.system(size: 11.5))
                                                .lineLimit(1)
                                            Spacer()
                                        }
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 4)
                                        .background(Color.primary.opacity(isPinned ? 0.1 : 0.04), in: RoundedRectangle(cornerRadius: 6))
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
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
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: 6)], alignment: .leading, spacing: 6) {
                                ForEach(candidatePool, id: \.self) { group in
                                    let isSelected = statusBarGroups.contains(group)
                                    Button {
                                        if isSelected {
                                            statusBarGroups.removeAll { $0 == group }
                                        } else {
                                            statusBarGroups.append(group)
                                        }
                                    } label: {
                                        HStack(spacing: 5) {
                                            Image(systemName: isSelected ? "circle.inset.filled" : "circle")
                                                .foregroundStyle(isSelected ? HealthStatus.healthy.color : .secondary)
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
                    appState.config.enableIPPurityCheck = val
                    appState.saveConfig()
                    if val {
                        Task { await appState.refreshIPPurity(force: true) }
                    } else {
                        appState.publishWidgetSnapshot()
                    }
                }
            ))
            .toggleStyle(.checkbox)
            .help("每 5 分钟自动探测当前默认出口 IP 纯净度（纯净/机房/代理标记）")

            Toggle("额外悬浮窗", isOn: Binding(
                get: { appState.config.showDesktopWidget },
                set: { val in
                    appState.config.showDesktopWidget = val
                    appState.saveConfig()
                    NotificationCenter.default.post(name: .widgetVisibilityChanged, object: nil)
                }
            ))
            .toggleStyle(.checkbox)
            .help("默认使用 macOS 原生桌面小组件（桌面右键「编辑小组件」添加）；如需旧款桌面悬浮窗可勾选此项")

            Picker("刷新", selection: Binding(
                get: { appState.config.refreshIntervalSeconds },
                set: { val in
                    appState.config.refreshIntervalSeconds = val
                    appState.saveConfig()
                    appState.restartPollingLoop()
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
                    Task { await updateManager.checkForUpdates(presentAlertIfManual: false) }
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

    private var mergedCandidateGroups: [String] {
        if !fetchedGroups.isEmpty { return fetchedGroups }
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
        let p = appState.profile(for: location)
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
        secret = KeychainStore.loadSecret(for: location)
        fetchedGroups = (location == appState.activeLocationName) ? appState.orderedGroups : []
        testResultMessage = nil
    }

    private func movePinned(from index: Int, delta: Int) {
        let target = index + delta
        guard target >= 0 && target < pinnedGroups.count else { return }
        pinnedGroups.swapAt(index, target)
    }

    private func saveCurrentProfile() {
        let port = Int(apiPortText.trimmingCharacters(in: .whitespaces)) ?? 9090
        let existingCustomOrders = appState.profile(for: selectedLocation).customCandidateOrders
        let updated = LocationProfile(
            locationName: selectedLocation,
            enabled: enabled,
            autoDiscoverAPI: autoDiscoverAPI,
            apiPort: port,
            apiBaseURL: apiBaseURL.trimmingCharacters(in: .whitespacesAndNewlines),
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
        appState.config.priorityKeywords = keywords
        appState.config.regionOrder = regionOrder
        appState.updateProfile(updated, secret: secret)
        testResultSuccess = true
        testResultMessage = "已保存并同步到原生小组件"
    }

    private func testConnectionAndFetchGroups() {
        let base = effectiveTestBaseURL
        let sec = secret
        isTesting = true
        testResultMessage = nil
        Task {
            do {
                let ver = try await appState.client.fetchVersion(baseURL: base, secret: sec)
                let res = try await appState.client.fetchProxies(baseURL: base, secret: sec)
                await MainActor.run {
                    self.fetchedGroups = res.orderedGroups
                    self.testResultSuccess = true
                    self.testResultMessage = "连接成功（\(ver)，发现 \(res.orderedGroups.count) 个分流组）"
                    self.isTesting = false
                }
            } catch {
                await MainActor.run {
                    self.testResultSuccess = false
                    self.testResultMessage = error.localizedDescription
                    self.isTesting = false
                }
            }
        }
    }
}
