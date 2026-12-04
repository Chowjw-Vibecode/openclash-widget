import Foundation
import SwiftUI

public enum HealthStatus: String, Codable, Sendable {
    case healthy    // < 300ms
    case slow       // 300 - 800ms
    case error      // > 800ms 或超时/不可达
    case standby    // 未配置 / 待机
    case offline    // 离开局域网 / 无法连接
    case direct     // DIRECT / REJECT / PASS

    public var color: Color {
        switch self {
        case .healthy: return Color(red: 0.19, green: 0.82, blue: 0.35)
        case .slow: return Color(red: 1.0, green: 0.72, blue: 0.16)
        case .error: return Color(red: 1.0, green: 0.27, blue: 0.23)
        case .standby: return Color.secondary.opacity(0.65)
        case .offline: return Color.secondary
        case .direct: return Color(red: 0.25, green: 0.62, blue: 1.0)
        }
    }

    public var label: String {
        switch self {
        case .healthy: return "健康"
        case .slow: return "偏慢"
        case .error: return "异常"
        case .standby: return "待机"
        case .offline: return "离线"
        case .direct: return "直连"
        }
    }

    public var symbolName: String {
        switch self {
        case .healthy: return "checkmark.circle.fill"
        case .slow: return "exclamationmark.triangle.fill"
        case .error: return "xmark.octagon.fill"
        case .direct: return "arrow.right.circle"
        case .standby: return "moon.circle"
        case .offline: return "slash.circle"
        }
    }

    public static func fromRaw(_ raw: String) -> HealthStatus {
        HealthStatus(rawValue: raw) ?? .offline
    }
}

public enum NetworkDiagSeverity: String, Codable, Equatable, Sendable {
    case ok
    case warning
    case critical

    public var color: Color {
        switch self {
        case .critical: return HealthStatus.error.color
        case .warning: return HealthStatus.slow.color
        case .ok: return HealthStatus.healthy.color
        }
    }

    public var iconName: String {
        switch self {
        case .critical: return "xmark.octagon.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .ok: return "checkmark.shield.fill"
        }
    }

    public static func fromRaw(_ raw: String) -> NetworkDiagSeverity {
        NetworkDiagSeverity(rawValue: raw) ?? .ok
    }
}

public struct ProxyNodeInfo: Identifiable, Equatable, Sendable {
    public var id: String { name }
    public let name: String
    public let type: String
    public let now: String?
    public let all: [String]
    public let lastDelay: Int?

    public init(name: String, type: String, now: String?, all: [String], lastDelay: Int?) {
        self.name = name
        self.type = type
        self.now = now
        self.all = all
        self.lastDelay = lastDelay
    }

    public var isGroup: Bool { !all.isEmpty }
    public var isAutoTestGroup: Bool {
        let lower = type.lowercased()
        return lower == "urltest" || lower == "smart" || lower == "fallback" || lower == "loadbalance"
    }
    public var isSelectableGroup: Bool {
        let lower = type.lowercased()
        return lower == "selector" || lower == "fallback" || lower == "urltest" || lower == "loadbalance" || lower == "smart"
    }
}

public enum ProxyLogic {
    public static func isSpecialNode(_ name: String) -> Bool {
        let upper = name.uppercased()
        return upper == "DIRECT" || upper == "REJECT" || upper == "REJECT-DROP" || upper == "PASS"
    }

    public static func delayBadgeText(
        leafName: String,
        delayMs: Int?,
        status: HealthStatus,
        untestedPlaceholder: String = "..."
    ) -> String {
        let upper = leafName.uppercased()
        if upper == "DIRECT" { return "直连" }
        if upper == "REJECT" || upper == "REJECT-DROP" { return "拦截" }
        if upper == "PASS" { return "放行" }
        if let ms = delayMs, ms > 0 {
            return "\(ms) ms"
        }
        switch status {
        case .error: return "超时"
        case .offline: return "离线"
        case .standby: return "--"
        default: return untestedPlaceholder
        }
    }

    public static func evaluateHealth(for leafName: String, delayMs: Int?) -> HealthStatus {
        if isSpecialNode(leafName) {
            return .direct
        }
        guard let ms = delayMs, ms > 0 else {
            return .error
        }
        if ms < 300 {
            return .healthy
        } else if ms <= 800 {
            return .slow
        } else {
            return .error
        }
    }

