import Darwin
import Foundation

public struct IPPurityInfo: Codable, Equatable, Sendable {
    public let ip: String
    public let countryCode: String
    public let city: String
    public let isp: String
    public let asn: String
    public let ispType: String       // "住宅宽带 (ISP)" | "移动网络 (Mobile)" | "机房托管 (Hosting)" | "商业网络 (Business)"
    public let riskFlags: [String]   // 例如 ["代理/VPN", "机房托管", "高滥用风险", "Tor出口"]
    public let levelRaw: String      // "clean" | "hosting" | "risk"
    public let checkedAt: Date
    public let riskVerified: Bool    // false 表示仅基于 ASN/ISP 归属判定，未获取到代理/滥用风险库响应

    public init(
        ip: String,
        countryCode: String,
        city: String,
        isp: String,
        asn: String = "",
        ispType: String = "",
        riskFlags: [String] = [],
        levelRaw: String,
        checkedAt: Date,
        riskVerified: Bool = true
    ) {
        self.ip = ip
        self.countryCode = countryCode
        self.city = city
        self.isp = isp
        self.asn = asn
        self.ispType = ispType
        self.riskFlags = riskFlags
        self.levelRaw = levelRaw
        self.checkedAt = checkedAt
        self.riskVerified = riskVerified
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ip = try c.decodeIfPresent(String.self, forKey: .ip) ?? ""
        countryCode = try c.decodeIfPresent(String.self, forKey: .countryCode) ?? ""
        city = try c.decodeIfPresent(String.self, forKey: .city) ?? ""
        isp = try c.decodeIfPresent(String.self, forKey: .isp) ?? ""
        asn = try c.decodeIfPresent(String.self, forKey: .asn) ?? ""
        ispType = try c.decodeIfPresent(String.self, forKey: .ispType) ?? ""
        riskFlags = try c.decodeIfPresent([String].self, forKey: .riskFlags) ?? []
        levelRaw = try c.decodeIfPresent(String.self, forKey: .levelRaw) ?? "clean"
        // 缺失 checkedAt 时按过期（distantPast）处理，绝不赋予当前时间延长有效期
        checkedAt = try c.decodeIfPresent(Date.self, forKey: .checkedAt) ?? .distantPast
        // 历史或残缺快照缺失 riskVerified 字段时按未核验处理，绝不默认宣称“已核验纯净”
        riskVerified = try c.decodeIfPresent(Bool.self, forKey: .riskVerified) ?? false
    }

    public var levelLabel: String {
        if !riskVerified && levelRaw == "clean" {
            return "未核验"
        }
        switch levelRaw {
        case "clean":
            if ispType.contains("移动") { return "移动" }
            if ispType.contains("商业") { return "商业" }
            if ispType.contains("教育") { return "教育" }
            return "住宅"
        case "hosting": return "机房"
        case "risk", "proxy": return "风险"
        default: return "未知"
        }
    }

    /// 15 分钟内未成功刷新或发生系统时间回拨（age < 0）均视为核验结果过期，避免长期展示陈旧“无风险”结论
    public func isExpired(referenceDate: Date = Date(), ttl: TimeInterval = 900) -> Bool {
        let age = referenceDate.timeIntervalSince(checkedAt)
        return age < 0 || age >= ttl
    }

    public var shortISPName: String {
        let stopWords: Set<String> = ["ltd", "ltd.", "limited", "inc", "inc.", "pte", "pte.", "llc", "corp", "corp.", "co", "co.", "networks", "network", "internet", "communications", "telecom", "technology", "technologies", "group", "holdings"]
        let raw = isp.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return "" }
        let parts = raw.split(whereSeparator: { $0 == " " || $0 == "," }).map(String.init)
        let meaningful = parts.filter { !stopWords.contains($0.lowercased()) }
        let pick = (meaningful.first ?? parts.first ?? "")
        if pick.count > 10 {
            return String(pick.prefix(10))
        }
        return pick
    }

    public var shortBadgeText: String {
        countryCode.isEmpty ? levelLabel : "\(levelLabel)·\(countryCode)"
    }

    public var richBadgeText: String {
        var segs: [String] = []
        if levelRaw == "risk" || levelRaw == "proxy" {
            let primaryRisk = riskFlags.first ?? "风险"
            let compactRisk = primaryRisk
                .replacingOccurrences(of: "代理/VPN", with: "代理")
                .replacingOccurrences(of: "高滥用风险", with: "滥用")
                .replacingOccurrences(of: "Tor出口", with: "Tor")
            segs.append("风险·\(compactRisk)")
        } else {
            segs.append(levelLabel)
        }
        if !countryCode.isEmpty { segs.append(countryCode) }
        let ispShort = shortISPName
        if !ispShort.isEmpty { segs.append(ispShort) }
        return segs.joined(separator: "·")
    }
}

