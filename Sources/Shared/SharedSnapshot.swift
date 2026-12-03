import Darwin
import Foundation

public struct WidgetRuleItem: Codable, Identifiable, Equatable {
    public var id: String { groupName }
    public let groupName: String
    public let selectedChild: String
    public let resolvedLeaf: String
    public let isNested: Bool
    public let delayMs: Int?
    public let statusRaw: String
    public let quickCandidates: [String]

    public init(
        groupName: String,
        selectedChild: String,
        resolvedLeaf: String,
        isNested: Bool,
        delayMs: Int?,
        statusRaw: String,
        quickCandidates: [String]
    ) {
        self.groupName = groupName
        self.selectedChild = selectedChild
        self.resolvedLeaf = resolvedLeaf
        self.isNested = isNested
        self.delayMs = delayMs
        self.statusRaw = statusRaw
        self.quickCandidates = quickCandidates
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
        groups: [WidgetRuleItem]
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
