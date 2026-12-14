import CryptoKit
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

    private static func parseIPv4Octets(_ ip: String) -> [Int]? {
        let rawParts = ip.split(separator: ".", omittingEmptySubsequences: false)
        guard rawParts.count == 4 else { return nil }
        var octets: [Int] = []
        octets.reserveCapacity(4)
        for part in rawParts {
            guard !part.isEmpty, part.count <= 3,
                  part.allSatisfy({ $0 >= "0" && $0 <= "9" }) else {
                return nil
            }
            if part.count > 1 && part.first == "0" {
                return nil
            }
            guard let val = Int(part), (0...255).contains(val) else {
                return nil
            }
            octets.append(val)
        }
        return octets
    }

    /// 排除 Tailscale MagicDNS (100.100.100.100) 与 Fake-IP (198.18.0.0/15)，仅接受真实 RFC1918 内网 IPv4
    public static func isRoutableLANIPv4(_ ip: String) -> Bool {
        if ip == "100.100.100.100" { return false }
        guard let parts = parseIPv4Octets(ip) else { return false }
        if parts[0] == 10 { return true }
        if parts[0] == 192 && parts[1] == 168 { return true }
        if parts[0] == 172 && (16...31).contains(parts[1]) { return true }
        return false
    }

    public static func isValidIPv4(_ ip: String) -> Bool {
        parseIPv4Octets(ip) != nil
    }

    /// 按 IPv4 / IPv6 二进制地址比较两个 IP 文本是否等价（兼容 IPv6 压缩与展开写法）
    public static func areEquivalentIPAddresses(_ a: String, _ b: String) -> Bool {
        func normalize(_ raw: String) -> String {
            var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if s.hasPrefix("[") && s.hasSuffix("]") && s.count >= 2 {
                s = String(s.dropFirst().dropLast())
            }
            return s
        }
        let na = normalize(a)
        let nb = normalize(b)
        guard !na.isEmpty, !nb.isEmpty else { return false }

        var v4a = in_addr()
        var v4b = in_addr()
        if inet_pton(AF_INET, na, &v4a) == 1 && inet_pton(AF_INET, nb, &v4b) == 1 {
            return v4a.s_addr == v4b.s_addr
        }

        var v6a = in6_addr()
        var v6b = in6_addr()
        if inet_pton(AF_INET6, na, &v6a) == 1 && inet_pton(AF_INET6, nb, &v6b) == 1 {
            return withUnsafeBytes(of: &v6a) { ba in
                withUnsafeBytes(of: &v6b) { bb in
                    ba.elementsEqual(bb)
                }
            }
        }
        return false
    }

    /// 大小写无关的控制器基地址规范化与安全清洗：
    /// - 识别任意大小写的 http:// 与 https:// 协议头并统一转为小写，拒绝非 HTTP(S) 协议（如 ftp://）；
    /// - 剥离 URL 中可能夹带的 user:password@、?query 与 #fragment，防止凭据或敏感参数进入快照或错发；
    /// - 校验主机非空且显式端口位于 1–65535，非法地址返回空串 ""。
    public static func normalizeControllerURL(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        let candidate: String
        if let schemeRange = trimmed.range(of: "://") {
            let schemeLower = trimmed[..<schemeRange.lowerBound].lowercased()
            guard schemeLower == "http" || schemeLower == "https" else {
                return ""
            }
            let rest = trimmed[schemeRange.upperBound...]
            guard !rest.isEmpty, !rest.hasPrefix("/") else {
                return ""
            }
            candidate = "\(schemeLower)://\(rest)"
        } else {
            let lower = trimmed.lowercased()
            if lower.hasPrefix("http:") || lower.hasPrefix("https:") {
                return ""
            }
            candidate = "http://\(trimmed)"
        }

        guard var comps = URLComponents(string: candidate),
              let scheme = comps.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = comps.host,
              !host.isEmpty else {
            return ""
        }
        if let port = comps.port, !(1...65535).contains(port) {
            return ""
        }
        // 若原始授权段含冒号（非 IPv6 方括号内）但 URLComponents 未解析出合法端口（例如 :99999 或 :abc），直接判为非法；
        // 用 /、?、# 中最早出现的位置确定主机与端口段边界，兼容 HTTPS://router.lan:9090?token=dummy 与 https://[::1]:9090#foo
        let afterScheme = candidate.dropFirst(scheme.count + 3)
        let authorityEnd = afterScheme.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? afterScheme.endIndex
        let authority = afterScheme[..<authorityEnd]
        let hostPortPart = authority.split(separator: "@").last ?? authority
        if hostPortPart.hasPrefix("[") {
            if let closeBracket = hostPortPart.firstIndex(of: "]") {
                let tail = hostPortPart[hostPortPart.index(after: closeBracket)...]
                if tail.hasPrefix(":") {
                    guard parseValidPort(String(tail.dropFirst())) != nil else { return "" }
                } else if !tail.isEmpty {
                    return ""
                }
            } else {
                return ""
            }
        } else if let colonIdx = hostPortPart.firstIndex(of: ":") {
            let portSlice = hostPortPart[hostPortPart.index(after: colonIdx)...]
            guard parseValidPort(String(portSlice)) != nil else { return "" }
        }

        comps.scheme = scheme
        comps.user = nil
        comps.password = nil
        comps.query = nil
        comps.fragment = nil
        var cleanPath = comps.percentEncodedPath
        while cleanPath.hasSuffix("/") {
            cleanPath.removeLast()
        }
        comps.percentEncodedPath = cleanPath
        return comps.string ?? ""
    }

    public static func isValidControllerBaseURL(_ raw: String) -> Bool {
        !normalizeControllerURL(raw).isEmpty
    }

    /// 清洗写入共享小组件快照的错误摘要：移除潜在 Bearer 令牌、URL 查询参数/片段与授权段用户凭据并截断长度
    /// （必须先剥离 ?query 与 #fragment，再仅在无 /、?、# 的授权段内剥离 userinfo@，防止查询参数含邮箱 @ 时跨段误截）
    public static func sanitizeSnapshotErrorMessage(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var s = raw.replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if let bearerRegex = try? NSRegularExpression(pattern: "(?i)bearer\\s+\\S+") {
            s = bearerRegex.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "Bearer [REDACTED]")
        }
        if let urlQueryRegex = try? NSRegularExpression(pattern: "(?i)(https?://[^\\s?#]+)[?#][^\\s]*") {
            s = urlQueryRegex.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "$1")
        }
        if let userInfoRegex = try? NSRegularExpression(pattern: "(?i)(https?://)[^/\\s?#]+@") {
            s = userInfoRegex.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "$1")
        }
        if s.count > 160 {
            s = String(s.prefix(160)) + "…"
        }
        return s
    }

    public static func extractControllerPort(_ raw: String) -> Int? {
        let norm = normalizeControllerURL(raw)
        guard !norm.isEmpty, let comps = URLComponents(string: norm), comps.host != nil else {
            return nil
        }
        if let port = comps.port {
            return port
        }
        switch comps.scheme?.lowercased() {
        case "https":
            return 443
        case "http":
            return 80
        default:
            return nil
        }
    }

    public static func controllerURLMatchesPort(_ raw: String, expectedPort: Int) -> Bool {
        guard expectedPort > 0 else { return false }
        return extractControllerPort(raw) == expectedPort
    }

    /// 严格校验控制端端口文本：仅接受 1–65535 的十进制正整数，拒绝空串、非数字、0 或越界值（绝不静默回退 9090）
    public static func parseValidPort(_ raw: String) -> Int? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.count <= 5,
              trimmed.allSatisfy({ $0 >= "0" && $0 <= "9" }),
              let port = Int(trimmed),
              (1...65535).contains(port) else {
            return nil
        }
        return port
    }

    /// 构造控制器接口 URL，严格保留反向代理基础路径前缀（如 http://router.lan/clash）
    public static func buildControllerURL(
        baseURL: String,
        encodedSubpath: String,
        queryItems: [URLQueryItem]? = nil
    ) -> URL? {
        let s = normalizeControllerURL(baseURL)
        guard !s.isEmpty, var comps = URLComponents(string: s) else { return nil }
        var basePrefix = comps.percentEncodedPath
        if basePrefix == "/" {
            basePrefix = ""
        } else {
            while basePrefix.hasSuffix("/") {
                basePrefix.removeLast()
            }
        }
        let normalizedSubpath = encodedSubpath.hasPrefix("/") ? encodedSubpath : "/\(encodedSubpath)"
        comps.percentEncodedPath = basePrefix + normalizedSubpath
        if let queryItems {
            comps.queryItems = queryItems
        }
        return comps.url
    }
}

