import Foundation
import SwiftUI

enum HealthStatus: String, Codable {
    case healthy    // < 300ms
    case slow       // 300 - 800ms
    case error      // timeout / unreachable / > 2000ms
    case standby    // 未配置 / 待机
    case offline    // 离开局域网 / 无法连接
    case direct     // DIRECT / REJECT

    var color: Color {
        switch self {
        case .healthy: return Color(red: 0.19, green: 0.82, blue: 0.35)
        case .slow: return Color(red: 1.0, green: 0.72, blue: 0.16)
        case .error: return Color(red: 1.0, green: 0.27, blue: 0.23)
        case .standby: return Color.secondary.opacity(0.65)
        case .offline: return Color.secondary
        case .direct: return Color(red: 0.25, green: 0.62, blue: 1.0)
        }
    }

    var label: String {
        switch self {
        case .healthy: return "健康"
        case .slow: return "偏慢"
        case .error: return "异常"
        case .standby: return "待机"
        case .offline: return "离线"
        case .direct: return "直连"
        }
    }
}

struct LocationProfile: Codable, Identifiable, Equatable {
    var id: String { locationName }
    var locationName: String
    var enabled: Bool
    var autoDiscoverAPI: Bool
    var apiPort: Int
    var apiBaseURL: String
    var pinnedGroups: [String]
    var statusBarGroups: [String]
    var customCandidateOrders: [String: [String]]
    var dashboardPath: String
    var testURL: String

    init(
        locationName: String,
        enabled: Bool,
        autoDiscoverAPI: Bool = true,
        apiPort: Int = 9090,
        apiBaseURL: String = "",
        pinnedGroups: [String] = [],
        statusBarGroups: [String] = [],
        customCandidateOrders: [String: [String]] = [:],
        dashboardPath: String = "/cgi-bin/luci/admin/services/openclash",
        testURL: String = "http://www.gstatic.com/generate_204"
    ) {
        self.locationName = locationName
        self.enabled = enabled
        self.autoDiscoverAPI = autoDiscoverAPI
        self.apiPort = apiPort
        self.apiBaseURL = apiBaseURL
        self.pinnedGroups = pinnedGroups
        self.statusBarGroups = statusBarGroups
        self.customCandidateOrders = customCandidateOrders
        self.dashboardPath = dashboardPath
        self.testURL = testURL
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        locationName = try c.decode(String.self, forKey: .locationName)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        autoDiscoverAPI = try c.decodeIfPresent(Bool.self, forKey: .autoDiscoverAPI) ?? true
        apiPort = try c.decodeIfPresent(Int.self, forKey: .apiPort) ?? 9090
        apiBaseURL = try c.decodeIfPresent(String.self, forKey: .apiBaseURL) ?? ""
        pinnedGroups = try c.decodeIfPresent([String].self, forKey: .pinnedGroups) ?? []
        statusBarGroups = try c.decodeIfPresent([String].self, forKey: .statusBarGroups) ?? []
        customCandidateOrders = try c.decodeIfPresent([String: [String]].self, forKey: .customCandidateOrders) ?? [:]
        dashboardPath = try c.decodeIfPresent(String.self, forKey: .dashboardPath) ?? "/cgi-bin/luci/admin/services/openclash"
        testURL = try c.decodeIfPresent(String.self, forKey: .testURL) ?? "http://www.gstatic.com/generate_204"
    }

    static func defaultProfile(for locationName: String) -> LocationProfile {
        return LocationProfile(
            locationName: locationName,
            enabled: true,
            autoDiscoverAPI: true,
            apiPort: 9090,
            apiBaseURL: "",
            pinnedGroups: [],
            statusBarGroups: [],
            testURL: "http://www.gstatic.com/generate_204"
        )
    }
}

struct WindowFrameConfig: Codable, Equatable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double
}

struct AppConfig: Codable, Equatable {
    var followSystemLocation: Bool = true
    var manualLocationName: String? = nil
    var profiles: [String: LocationProfile] = [:]
    var priorityKeywords: [String] = []
    var regionOrder: [String] = ["SG", "HK", "US", "JP", "TW"]
    var refreshIntervalSeconds: Int = 10
    var enableIPPurityCheck: Bool = true
    var lockWidgetPosition: Bool = false
    var widgetFrame: WindowFrameConfig? = nil
    var showDesktopWidget: Bool = false

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        followSystemLocation = try c.decodeIfPresent(Bool.self, forKey: .followSystemLocation) ?? true
        manualLocationName = try c.decodeIfPresent(String.self, forKey: .manualLocationName)
        profiles = try c.decodeIfPresent([String: LocationProfile].self, forKey: .profiles) ?? [:]
        priorityKeywords = try c.decodeIfPresent([String].self, forKey: .priorityKeywords) ?? []
        regionOrder = try c.decodeIfPresent([String].self, forKey: .regionOrder) ?? ["SG", "HK", "US", "JP", "TW"]
        refreshIntervalSeconds = try c.decodeIfPresent(Int.self, forKey: .refreshIntervalSeconds) ?? 10
        enableIPPurityCheck = try c.decodeIfPresent(Bool.self, forKey: .enableIPPurityCheck) ?? true
        lockWidgetPosition = try c.decodeIfPresent(Bool.self, forKey: .lockWidgetPosition) ?? false
        widgetFrame = try c.decodeIfPresent(WindowFrameConfig.self, forKey: .widgetFrame)
        showDesktopWidget = try c.decodeIfPresent(Bool.self, forKey: .showDesktopWidget) ?? false
    }
}