public struct WidgetRuleItem: Codable, Identifiable, Equatable, Sendable {
    public var id: String { groupName }
    public let groupName: String
    public let selectedChild: String
    public let resolvedLeaf: String
    public let isNested: Bool
    public let delayMs: Int?
    public let statusRaw: String
    public let quickCandidates: [String]
    public let ipPurity: IPPurityInfo?

    public init(
        groupName: String,
        selectedChild: String,
        resolvedLeaf: String,
        isNested: Bool,
        delayMs: Int?,
        statusRaw: String,
        quickCandidates: [String],
        ipPurity: IPPurityInfo? = nil
    ) {
        self.groupName = groupName
        self.selectedChild = selectedChild
        self.resolvedLeaf = resolvedLeaf
        self.isNested = isNested
        self.delayMs = delayMs
        self.statusRaw = statusRaw
        self.quickCandidates = quickCandidates
        self.ipPurity = ipPurity
    }

    public var displaySubtitle: String {
        if isNested && resolvedLeaf != selectedChild {
            return "\(selectedChild) · \(resolvedLeaf)"
        }
        return selectedChild
    }

    public var delayText: String {
        ProxyLogic.delayBadgeText(
            leafName: resolvedLeaf,
            delayMs: delayMs,
            status: HealthStatus.fromRaw(statusRaw),
            untestedPlaceholder: "..."
        )
    }

    public func isSubstantiallyEqual(to other: WidgetRuleItem) -> Bool {
        guard groupName == other.groupName,
              selectedChild == other.selectedChild,
              resolvedLeaf == other.resolvedLeaf,
              isNested == other.isNested,
              statusRaw == other.statusRaw,
              quickCandidates == other.quickCandidates,
              ipPurity?.ip == other.ipPurity?.ip,
              ipPurity?.levelRaw == other.ipPurity?.levelRaw,
              ipPurity?.riskFlags == other.ipPurity?.riskFlags,
              ipPurity?.riskVerified == other.ipPurity?.riskVerified else {
            return false
        }
        switch (delayMs, other.delayMs) {
        case (nil, nil):
            return true
        case let (lhs?, rhs?):
            return abs(lhs - rhs) < 15
        default:
            return false
        }
    }
}

public struct WidgetSnapshot: Codable, Equatable, Sendable {
    public let updatedAt: Date
    public let activeLocation: String
    public let systemLocation: String
    public let followSystemLocation: Bool
    public let resolvedAPIURL: String?
    public let kernelVersion: String?
    public let overallStatusRaw: String
    public let lastError: String?
    public let networkSummary: String
    public let diagSeverityRaw: String // "ok" | "warning" | "critical"
    public let hasDNSMissing: Bool
    public let issues: [String]
    public let groups: [WidgetRuleItem]
    public let actionToken: String