public enum VersionCompare {
    private struct ParsedVersion {
        let numbers: [String]
        let prerelease: [String]?
    }

    private static func isAllDigits(_ s: Substring) -> Bool {
        !s.isEmpty && s.allSatisfy { $0 >= "0" && $0 <= "9" }
    }

    private static func compareNumericStrings(_ a: String, _ b: String) -> Int {
        if a.count != b.count { return a.count < b.count ? -1 : 1 }
        if a == b { return 0 }
        return a < b ? -1 : 1
    }

    private static func isValidBuildSegment(_ seg: Substring) -> Bool {
        guard !seg.isEmpty else { return false }
        return seg.allSatisfy { ch in
            (ch >= "0" && ch <= "9") || (ch >= "A" && ch <= "Z") || (ch >= "a" && ch <= "z") || ch == "-"
        }
    }

    private static func isValidPreSegment(_ seg: Substring) -> Bool {
        guard isValidBuildSegment(seg) else { return false }
        // SemVer 2.0: 纯数字预发布段不允许前导零（如 01）
        if isAllDigits(seg) && seg.count > 1 && seg.first == "0" {
            return false
        }
        return true
    }

    public static func isValid(_ raw: String) -> Bool {
        parse(raw) != nil
    }

    private static func parse(_ raw: String) -> ParsedVersion? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if s.hasPrefix("v") || s.hasPrefix("V") {
            s = String(s.dropFirst())
        }
        if let plusIdx = s.firstIndex(of: "+") {
            let buildMeta = s[s.index(after: plusIdx)...]
            guard !buildMeta.isEmpty, buildMeta.split(separator: ".", omittingEmptySubsequences: false).allSatisfy(isValidBuildSegment) else {
                return nil
            }
            s = String(s[..<plusIdx])
        }
        let core: String
        let prerelease: [String]?
        if let dashIdx = s.firstIndex(of: "-") {
            core = String(s[..<dashIdx])
            let preStr = s[s.index(after: dashIdx)...]
            let preParts = preStr.split(separator: ".", omittingEmptySubsequences: false)
            guard !preParts.isEmpty, preParts.allSatisfy(isValidPreSegment) else {
                return nil
            }
            prerelease = preParts.map(String.init)
        } else {
            core = s
            prerelease = nil
        }