struct ProxyNodeInfo: Identifiable, Equatable {
    var id: String { name }
    let name: String
    let type: String
    let now: String?
    let all: [String]
    let lastDelay: Int?

    var isGroup: Bool { !all.isEmpty }
    var isAutoTestGroup: Bool {
        let lower = type.lowercased()
        return lower == "urltest" || lower == "smart" || lower == "fallback" || lower == "loadbalance"
    }
    var isSelectableGroup: Bool {
        let lower = type.lowercased()
        return lower == "selector" || lower == "fallback" || lower == "urltest" || lower == "loadbalance" || lower == "smart"
    }
}

struct RuleGroupDisplay: Identifiable, Equatable {
    var id: String { groupName }
    let groupName: String
    let selectedChild: String
    let resolvedLeaf: String
    let isNested: Bool
    let delayMs: Int?
    let status: HealthStatus
    let candidates: [String]
    let groupType: String

    var displaySubtitle: String {
        if isNested && resolvedLeaf != selectedChild {
            return "\(selectedChild) · \(resolvedLeaf)"
        }
        return selectedChild
    }

    var delayText: String {
        let upper = resolvedLeaf.uppercased()
        if upper == "DIRECT" { return "直连" }
        if upper == "REJECT" || upper == "REJECT-DROP" { return "拦截" }
        if let ms = delayMs, ms > 0 {
            return "\(ms) ms"
        }
        switch status {
        case .error: return "超时"
        case .offline: return "离线"
        case .standby: return "--"
        default: return "测速中"
        }
    }
}

enum InterfaceKind: String {
    case wifi = "Wi-Fi"
    case wired = "有线"
    case other = "其他"
}

struct NetworkInterfaceDiag: Identifiable, Equatable {
    var id: String { "\(serviceName)-\(device)" }
    let serviceName: String
    let hardwarePort: String
    let device: String
    let kind: InterfaceKind
    let isActive: Bool
    let ipAddress: String?
    let router: String?
    let manualDNS: [String]
    let effectiveDNS: [String]
    let isDefaultRouteInterface: Bool

    var dnsMissing: Bool {
        isActive && effectiveDNS.isEmpty
    }

    var routerMissing: Bool {
        isActive && (router == nil || router?.isEmpty == true)
    }
}

enum NetworkDiagSeverity: Equatable {
    case ok
    case warning
    case critical
}

struct NetworkDiagnostics: Equatable {
    let timestamp: Date
    let currentLocation: String
    let allLocations: [String]
    let defaultGateway: String?
    let defaultInterface: String?
    let globalDNSServers: [String]
    let interfaces: [NetworkInterfaceDiag]
    let issues: [String]
    let severity: NetworkDiagSeverity

    var hasDNSMissing: Bool {
        globalDNSServers.isEmpty || interfaces.contains(where: { $0.dnsMissing })
    }

    var activeInterfaces: [NetworkInterfaceDiag] {
        interfaces.filter { $0.isActive }
    }

    var summaryLine: String {
        let ifacePart: String
        if let def = interfaces.first(where: { $0.isDefaultRouteInterface }) {
            ifacePart = "\(def.kind.rawValue) \(def.device)"
        } else if let dev = defaultInterface {
            ifacePart = dev
        } else {
            ifacePart = "无默认路由"
        }
        let gwPart = defaultGateway ?? "无网关"
        let dnsPart = globalDNSServers.first ?? "DNS 丢失"
        if let gw = defaultGateway, let dns = globalDNSServers.first, gw == dns {
            return "\(ifacePart) · GW/DNS \(gw)"
        }
        return "\(ifacePart) · GW \(gwPart) · DNS \(dnsPart)"
    }

    static let empty = NetworkDiagnostics(
        timestamp: Date(),
        currentLocation: "检测中",
        allLocations: [],
        defaultGateway: nil,
        defaultInterface: nil,
        globalDNSServers: [],
        interfaces: [],
        issues: [],
        severity: .ok
    )
}
