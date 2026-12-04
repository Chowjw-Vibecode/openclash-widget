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
        refreshIntervalSeconds = try c.decodeIfPresent(Int.self, forKey: .refreshIntervalSeconds) ?? 10
        enableIPPurityCheck = try c.decodeIfPresent(Bool.self, forKey: .enableIPPurityCheck) ?? true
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