        let rawCoreParts = core.split(separator: ".", omittingEmptySubsequences: false)
        // 严格要求 MAJOR.MINOR.PATCH 三段核心版本号，且拒绝前导零（如 02.0.0），支持任意长度十进制数字不溢出
        guard rawCoreParts.count == 3 else { return nil }
        var numbers: [String] = []
        numbers.reserveCapacity(3)
        for seg in rawCoreParts {
            guard isAllDigits(seg), !(seg.count > 1 && seg.first == "0") else {
                return nil
            }
            numbers.append(String(seg))
        }
        return ParsedVersion(numbers: numbers, prerelease: prerelease)
    }

    public static func isNewer(_ a: String, than b: String) -> Bool {
        guard let pa = parse(a), let pb = parse(b) else { return false }
        for i in 0..<3 {
            let cmp = compareNumericStrings(pa.numbers[i], pb.numbers[i])
            if cmp != 0 { return cmp > 0 }
        }
        // 核心版本号相同时按 SemVer 2.0 比较预发布标识：正式版 > 预发布版
        switch (pa.prerelease, pb.prerelease) {
        case (nil, nil):
            return false
        case (nil, .some):
            return true
        case (.some, nil):
            return false
        case let (la?, lb?):
            let shared = min(la.count, lb.count)
            for i in 0..<shared {
                let sa = la[i], sb = lb[i]
                if sa == sb { continue }
                let aNum = isAllDigits(sa[...])
                let bNum = isAllDigits(sb[...])
                switch (aNum, bNum) {
                case (true, true):
                    return compareNumericStrings(sa, sb) > 0
                case (true, false):
                    return false
                case (false, true):
                    return true
                case (false, false):
                    return sa > sb
                }
            }
            return la.count > lb.count
        }
    }
}