    public static func resolveLeaf(
        for groupName: String,
        proxies: [String: ProxyNodeInfo]
    ) -> (selectedChild: String, leaf: String, testableTarget: String, isNested: Bool) {
        guard let root = proxies[groupName], let firstChild = root.now else {
            return ("--", "--", groupName, false)
        }
        var current = firstChild
        var lastKnownInProxies = proxies[firstChild] != nil ? firstChild : groupName
        var visited: Set<String> = [groupName, current]
        var depth = 0
        while depth < 8, let node = proxies[current], let next = node.now, !next.isEmpty {
            if visited.contains(next) { break }
            visited.insert(next)
            current = next
            if proxies[current] != nil {
                lastKnownInProxies = current
            }
            depth += 1
        }
        return (firstChild, current, lastKnownInProxies, depth > 0)
    }

    public static func sortCandidates(
        _ candidates: [String],
        proxies: [String: ProxyNodeInfo],
        priorityKeywords: [String] = [],
        regionOrder: [String] = ["SG", "HK", "US", "JP", "TW"],
        customOrder: [String] = []
    ) -> [String] {
        let normalizedKeywords = priorityKeywords
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() }
            .filter { !$0.isEmpty }

        func matchesPriority(_ name: String) -> Bool {
            guard !normalizedKeywords.isEmpty else { return false }
            let upper = name.uppercased()
            return normalizedKeywords.contains { upper.contains($0) }
        }

        func tier(for name: String) -> Int {
            if isSpecialNode(name) {
                return 3
            }
            let isPriority = matchesPriority(name)
            if let info = proxies[name], info.isGroup {
                if isPriority {
                    return 0
                }
                let lower = name.lowercased()
                if info.isAutoTestGroup || lower.contains("auto") || lower.contains("smart") || lower.contains("fast") || name.contains("自动") {
                    return 1
                }
                return 2
            }
            return isPriority ? 4 : 5
        }

        let regionAliases: [String: [String]] = [
            "SG": ["SG", "新加坡", "狮城"],
            "HK": ["HK", "香港"],
            "US": ["US", "美国"],
            "JP": ["JP", "日本"],
            "TW": ["TW", "台湾"],
            "KR": ["KR", "韩国"],
            "UK": ["UK", "英国"]
        ]

        func regionRank(for name: String) -> Int {
            let upper = name.uppercased()
            for (index, code) in regionOrder.enumerated() {
                let key = code.uppercased()
                let aliases = regionAliases[key] ?? [key]
                if aliases.contains(where: { upper.contains($0.uppercased()) || name.contains($0) }) {
                    return index
                }
            }
            return regionOrder.count
        }

        let defaultSorted = candidates.enumerated()
            .sorted { lhs, rhs in
                let lt = tier(for: lhs.element)
                let rt = tier(for: rhs.element)
                if lt != rt { return lt < rt }
                if lt <= 1 {
                    let lr = regionRank(for: lhs.element)
                    let rr = regionRank(for: rhs.element)
                    if lr != rr { return lr < rr }
                }
                return lhs.offset < rhs.offset
            }
            .map(\.element)

        guard !customOrder.isEmpty else { return defaultSorted }

        let availableSet = Set(candidates)
        var result: [String] = []
        var seen = Set<String>()
        for name in customOrder where availableSet.contains(name) && !seen.contains(name) {
            result.append(name)
            seen.insert(name)
        }
        for name in defaultSorted where !seen.contains(name) {
            result.append(name)
            seen.insert(name)
        }
        return result
    }

    /// 排除 Tailscale MagicDNS (100.100.100.100) 与 Fake-IP (198.18.0.0/15)，仅接受真实 RFC1918 内网 IPv4
    public static func isRoutableLANIPv4(_ ip: String) -> Bool {
        if ip == "100.100.100.100" { return false }
        let parts = ip.split(separator: ".", omittingEmptySubsequences: false).compactMap { Int($0) }
        guard parts.count == 4, parts.allSatisfy({ (0...255).contains($0) }) else { return false }
        if parts[0] == 10 { return true }
        if parts[0] == 192 && parts[1] == 168 { return true }
        if parts[0] == 172 && (16...31).contains(parts[1]) { return true }
        return false
    }

    public static func isValidIPv4(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".", omittingEmptySubsequences: false).compactMap { Int($0) }
        return parts.count == 4 && parts.allSatisfy { (0...255).contains($0) }
    }
}

