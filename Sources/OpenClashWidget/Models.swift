import Foundation
import SharedKit
import SwiftUI

struct LocationProfile: Codable, Identifiable, Equatable {
    var id: String { locationName }
    var locationName: String
    var enabled: Bool
    var autoDiscoverAPI: Bool
    var apiPort: Int
    var apiBaseURL: String
    /// 用户显式确认可发送 Secret 的控制器地址（自动发现开启时仅向该授信地址发送密钥）
    var authorizedAPIURL: String
    /// 指向 .secrets.json 中的版本化凭据键；nil 时兼容历史位置名键
    var secretKey: String?
    var pinnedGroups: [String]
    var statusBarGroups: [String]
    var customCandidateOrders: [String: [String]]
    var dashboardPath: String
    var testURL: String

    init(
        locationName: String,
        enabled: Bool = true,
        autoDiscoverAPI: Bool = true,
        apiPort: Int = 9090,
        apiBaseURL: String = "",
        authorizedAPIURL: String = "",
        secretKey: String? = nil,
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
        self.authorizedAPIURL = authorizedAPIURL
        self.secretKey = secretKey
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
        authorizedAPIURL = try c.decodeIfPresent(String.self, forKey: .authorizedAPIURL) ?? ""
        secretKey = try c.decodeIfPresent(String.self, forKey: .secretKey)
        pinnedGroups = try c.decodeIfPresent([String].self, forKey: .pinnedGroups) ?? []
        statusBarGroups = try c.decodeIfPresent([String].self, forKey: .statusBarGroups) ?? []
        customCandidateOrders = try c.decodeIfPresent([String: [String]].self, forKey: .customCandidateOrders) ?? [:]
        dashboardPath = try c.decodeIfPresent(String.self, forKey: .dashboardPath) ?? "/cgi-bin/luci/admin/services/openclash"
        testURL = try c.decodeIfPresent(String.self, forKey: .testURL) ?? "http://www.gstatic.com/generate_204"
    }
}

struct AppConfig: Codable, Equatable {
    var followSystemLocation: Bool = true
    var manualLocationName: String? = nil
    var profiles: [String: LocationProfile] = [:]
    var priorityKeywords: [String] = []
    var regionOrder: [String] = ["SG", "HK", "US", "JP", "TW"]
    var refreshIntervalSeconds: Int = 10
    var enableIPPurityCheck: Bool = true

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        followSystemLocation = try c.decodeIfPresent(Bool.self, forKey: .followSystemLocation) ?? true
        manualLocationName = try c.decodeIfPresent(String.self, forKey: .manualLocationName)
        profiles = try c.decodeIfPresent([String: LocationProfile].self, forKey: .profiles) ?? [:]
        priorityKeywords = try c.decodeIfPresent([String].self, forKey: .priorityKeywords) ?? []
        regionOrder = try c.decodeIfPresent([String].self, forKey: .regionOrder) ?? ["SG", "HK", "US", "JP", "TW"]
        let rawInterval = try c.decodeIfPresent(Int.self, forKey: .refreshIntervalSeconds) ?? 10
        refreshIntervalSeconds = min(3600, max(5, rawInterval))
        enableIPPurityCheck = try ConfigDecodingPolicy.decodeExistingPurityEnabled(from: c, forKey: .enableIPPurityCheck)
    }
}

struct RuleGroupDisplay: Identifiable, Equatable {
    var id: String { groupName }
    let groupName: String
    let selectedChild: String
    let resolvedLeaf: String
    let isNested: Bool
    var delayMs: Int?
    var status: HealthStatus
    var candidates: [String]
    let groupType: String

    var displaySubtitle: String {
        if isNested && resolvedLeaf != selectedChild {
            return "\(selectedChild) · \(resolvedLeaf)"
        }
        return selectedChild
    }

    var delayText: String {
        ProxyLogic.delayBadgeText(
            leafName: resolvedLeaf,
            delayMs: delayMs,
            status: status,
            untestedPlaceholder: "测速中"
        )
    }
}

enum InterfaceKind: String {
    case wifi = "Wi-Fi"
    case wired = "有线"
}

struct NetworkInterfaceDiag: Identifiable, Equatable {
    var id: String { "\(serviceName)-\(device)" }
    let serviceName: String
    let hardwarePort: String
    let device: String
    let kind: InterfaceKind
    let isActive: Bool
    let hasIPv4Address: Bool
    let ipAddress: String?
    let router: String?
    let manualDNS: [String]
    let effectiveDNS: [String]
    let isDefaultRouteInterface: Bool

    var dnsMissing: Bool {
        isActive && effectiveDNS.isEmpty
    }

    var routerMissing: Bool {
        // 纯 IPv6 活跃网卡没有 IPv4 Router 字段，不应误报缺少网关
        isActive && hasIPv4Address && (router == nil || router?.isEmpty == true)
    }
}

enum RouteCheckState: Equatable {
    case notChecked
    case hasRoute
    case confirmedNoRoute
    case failed
}

enum DNSCheckState: Equatable {
    case notChecked
    case ok
    case failed
}

struct NetworkDiagnostics: Equatable {
    let timestamp: Date
    let currentLocation: String
    let allLocations: [String]
    let defaultGateway: String?
    let defaultInterface: String?
    let globalDNSServers: [String]
    let dnsCheckState: DNSCheckState
    let routeCheckState: RouteCheckState
    let hasIPv6DefaultRoute: Bool
    let interfaces: [NetworkInterfaceDiag]
    let issues: [String]
    let severity: NetworkDiagSeverity

    var dnsCheckSucceeded: Bool { dnsCheckState == .ok }

    var hasDNSMissing: Bool {
        dnsCheckState == .ok && (globalDNSServers.isEmpty || interfaces.contains(where: { $0.dnsMissing }))
    }

    var activeInterfaces: [NetworkInterfaceDiag] {
        interfaces.filter { $0.isActive }
    }

    var summaryLine: String {
        if routeCheckState == .notChecked && dnsCheckState == .notChecked {
            return "正在检测网络状态..."
        }
        let ifacePart: String
        if let def = interfaces.first(where: { $0.isDefaultRouteInterface }) {
            ifacePart = "\(def.kind.rawValue) \(def.device)"
        } else if let dev = defaultInterface {
            ifacePart = dev
        } else if routeCheckState == .failed {
            ifacePart = "路由采集失败"
        } else if routeCheckState == .notChecked {
            ifacePart = "路由检测中"
        } else {
            ifacePart = "无默认路由"
        }
        let gwPart: String
        if routeCheckState == .failed {
            gwPart = "采集失败"
        } else if routeCheckState == .notChecked {
            gwPart = "检测中"
        } else if let gw = defaultGateway {
            gwPart = gw
        } else if hasIPv6DefaultRoute {
            gwPart = "IPv6"
        } else {
            gwPart = "无网关"
        }
        let dnsPart: String
        switch dnsCheckState {
        case .notChecked:
            dnsPart = "检测中"
        case .failed:
            dnsPart = "采集失败"
        case .ok:
            dnsPart = globalDNSServers.first ?? "DNS 丢失"
        }
        if let gw = defaultGateway, dnsCheckState == .ok, let dns = globalDNSServers.first, gw == dns {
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
        dnsCheckState: .notChecked,
        routeCheckState: .notChecked,
        hasIPv6DefaultRoute: false,
        interfaces: [],
        issues: [],
        severity: .ok
    )
}