    public init(
        updatedAt: Date,
        activeLocation: String,
        systemLocation: String,
        followSystemLocation: Bool,
        resolvedAPIURL: String?,
        kernelVersion: String?,
        overallStatusRaw: String,
        lastError: String?,
        networkSummary: String,
        diagSeverityRaw: String,
        hasDNSMissing: Bool,
        issues: [String],
        groups: [WidgetRuleItem],
        actionToken: String = ""
    ) {
        self.updatedAt = updatedAt
        self.activeLocation = activeLocation
        self.systemLocation = systemLocation
        self.followSystemLocation = followSystemLocation
        self.resolvedAPIURL = resolvedAPIURL
        self.kernelVersion = kernelVersion
        self.overallStatusRaw = overallStatusRaw
        self.lastError = lastError
        self.networkSummary = networkSummary
        self.diagSeverityRaw = diagSeverityRaw
        self.hasDNSMissing = hasDNSMissing
        self.issues = issues
        self.groups = groups
        self.actionToken = actionToken
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // 缺失 updatedAt 字段时按已过期（distantPast）处理，绝不赋予当前时间导致每次重读反复刷新有效期
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? .distantPast
        activeLocation = try c.decodeIfPresent(String.self, forKey: .activeLocation) ?? ""
        systemLocation = try c.decodeIfPresent(String.self, forKey: .systemLocation) ?? ""
        followSystemLocation = try c.decodeIfPresent(Bool.self, forKey: .followSystemLocation) ?? true
        if let rawURL = try c.decodeIfPresent(String.self, forKey: .resolvedAPIURL) {
            let cleanURL = ProxyLogic.normalizeControllerURL(rawURL)
            resolvedAPIURL = cleanURL.isEmpty ? nil : cleanURL
        } else {
            resolvedAPIURL = nil
        }
        kernelVersion = try c.decodeIfPresent(String.self, forKey: .kernelVersion)
        overallStatusRaw = try c.decodeIfPresent(String.self, forKey: .overallStatusRaw) ?? "standby"
        let rawError = try c.decodeIfPresent(String.self, forKey: .lastError)
        lastError = ProxyLogic.sanitizeSnapshotErrorMessage(rawError)
        networkSummary = try c.decodeIfPresent(String.self, forKey: .networkSummary) ?? ""
        diagSeverityRaw = try c.decodeIfPresent(String.self, forKey: .diagSeverityRaw) ?? "ok"
        hasDNSMissing = try c.decodeIfPresent(Bool.self, forKey: .hasDNSMissing) ?? false
        issues = try c.decodeIfPresent([String].self, forKey: .issues) ?? []
        groups = try c.decodeIfPresent([WidgetRuleItem].self, forKey: .groups) ?? []
        actionToken = try c.decodeIfPresent(String.self, forKey: .actionToken) ?? ""
    }

    /// 判定快照在给定参考时间是否已过期或时间异常：
    /// - 超过 staleThreshold（默认 180 秒）未更新（含缺失 updatedAt 回退为 distantPast）视为过期；
    /// - 快照时间戳超前当前时间超过 maxFutureSkew（默认 60 秒，如系统时钟回拨或伪造未来时间）同样按过期处理，防止长期维持“在线”。
    public func isStale(
        at referenceDate: Date = Date(),
        staleThreshold: TimeInterval = 180,
        maxFutureSkew: TimeInterval = 60
    ) -> Bool {
        let age = referenceDate.timeIntervalSince(updatedAt)
        return age > staleThreshold || age < -maxFutureSkew
    }

    public func isSubstantiallyEqual(to other: WidgetSnapshot) -> Bool {
        guard activeLocation == other.activeLocation,
              systemLocation == other.systemLocation,
              followSystemLocation == other.followSystemLocation,
              resolvedAPIURL == other.resolvedAPIURL,
              kernelVersion == other.kernelVersion,
              overallStatusRaw == other.overallStatusRaw,
              lastError == other.lastError,
              networkSummary == other.networkSummary,
              diagSeverityRaw == other.diagSeverityRaw,
              hasDNSMissing == other.hasDNSMissing,
              issues == other.issues,
              actionToken == other.actionToken,
              groups.count == other.groups.count else {
            return false
        }
        return zip(groups, other.groups).allSatisfy { $0.isSubstantiallyEqual(to: $1) }
    }

    /// 真实运行中快照缺失或损坏时使用的中性空状态（绝不展示示例健康状态或示例网关）
    public static let emptyNeutral = WidgetSnapshot(
        updatedAt: Date(),
        activeLocation: "未连接",
        systemLocation: "未连接",
        followSystemLocation: true,
        resolvedAPIURL: nil,
        kernelVersion: nil,
        overallStatusRaw: "standby",
        lastError: nil,
        networkSummary: "等待宿主应用同步...",
        diagSeverityRaw: "ok",
        hasDNSMissing: false,
        issues: [],
        groups: [],
        actionToken: ""
    )