/// 固定发布公钥（Ed25519）独立验签：即使 Release 下载渠道与摘要同时被替换，缺少维护者私钥仍无法伪造有效签名
public enum ReleaseSignatureVerifier {
    public static let pinnedPublicKeyHex = "00eb9ccbc6538bec54b424011621aa1e8af9c626fd85ea1603bd006e1bcb3b12"

    public static func canonicalPayload(assetName: String, sha256Hex: String) -> Data {
        Data("openclash-widget-release-v1\n\(assetName)\n\(sha256Hex.lowercased())".utf8)
    }

    public static func hexToData(_ hex: String) -> Data? {
        let trimmed = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count % 2 == 0 else { return nil }
        let chars = Array(trimmed)
        var out = Data(capacity: chars.count / 2)
        for i in stride(from: 0, to: chars.count, by: 2) {
            guard let byte = UInt8(String(chars[i...i + 1]), radix: 16) else { return nil }
            out.append(byte)
        }
        return out
    }

    public static func sign(assetName: String, sha256Hex: String, privateKeyHex: String) throws -> String {
        guard let keyData = hexToData(privateKeyHex), keyData.count == 32 else {
            throw NSError(domain: "ReleaseSignatureVerifier", code: -1, userInfo: [NSLocalizedDescriptionKey: "无效的 Ed25519 私钥格式"])
        }
        let priv = try Curve25519.Signing.PrivateKey(rawRepresentation: keyData)
        let sig = try priv.signature(for: canonicalPayload(assetName: assetName, sha256Hex: sha256Hex))
        return sig.map { String(format: "%02x", $0) }.joined()
    }

