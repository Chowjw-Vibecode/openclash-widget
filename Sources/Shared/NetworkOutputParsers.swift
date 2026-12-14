import Foundation

public struct RawNetworkService: Equatable, Sendable {
    public let serviceName: String
    public let hardwarePort: String
    public let device: String
    public let disabled: Bool

    public init(serviceName: String, hardwarePort: String, device: String, disabled: Bool) {
        self.serviceName = serviceName
        self.hardwarePort = hardwarePort
        self.device = device
        self.disabled = disabled
    }
}

public enum NetworkOutputParsers {
    public static func parseNetworkServiceOrder(_ text: String) -> [RawNetworkService] {
        var result: [RawNetworkService] = []
        let lines = text.components(separatedBy: .newlines)
        var i = 0
        while i < lines.count {
            let line = lines[i].trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("("), let closeIdx = line.firstIndex(of: ")") {
                let prefixContent = line[line.index(after: line.startIndex)..<closeIdx]
                let disabled = prefixContent.contains("*")
                let name = line[line.index(after: closeIdx)...].trimmingCharacters(in: .whitespaces)
                if !name.isEmpty, i + 1 < lines.count {
                    let nextLine = lines[i + 1].trimmingCharacters(in: .whitespaces)
                    if nextLine.hasPrefix("(Hardware Port:") {
                        let hw = extractBetween(nextLine, start: "Hardware Port:", end: ", Device:") ?? ""
                        let dev = extractBetween(nextLine, start: "Device:", end: ")") ?? ""
                        result.append(RawNetworkService(
                            serviceName: name,
                            hardwarePort: hw.trimmingCharacters(in: .whitespaces),
                            device: dev.trimmingCharacters(in: .whitespaces),
                            disabled: disabled
                        ))
                        i += 2
                        continue
                    }
                }
            }
            i += 1
        }
        return result
    }

    private static func extractBetween(_ text: String, start: String, end: String) -> String? {
        guard let startRange = text.range(of: start) else { return nil }
        let afterStart = text[startRange.upperBound...]
        guard let endRange = afterStart.range(of: end) else { return nil }
        return String(afterStart[..<endRange.lowerBound])
    }