    public static let placeholder = WidgetSnapshot(
        updatedAt: Date(),
        activeLocation: "软路由",
        systemLocation: "软路由",
        followSystemLocation: true,
        resolvedAPIURL: "http://192.168.1.2:9090",
        kernelVersion: "Mihomo",
        overallStatusRaw: "healthy",
        lastError: nil,
        networkSummary: "有线 en0 · GW/DNS 192.168.1.2",
        diagSeverityRaw: "ok",
        hasDNSMissing: false,
        issues: [],
        groups: [
            WidgetRuleItem(
                groupName: "节点选择",
                selectedChild: "香港-01",
                resolvedLeaf: "香港-01",
                isNested: false,
                delayMs: 42,
                statusRaw: "healthy",
                quickCandidates: ["自动选择", "香港-01", "日本-01"]
            ),
            WidgetRuleItem(
                groupName: "AI 服务",
                selectedChild: "美国-01",
                resolvedLeaf: "美国-01",
                isNested: false,
                delayMs: 168,
                statusRaw: "healthy",
                quickCandidates: ["美国-01", "日本-01", "新加坡-01"]
            )
        ]
    )
}

public enum SharedPaths {
    public static func realUserHomeDirectory() -> URL {
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
            return URL(fileURLWithPath: String(cString: dir), isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    public static var appSupportDirectory: URL {
        realUserHomeDirectory()
            .appendingPathComponent("Library/Application Support/OpenClashWidget", isDirectory: true)
    }

    /// 独立只读共享子目录，仅存放供沙盒 WidgetKit 扩展读取的 snapshot.json，与宿主配置和密钥完全物理隔离
    public static var widgetSharedDirectory: URL {
        appSupportDirectory.appendingPathComponent("WidgetShared", isDirectory: true)
    }
}

public enum SnapshotLoadResult: Sendable {
    case loaded(WidgetSnapshot)
    case missing
    case failed(String)
}

public enum SharedSnapshotStore {
    public static var snapshotURL: URL {
        SharedPaths.widgetSharedDirectory.appendingPathComponent("snapshot.json")
    }

    @discardableResult
    public static func save(_ snapshot: WidgetSnapshot) -> Bool {
        let url = snapshotURL
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(snapshot)
            guard data.count <= maxManagedJSONFileBytes else {
                return false
            }
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    public static func loadResult() -> SnapshotLoadResult {
        let url = snapshotURL
        switch readSingleLinkRegularFile(at: url) {
        case .failure(.missing):
            return .missing
        case .failure(.notSingleLinkRegularFile):
            return .failed("快照路径不是普通单链接文件")
        case .failure(.insecurePermissions(let err)):
            return .failed("快照文件权限异常 (errno=\(err))")
        case .failure(.openFailed(let err)), .failure(.readFailed(let err)):
            return .failed("读取快照失败 (errno=\(err))")
        case .failure(.tooLarge):
            return .failed("快照文件体积超限")
        case .success(let data):
            do {
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                let snap = try decoder.decode(WidgetSnapshot.self, from: data)
                return .loaded(snap)
            } catch {
                return .failed(error.localizedDescription)
            }
        }
    }

    public static func load() -> WidgetSnapshot? {
        if case .loaded(let snap) = loadResult() {
            return snap
        }
        return nil
    }

    // MARK: - URL Scheme Helpers

    public static func selectURL(group: String, node: String, token: String = "") -> URL {
        var comps = URLComponents()
        comps.scheme = "openclashwidget"
        comps.host = "select"
        var items = [
            URLQueryItem(name: "group", value: group),
            URLQueryItem(name: "node", value: node)
        ]
        if !token.isEmpty {
            items.append(URLQueryItem(name: "token", value: token))
        }
        comps.queryItems = items
        return comps.url ?? openMenuURL
    }

    public static func openGroupURL(group: String) -> URL {
        var comps = URLComponents()
        comps.scheme = "openclashwidget"
        comps.host = "group"
        comps.queryItems = [URLQueryItem(name: "name", value: group)]
        return comps.url ?? openMenuURL
    }

    public static func refreshURL(token: String = "") -> URL {
        var comps = URLComponents()
        comps.scheme = "openclashwidget"
        comps.host = "refresh"
        if !token.isEmpty {
            comps.queryItems = [URLQueryItem(name: "token", value: token)]
        }
        return comps.url ?? URL(string: "openclashwidget://refresh")!
    }

    public static var settingsURL: URL { URL(string: "openclashwidget://settings")! }
    public static var openMenuURL: URL { URL(string: "openclashwidget://open-menu")! }
}