    public static func verify(
        signatureHex: String,
        assetName: String,
        sha256Hex: String,
        publicKeyHex: String = pinnedPublicKeyHex
    ) -> Bool {
        guard let pubData = hexToData(publicKeyHex), pubData.count == 32,
              let sigData = hexToData(signatureHex), sigData.count == 64,
              let pubKey = try? Curve25519.Signing.PublicKey(rawRepresentation: pubData) else {
            return false
        }
        let payload = canonicalPayload(assetName: assetName, sha256Hex: sha256Hex)
        return pubKey.isValidSignature(sigData, for: payload)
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
        explicitASNType: String?,
        riskVerified: Bool = true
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
            checkedAt: Date(),
            riskVerified: riskVerified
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

    public static func color(for purity: IPPurityInfo) -> Color {
        if !purity.riskVerified && purity.levelRaw == "clean" {
            return .secondary
        }
        return color(for: purity.levelRaw)
    }
}

public enum ControllerBinding {
    public static func signature(location: String, enabled: Bool, automatic: Bool, port: Int,
                                 base: String, authorized: String, secretKey: String?) -> String {
        // 长度前缀区分含分隔符的字段，历史位置名键与任何显式键均不相等。
        [location, String(enabled), String(automatic), String(port),
         ProxyLogic.normalizeControllerURL(base), ProxyLogic.normalizeControllerURL(authorized),
         secretKey.map { "1" + $0 } ?? "0"].map { "\($0.utf8.count):\($0)" }.joined()
    }
}

public enum PurityProbePolicy {
    public static func accepts(_ response: URLResponse, for endpoint: URL) -> Bool {
        guard let finalURL = response.url, let host = endpoint.host, !host.isEmpty else { return false }
        return endpoint.scheme?.lowercased() == "https"
            && finalURL.scheme?.lowercased() == "https"
            && finalURL.host?.lowercased() == host.lowercased()
            && (finalURL.port ?? 443) == (endpoint.port ?? 443)
    }
}

/// 专属分流组与默认总出口识别器：对短英文缩写（AI/GPT/LLM/CDN）严格使用 ASCII 字母词边界，杜绝 Taiwan/Main/Gmail 等普通分组误匹配
public enum PurityGroupClassifier {
    private static func asciiAlphaTokens(in lower: String) -> Set<String> {
        var tokens = Set<String>()
        var current = ""
        for scalar in lower.unicodeScalars {
            if scalar.value >= 97 && scalar.value <= 122 {
                current.unicodeScalars.append(scalar)
            } else if !current.isEmpty {
                tokens.insert(current)
                current.removeAll(keepingCapacity: true)
            }
        }
        if !current.isEmpty {
            tokens.insert(current)
        }
        return tokens
    }

    // 具体服务缺少 trace 端点时，不能借用混合组名中的其他服务或默认出口。
    private static func hasUnsupportedService(_ lower: String) -> Bool {
        lower.contains("gemini") || lower.contains("copilot")
    }

    public static func traceURLs(for groupName: String) -> [String] {
        let lower = groupName.lowercased()
        guard !hasUnsupportedService(lower) else { return [] }
        let tokens = asciiAlphaTokens(in: lower)
        // 按具体 AI 服务精确匹配各自 Cloudflare trace 域名，避免将 Claude 出口误记给 ChatGPT/Copilot/Gemini
        let isOpenAI = lower.contains("openai") || lower.contains("chatgpt") || tokens.contains("gpt")
        let isClaude = lower.contains("claude") || lower.contains("anthropic")
        let isPerplexity = lower.contains("perplexity")
        if isOpenAI && !isClaude {
            return ["https://chatgpt.com/cdn-cgi/trace"]
        }
        if isClaude && !isOpenAI {
            return ["https://claude.ai/cdn-cgi/trace"]
        }
        if isPerplexity && !isOpenAI && !isClaude {
            return ["https://www.perplexity.ai/cdn-cgi/trace"]
        }
        let isGenericAI = tokens.contains("ai")
            || tokens.contains("llm")
            || isOpenAI
            || isClaude
            || groupName.contains("人工智能")
            || groupName.contains("大模型")
        if isGenericAI {
            return [
                "https://chatgpt.com/cdn-cgi/trace",
                "https://claude.ai/cdn-cgi/trace"
            ]
        }
        if tokens.contains("discord") || lower.contains("discord") {
            return ["https://discord.com/cdn-cgi/trace"]
        }
        if tokens.contains("cdn") || lower.contains("cloudflare") {
            return ["https://www.cloudflare.com/cdn-cgi/trace"]
        }
        return []
    }