    public static func parseDefaultRoute(_ text: String) -> (gateway: String?, interface: String?) {
        var gw: String?
        var iface: String?
        for line in text.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("gateway:") {
                let candidate = trimmed.replacingOccurrences(of: "gateway:", with: "").trimmingCharacters(in: .whitespaces)
                // 过滤 VPN/utun 场景出现的 link#... 等非 IP 网关标识
                if !candidate.hasPrefix("link#"), ProxyLogic.isValidIPv4(candidate) {
                    gw = candidate
                }
            } else if trimmed.hasPrefix("interface:") {
                let candidate = trimmed.replacingOccurrences(of: "interface:", with: "").trimmingCharacters(in: .whitespaces)
                if !candidate.isEmpty {
                    iface = candidate
                }
            }
        }
        return (gw, iface)
    }

    private static func isSupplementalResolver(_ lines: [String]) -> Bool {
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.lowercased().hasPrefix("flags") else { continue }
            guard let colonIdx = trimmed.firstIndex(of: ":") else { continue }
            let rawFlags = trimmed[trimmed.index(after: colonIdx)...]
            let tokens = rawFlags.split { $0 == "," || $0.isWhitespace }
            if tokens.contains(where: { $0.caseInsensitiveCompare("Supplemental") == .orderedSame }) {
                return true
            }
        }
        return false
    }

    public static func parseScutilDNS(_ text: String) -> (global: [String], scoped: [String: [String]]) {
        var globalDNS: [String] = []
        var scopedDNS: [String: [String]] = [:]

        let sections = text.components(separatedBy: "DNS configuration (for scoped queries)")
        let globalSection = sections.first ?? ""
        let scopedSection = sections.count > 1 ? sections[1] : ""

        let globalBlocks = Array(globalSection.components(separatedBy: "resolver #").dropFirst())
        // 先仅按 flags 行精确标记排除所有 Supplemental 分域解析器，再优先解析不带 domain 的全局默认 resolver
        for block in globalBlocks {
            let lines = block.components(separatedBy: .newlines)
            if isSupplementalResolver(lines) { continue }
            let hasDomain = lines.contains { $0.trimmingCharacters(in: .whitespaces).hasPrefix("domain") }
            if hasDomain { continue }
            for line in lines {
                if let ip = parseNameserverLine(line), !globalDNS.contains(ip) {
                    globalDNS.append(ip)
                }
            }
        }
        // 兜底：部分 DHCP 搜索域环境主 resolver #1 会带 domain 行，但同样严格按 flags 行排除 Supplemental
        if globalDNS.isEmpty,
           let firstBlock = globalBlocks.first {
            let firstLines = firstBlock.components(separatedBy: .newlines)
            if !isSupplementalResolver(firstLines) {
                for line in firstLines {
                    if let ip = parseNameserverLine(line), !globalDNS.contains(ip) {
                        globalDNS.append(ip)
                    }
                }
            }
        }

        let scopedBlocks = scopedSection.components(separatedBy: "resolver #").dropFirst()
        for block in scopedBlocks {
            let lines = block.components(separatedBy: .newlines)
            var nameservers: [String] = []
            var devName: String?
            for line in lines {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if let ip = parseNameserverLine(trimmed) {
                    nameservers.append(ip)
                } else if trimmed.hasPrefix("if_index"),
                          let openParen = trimmed.firstIndex(of: "("),
                          let closeParen = trimmed.firstIndex(of: ")"),
                          openParen < closeParen {
                    devName = String(trimmed[trimmed.index(after: openParen)..<closeParen])
                }
            }
            if let dev = devName, !nameservers.isEmpty {
                var existing = scopedDNS[dev] ?? []
                for ns in nameservers where !existing.contains(ns) {
                    existing.append(ns)
                }
                scopedDNS[dev] = existing
            }
        }

        return (globalDNS, scopedDNS)
    }

    private static func parseNameserverLine(_ line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("nameserver["), let colon = trimmed.firstIndex(of: ":") else {
            return nil
        }
        let ip = trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        return ip.isEmpty ? nil : ip
    }

    public static func parseIPv4(from ifconfigOut: String) -> String? {
        for line in ifconfigOut.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("inet ") {
                let parts = trimmed.split(separator: " ")
                if parts.count >= 2 {
                    let ip = String(parts[1])
                    if ip != "127.0.0.1", ProxyLogic.isValidIPv4(ip) { return ip }
                }
            }
        }
        return nil
    }

    public static func parseIPv6(from ifconfigOut: String) -> String? {
        var linkLocalFallback: String? = nil
        for line in ifconfigOut.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("inet6 ") else { continue }
            if trimmed.contains("tentative") || trimmed.contains("duplicated") { continue }
            let parts = trimmed.split(separator: " ")
            guard parts.count >= 2 else { continue }
            let raw = String(parts[1])
            let addr = raw.split(separator: "%").first.map(String.init) ?? raw
            if addr == "::1" || addr.isEmpty { continue }
            if addr.lowercased().hasPrefix("fe80:") {
                if linkLocalFallback == nil { linkLocalFallback = addr }
            } else {
                return addr
            }
        }
        return linkLocalFallback
    }

    public static func parseServiceInfo(_ text: String) -> (ip: String?, router: String?) {
        var ip: String?
        var router: String?
        for line in text.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("IP address:") {
                let val = trimmed.replacingOccurrences(of: "IP address:", with: "").trimmingCharacters(in: .whitespaces)
                if !val.isEmpty && val != "none" && ProxyLogic.isValidIPv4(val) { ip = val }
            } else if trimmed.hasPrefix("Router:") {
                let val = trimmed.replacingOccurrences(of: "Router:", with: "").trimmingCharacters(in: .whitespaces)
                if !val.isEmpty && val != "none" && !val.hasPrefix("link#") && ProxyLogic.isValidIPv4(val) {
                    router = val
                }
            }
        }
        return (ip, router)
    }

    public static func parseManualDNS(_ text: String) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return [] }
        return trimmed
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { line in
                guard !line.isEmpty, !line.contains(" ") else { return false }
                return ProxyLogic.isValidIPv4(line) || line.contains(":")
            }
    }
}