public enum VersionCompare {
    public static func isNewer(_ a: String, than b: String) -> Bool {
        func parseSegments(_ raw: String) -> [Int] {
            var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if s.hasPrefix("v") || s.hasPrefix("V") {
                s = String(s.dropFirst())
            }
            if let cut = s.firstIndex(where: { $0 == "-" || $0 == "+" }) {
                s = String(s[..<cut])
            }
            return s.split(separator: ".").compactMap { Int($0) }
        }
        let pa = parseSegments(a)
        let pb = parseSegments(b)
        let count = max(pa.count, pb.count)
        for i in 0..<count {
            let va = i < pa.count ? pa[i] : 0
            let vb = i < pb.count ? pb[i] : 0
            if va != vb { return va > vb }
        }
        return false
    }
}

public enum PurityClassifier {
    public static func buildPurityInfo(
        ip: String,
        countryCode: String,
        city: String,
        isp: String,
        org: String,
        asn: String,
        isMobile: Bool,
        isProxy: Bool,
        isVPN: Bool,
        isTor: Bool,
        isAbuser: Bool,
        isHosting: Bool,
        explicitASNType: String?
    ) -> IPPurityInfo {
        let combined = "\(isp) \(org) \(asn)".lowercased()

        let hostingKeywords = [
            "cloud", "hosting", "datacenter", "data center", "server", "vps",
            "digitalocean", "amazon", "aws", "google", "microsoft", "azure",
            "linode", "akamai connected", "vultr", "choopa", "hetzner", "ovh",
            "oracle", "alibaba", "aliyun", "tencent", "ucloud", "huawei",
            "akari", "sakura", "zenlayer", "dmit", "racknerd", "colocrossing",
            "leaseweb", "cogent", "quadranet", "psychz", "bandwagon", "it7",
            "misaka", "x tom", "xtom", "hytron", "bwh", "cdn77", "m247", "datapacket"
        ]
        let heuristicHosting = hostingKeywords.contains { combined.contains($0) }

        let normalizedType = explicitASNType?.lowercased() ?? ""
        let isHostingFinal = isHosting || normalizedType == "hosting" || heuristicHosting

        let ispType: String
        if isHostingFinal {
            ispType = "机房托管 (Hosting)"
        } else if isMobile {
            ispType = "移动网络 (Mobile)"
        } else if normalizedType == "business" {
            ispType = "商业网络 (Business)"
        } else if normalizedType == "education" {
            ispType = "教育网 (Education)"
        } else {
            ispType = "住宅宽带 (ISP)"
        }

        var flags: [String] = []
        if isAbuser { flags.append("高滥用风险") }
        if isTor { flags.append("Tor出口") }
        if isProxy || isVPN { flags.append("代理/VPN") }
        if isHostingFinal { flags.append("机房托管") }

        let level: String
        if isAbuser || isTor || isProxy || isVPN {
            level = "risk"
        } else if isHostingFinal {
            level = "hosting"
        } else {
            level = "clean"
        }

        return IPPurityInfo(
            ip: ip,
            countryCode: countryCode,
            city: city,
            isp: isp,
            asn: asn,
            ispType: ispType,
            riskFlags: flags,
            levelRaw: level,
            checkedAt: Date()
        )
    }

    public static func color(for levelRaw: String) -> Color {
        switch levelRaw {
        case "clean": return HealthStatus.healthy.color
        case "hosting": return HealthStatus.slow.color
        case "risk", "proxy": return HealthStatus.error.color
        default: return .secondary
        }
    }
}

public enum SharedFormatters {
    private static let lock = NSLock()
    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        return df
    }()

    public static func hmsString(from date: Date) -> String {
        lock.lock()
        defer { lock.unlock() }
        return timeFormatter.string(from: date)
    }
}