    public static func isDefaultLikeGroup(_ groupName: String) -> Bool {
        guard !hasUnsupportedService(groupName.lowercased()), traceURLs(for: groupName).isEmpty else { return false }
        let upper = groupName.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return groupName.contains("默认")
            || groupName.contains("节点选择")
            || groupName.contains("漏网之鱼")
            || upper == "PROXY"
            || upper == "GLOBAL"
            || upper == "FINAL"
    }
}

/// 小组件操作令牌与当前已绑定控制器身份的生命周期状态机：
/// 同位置控制器自动切换（A -> B）、断线重连（A -> nil -> B）、切位置或配置恢复变更目标时，强制轮换令牌并拒绝旧快照操作。
public struct ControllerTokenTracker<TargetID: Equatable> {
    public private(set) var currentToken: String
    public private(set) var boundTargetID: TargetID?
    private let makeToken: () -> String

    public init(
        initialToken: String? = nil,
        makeToken: @escaping () -> String = { UUID().uuidString.replacingOccurrences(of: "-", with: "") }
    ) {
        self.makeToken = makeToken
        self.currentToken = initialToken ?? makeToken()
        self.boundTargetID = nil
    }

    @discardableResult
    public mutating func bind(to targetID: TargetID) -> Bool {
        if boundTargetID == targetID {
            return false
        }
        boundTargetID = targetID
        currentToken = makeToken()
        return true
    }

    @discardableResult
    public mutating func unbind() -> Bool {
        let hadBinding = (boundTargetID != nil)
        boundTargetID = nil
        currentToken = makeToken()
        return hadBinding
    }

