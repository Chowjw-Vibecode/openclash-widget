import Darwin
import Foundation

public struct IPPurityInfo: Codable, Equatable {
    public let ip: String
    public let countryCode: String
    public let city: String
    public let isp: String
    public let asn: String
    public let ispType: String       // "住宅宽带 (ISP)" | "移动网络 (Mobile)" | "机房托管 (Hosting)" | "商业网络 (Business)"
    public let riskFlags: [String]   // 例如 ["代理/VPN", "机房托管", "高滥用风险", "Tor出口"]
    public let levelRaw: String      // "clean" | "hosting" | "risk"
    public let checkedAt: Date

    public init(
        ip: String,
        countryCode: String,
        city: String,
        isp: String,
        asn: String = "",
        ispType: String = "",
        riskFlags: [String] = [],
        levelRaw: String,
        checkedAt: Date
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
        checkedAt = try c.decodeIfPresent(Date.self, forKey: .checkedAt) ?? Date()
    }

    public var levelLabel: String {
        switch levelRaw {
        case "clean":
            if ispType.contains("移动") { return "移动" }
            if ispType.contains("商业") { return "商业" }
            return "住宅"
        case "hosting": return "机房"
        case "risk", "proxy": return "风险"
        default: return "未知"
        }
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

    public var tooltipText: String {
        var parts: [String] = ["纯净度：\(levelLabel)"]
        if !ispType.isEmpty { parts.append("性质：\(ispType)") }
        if !asn.isEmpty { parts.append("ASN：\(asn)") }
        else if !isp.isEmpty { parts.append("运营商：\(isp)") }
        let riskText = riskFlags.isEmpty ? "无" : riskFlags.joined(separator: "、")
        parts.append("风险标记：\(riskText)")
        if !countryCode.isEmpty || !city.isEmpty {
            parts.append("归属：\([countryCode, city].filter { !$0.isEmpty }.joined(separator: " "))")
        }
        if !ip.isEmpty { parts.append("出口 IP：\(ip)") }
        parts.append("（点击立即复测）")
        return parts.joined(separator: "\n")
    }
}

public struct WidgetRuleItem: Codable, Identifiable, Equatable {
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
        let upper = resolvedLeaf.uppercased()
        if upper == "DIRECT" { return "直连" }
        if upper == "REJECT" || upper == "REJECT-DROP" { return "拦截" }
        if let ms = delayMs, ms > 0 { return "\(ms) ms" }
        switch statusRaw {
        case "error": return "超时"
        case "offline": return "离线"
        case "standby": return "--"
        default: return "..."
        }
    }
}

public struct WidgetSnapshot: Codable, Equatable {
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
    public let ipPurity: IPPurityInfo?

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
        ipPurity: IPPurityInfo? = nil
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
        self.ipPurity = ipPurity
    }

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
                quickCandidates: ["自动选择", "香港-01", "日本-01", "美国-01"]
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

public enum SharedSnapshotStore {
    public static func realUserHomeDirectory() -> URL {
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
            return URL(fileURLWithPath: String(cString: dir), isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    public static var snapshotURL: URL {
        realUserHomeDirectory()
            .appendingPathComponent("Library/Application Support/OpenClashWidget", isDirectory: true)
            .appendingPathComponent("snapshot.json")
    }

    public static func save(_ snapshot: WidgetSnapshot) {
        let url = snapshotURL
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(snapshot) {
            try? data.write(to: url, options: .atomic)
        }
    }

    public static func load() -> WidgetSnapshot? {
        let url = snapshotURL
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(WidgetSnapshot.self, from: data)
    }

    // MARK: - URL Scheme Helpers

    public static func selectURL(group: String, node: String) -> URL {
        var comps = URLComponents()
        comps.scheme = "openclashwidget"
        comps.host = "select"
        comps.queryItems = [
            URLQueryItem(name: "group", value: group),
            URLQueryItem(name: "node", value: node)
        ]
        return comps.url ?? URL(string: "openclashwidget://open-menu")!
    }

    public static func openGroupURL(group: String) -> URL {
        var comps = URLComponents()
        comps.scheme = "openclashwidget"
        comps.host = "group"
        comps.queryItems = [URLQueryItem(name: "name", value: group)]
        return comps.url ?? URL(string: "openclashwidget://open-menu")!
    }

    public static var refreshURL: URL { URL(string: "openclashwidget://refresh")! }
    public static var settingsURL: URL { URL(string: "openclashwidget://settings")! }
    public static var openMenuURL: URL { URL(string: "openclashwidget://open-menu")! }
}