    public func accepts(token: String, expectedTargetID: TargetID?) -> Bool {
        guard !token.isEmpty,
              let active = boundTargetID,
              let expected = expectedTargetID,
              active == expected else {
            return false
        }
        return token == currentToken
    }
}

public enum ConfigDecodingPolicy {
    /// 首次安装（ENOENT）通过内存构造器保留默认开启策略；
    /// 已落盘配置文件解码时若缺失 enableIPPurityCheck 字段或值为 null，按隐私安全策略默认关闭第三方外联探测。
    public static func decodeExistingPurityEnabled<K: CodingKey>(
        from container: KeyedDecodingContainer<K>,
        forKey key: K
    ) throws -> Bool {
        try container.decodeIfPresent(Bool.self, forKey: key) ?? false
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

/// 跨自动轮询与手动候选测速共用的单调递增延迟采样仲裁器：
/// 按请求发起顺序分配单调递增序号，拒绝较早发起但较晚返回的旧测速结果覆盖同一出口已采纳的新延迟。
public struct MonotonicDelayTracker: Sendable {
    public private(set) var nextSequence: UInt64 = 0
    private var latestSeqByTarget: [String: UInt64] = [:]
    private var latestDelayByTarget: [String: Int?] = [:]

    public init() {}

    public mutating func issueRequestSequence() -> UInt64 {
        nextSequence &+= 1
        return nextSequence
    }

    public mutating func reset() {
        latestSeqByTarget.removeAll()
        latestDelayByTarget.removeAll()
    }

    @discardableResult
    public mutating func recordOrKeepNewer(
        target: String,
        delay: Int?,
        requestSeq: UInt64
    ) -> (accepted: Bool, effectiveDelay: Int?) {
        if let existingSeq = latestSeqByTarget[target], requestSeq < existingSeq {
            return (false, latestDelayByTarget[target] ?? nil)
        }
        latestSeqByTarget[target] = requestSeq
        latestDelayByTarget[target] = delay
        return (true, delay)
    }
}

/// 切直连隐私外联冻结门禁（供宿主 AppState 与单元测试共用）：
/// - 发出切直连请求前进入 inFlightDirectRequest 冻结态；
/// - 若切直连请求超时、失败或被中断（结果不明），递增变更代次并将解冻门槛锁定为 >= postFailureMutationGen，
///   确保超时前已启动（读到旧模式但仍在测速途中）的旧轮询绝无可能提前解除外联冻结。
public struct DirectModePurityFreezeGate: Equatable, Sendable {
    private enum State: Equatable, Sendable {
        case unfrozen
        case inFlightDirectRequest
        case awaitingVerifiedRefresh(minMutationGeneration: UInt64)
    }

    private var state: State = .unfrozen

    public init() {}

    public var isInFlightDirectRequest: Bool {
        state == .inFlightDirectRequest
    }

    /// 严格白名单校验允许发起公网 IP 纯净度探测的代理模式：仅明确确认为 `rule` 或 `global` 时放行；
    /// `direct`、含尾随空格的异常值、空串或未知模式一律阻断外联。
    public static func normalizedAllowedProxyMode(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed == "rule" || trimmed == "global" {
            return trimmed
        }
        return nil
    }

    public func isBlocked(currentMode: String) -> Bool {
        guard Self.normalizedAllowedProxyMode(currentMode) != nil else {
            return true
        }
        return state != .unfrozen
    }

    public mutating func beginDirectTransition(mutationGeneration: inout UInt64) {
        mutationGeneration &+= 1
        state = .inFlightDirectRequest
    }

    public mutating func markDirectTransitionConfirmed(mutationGeneration: inout UInt64) {
        mutationGeneration &+= 1
        state = .unfrozen
    }

    public mutating func markDirectTransitionUncertain(mutationGeneration: inout UInt64) {
        mutationGeneration &+= 1
        state = .awaitingVerifiedRefresh(minMutationGeneration: mutationGeneration)
    }

    /// 仅在切换网络位置或更换控制器地址时重置直连冻结态；同址瞬时断线解绑绝不调用此方法，必须保留未确认的冻结状态直至重新连上并读回真实模式
    public mutating func resetOnEndpointChange() {
        state = .unfrozen
    }

    public mutating func reconcileVerifiedControllerMode(_ liveMode: String, cycleMutationGeneration: UInt64) {
        guard Self.normalizedAllowedProxyMode(liveMode) != nil else {
            return
        }
        switch state {
        case .unfrozen, .inFlightDirectRequest:
            break
        case .awaitingVerifiedRefresh(let minGen):
            if cycleMutationGeneration >= minGen {
                state = .unfrozen
            }
        }
    }
}

/// 刷新周期完成度与控制器数据实际提交代次分离追踪器（供宿主 AppState 与单元测试共用）：
/// - `completedCycleGen` 仅在未被新配置代次中途打断的刷新周期跑完时推进，用于唤醒等待者而不死锁；
/// - `committedDataConfigGen` 与 `committedDataMutationGen` 仅在 `/configs` 与 `/proxies` 真正完成内存提交时推进，
///   严禁把配置代次失配提前返回或断线失败误判为“新节点数据已提交”。
public struct RefreshGenerationTracker: Equatable, Sendable {
    public private(set) var completedCycleGen: UInt64 = 0
    public private(set) var committedDataConfigGen: UInt64 = 0
    public private(set) var committedDataMutationGen: UInt64 = 0

    public init() {}

    public mutating func recordDataCommitted(cycleConfigGen: UInt64, cycleMutationGen: UInt64) {
        committedDataConfigGen = max(committedDataConfigGen, cycleConfigGen)
        committedDataMutationGen = max(committedDataMutationGen, cycleMutationGen)
    }

    /// 刷新周期结束时结算：若周期因代次变化中途提前放弃（abortedByGenerationChange == true），绝不谎报该代次已完成，并返回 needsFollowUpRefresh = true 触发补刷
    public mutating func finishCycle(
        startedConfigGen: UInt64,
        liveConfigGen: UInt64,
        abortedByGenerationChange: Bool
    ) -> Bool {
        if abortedByGenerationChange || liveConfigGen > startedConfigGen {
            return true
        }
        completedCycleGen = max(completedCycleGen, startedConfigGen)
        return false
    }

    public func hasCommittedData(minConfigGen: UInt64, minMutationGen: UInt64) -> Bool {
        committedDataConfigGen >= minConfigGen && committedDataMutationGen >= minMutationGen
    }
}
