import Foundation
import Network
import OSLog
import SharedKit

actor IPPurityChecker {
    private let logger = Logger(subsystem: "io.github.openclashwidget", category: "IPPurity")
    private let session: URLSession
    private var ipCache: [String: IPPurityInfo] = [:]
    private var providerCooldownUntil: [String: Date] = [:]
    private let ipCacheTTL: TimeInterval = 1800
    private let providerCooldownSeconds: TimeInterval = 300

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 6.0
        config.timeoutIntervalForResource = 10.0
        config.waitsForConnectivity = false
        // 必须走系统/软路由代理，才能测出经过 OpenClash 分流后的真实落地出口 IP
        self.session = URLSession(configuration: config)
    }

    /// 探测当前默认出口（全链路 HTTPS；自动过滤 CN 直连回包，防止错挂到海外节点）
    func probeDefault(forceRefreshCache: Bool = false) async -> IPPurityInfo? {
        for traceURL in ["https://www.cloudflare.com/cdn-cgi/trace", "https://dash.cloudflare.com/cdn-cgi/trace"] {
            if let trace = await fetchTrace(urlString: traceURL) {
                if trace.loc.uppercased() == "CN" {
                    logger.notice("probeDefault skipped CN trace from \(traceURL, privacy: .public)")
                    continue
                }
                if let info = await lookupIP(trace.ip, fallbackCountry: trace.loc, forceRefreshCache: forceRefreshCache) {
                    return info
                }
            }
        }
        // 兜底：若 Cloudflare trace 不可达，直接请求 HTTPS 元数据源
        if let directWho = await queryIPWhoIs(ip: nil), directWho.countryCode.uppercased() != "CN" {
            return await enrichWithIPAPIIs(base: directWho)
        }
        if let directInfo = await queryIPInfo(ip: nil), directInfo.countryCode.uppercased() != "CN" {
            return await enrichWithIPAPIIs(base: directInfo)
        }
        logger.warning("probeDefault returned nil across all HTTPS providers")
        return nil
    }

    /// 通过命中特定分流规则的 Cloudflare /cdn-cgi/trace 站点拿到该规则的真实出口 IP，再查该 IP 纯净度与风险标记
    func probeForGroup(_ groupName: String, forceRefreshCache: Bool = false) async -> IPPurityInfo? {
        let urls = Self.traceURLs(for: groupName)
        guard !urls.isEmpty else { return nil }
        for urlStr in urls {
            if let trace = await fetchTrace(urlString: urlStr) {
                if trace.loc.uppercased() == "CN" { continue }
                if let info = await lookupIP(trace.ip, fallbackCountry: trace.loc, forceRefreshCache: forceRefreshCache) {
                    return info
                }
            }
        }
        return nil
    }

    nonisolated static func traceURLs(for groupName: String) -> [String] {
        let lower = groupName.lowercased()
        if lower.contains("ai") || lower.contains("openai") || lower.contains("claude") || lower.contains("chatgpt") || lower.contains("gpt") || lower.contains("gemini") {
            return [
                "https://claude.ai/cdn-cgi/trace",
                "https://chatgpt.com/cdn-cgi/trace"
            ]
        }
        if lower.contains("discord") {
            return ["https://discord.com/cdn-cgi/trace"]
        }
        if lower.contains("cloudflare") || lower.contains("cdn") {
            return ["https://www.cloudflare.com/cdn-cgi/trace"]
        }
        return []
    }

    nonisolated static func isDefaultLikeGroup(_ groupName: String) -> Bool {
        let upper = groupName.uppercased()
        return groupName.contains("默认")
            || groupName.contains("节点选择")
            || groupName.contains("代理")
            || groupName.contains("漏网之鱼")
            || upper == "PROXY"
            || upper == "GLOBAL"
            || upper == "FINAL"
    }

    nonisolated static func isValidIPLiteral(_ ip: String) -> Bool {
        let trimmed = ip.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return IPv4Address(trimmed) != nil || IPv6Address(trimmed) != nil
    }

    // MARK: - IP Cache & Provider Cooldown

    private func isInCooldown(_ provider: String) -> Bool {
        guard let until = providerCooldownUntil[provider] else { return false }
        return Date() < until
    }

    private func markCooldown(_ provider: String) {
        providerCooldownUntil[provider] = Date().addingTimeInterval(providerCooldownSeconds)
    }

    private func lookupIP(_ ip: String, fallbackCountry: String, forceRefreshCache: Bool) async -> IPPurityInfo? {
        guard Self.isValidIPLiteral(ip) else { return nil }
        if !forceRefreshCache,
           let cached = ipCache[ip],
           Date().timeIntervalSince(cached.checkedAt) < ipCacheTTL {
            return IPPurityInfo(
                ip: cached.ip,
                countryCode: cached.countryCode,
                city: cached.city,
                isp: cached.isp,
                asn: cached.asn,
                ispType: cached.ispType,
                riskFlags: cached.riskFlags,
                levelRaw: cached.levelRaw,
                checkedAt: Date()
            )
        }

        var base: IPPurityInfo? = nil
        if let who = await queryIPWhoIs(ip: ip), who.countryCode.uppercased() != "CN" {
            base = who
        } else if let info = await queryIPInfo(ip: ip), info.countryCode.uppercased() != "CN" {
            base = info
        }
        guard let resolved = base else { return nil }
        let enriched = await enrichWithIPAPIIs(base: resolved)
        if ipCache.count >= 64 {
            ipCache.removeAll(keepingCapacity: true)
        }
        ipCache[ip] = enriched
        return enriched
    }

    private func fetchTrace(urlString: String) async -> (ip: String, loc: String)? {
        guard let url = URL(string: urlString) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 6.0)
        req.setValue("curl/8.0", forHTTPHeaderField: "User-Agent")
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let text = String(data: data, encoding: .utf8) else {
                let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
                logger.warning("fetchTrace non-2xx (\(code)) for \(urlString, privacy: .public)")
                return nil
            }
            var foundIP = ""
            var foundLoc = ""
            for line in text.components(separatedBy: .newlines) {
                if line.hasPrefix("ip=") {
                    foundIP = String(line.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
                } else if line.hasPrefix("loc=") {
                    foundLoc = String(line.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
            guard Self.isValidIPLiteral(foundIP) else {
                logger.warning("fetchTrace invalid IP literal from \(urlString, privacy: .public)")
                return nil
            }
            return (foundIP, foundLoc)
        } catch {
            logger.warning("fetchTrace error for \(urlString, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    // MARK: - 主源（HTTPS）：ipwho.is

    private func queryIPWhoIs(ip: String?) async -> IPPurityInfo? {
        guard !isInCooldown("ipwho.is") else { return nil }
        var comps = URLComponents()
        comps.scheme = "https"
        comps.host = "ipwho.is"
        if let ip, Self.isValidIPLiteral(ip) {
            comps.path = "/\(ip)"
        } else {
            comps.path = "/"
        }
        guard let url = comps.url else { return nil }
        do {
            let (data, resp) = try await session.data(from: url)
            guard let http = resp as? HTTPURLResponse else { return nil }
            if http.statusCode == 429 || http.statusCode >= 500 {
                markCooldown("ipwho.is")
                return nil
            }
            guard (200...299).contains(http.statusCode),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (json["success"] as? Bool) == true else {
                return nil
            }
            let resolvedIP = (json["ip"] as? String) ?? ip ?? ""
            let country = (json["country_code"] as? String) ?? ""
            let city = (json["city"] as? String) ?? ""
            let conn = json["connection"] as? [String: Any]
            let isp = (conn?["isp"] as? String) ?? (conn?["org"] as? String) ?? ""
            let org = (conn?["org"] as? String) ?? ""
            let asnNum = conn?["asn"]
            let asnStr = (asnNum != nil) ? "AS\(asnNum!) \(isp)" : isp

            return PurityClassifier.buildPurityInfo(
                ip: resolvedIP,
                countryCode: country,
                city: city,
                isp: isp,
                org: org,
                asn: asnStr,
                isMobile: false,
                isProxy: false,
                isVPN: false,
                isTor: false,
                isAbuser: false,
                isHosting: false,
                explicitASNType: nil
            )
        } catch {
            return nil
        }
    }

    // MARK: - 备源（HTTPS）：ipinfo.io

    private func queryIPInfo(ip: String?) async -> IPPurityInfo? {
        guard !isInCooldown("ipinfo.io") else { return nil }
        var comps = URLComponents()
        comps.scheme = "https"
        comps.host = "ipinfo.io"
        if let ip, Self.isValidIPLiteral(ip) {
            comps.path = "/\(ip)/json"
        } else {
            comps.path = "/json"
        }
        guard let url = comps.url else { return nil }
        do {
            let (data, resp) = try await session.data(from: url)
            guard let http = resp as? HTTPURLResponse else { return nil }
            if http.statusCode == 429 || http.statusCode >= 500 {
                markCooldown("ipinfo.io")
                return nil
            }
            guard (200...299).contains(http.statusCode),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return nil
            }
            let resolvedIP = (json["ip"] as? String) ?? ip ?? ""
            let country = (json["country"] as? String) ?? ""
            let city = (json["city"] as? String) ?? ""
            let orgRaw = (json["org"] as? String) ?? ""
            var asnStr = ""
            var ispStr = orgRaw
            if orgRaw.hasPrefix("AS"), let spaceIdx = orgRaw.firstIndex(of: " ") {
                asnStr = orgRaw
                ispStr = String(orgRaw[orgRaw.index(after: spaceIdx)...]).trimmingCharacters(in: .whitespaces)
            }
            return PurityClassifier.buildPurityInfo(
                ip: resolvedIP,
                countryCode: country,
                city: city,
                isp: ispStr,
                org: orgRaw,
                asn: asnStr,
                isMobile: false,
                isProxy: false,
                isVPN: false,
                isTor: false,
                isAbuser: false,
                isHosting: false,
                explicitASNType: nil
            )
        } catch {
            return nil
        }
    }

    // MARK: - 增强源（HTTPS）：api.ipapi.is（429/5xx 自动 5 分钟熔断冷却）

    private func enrichWithIPAPIIs(base: IPPurityInfo) async -> IPPurityInfo {
        guard !isInCooldown("api.ipapi.is"), Self.isValidIPLiteral(base.ip) else {
            return base
        }
        var comps = URLComponents()
        comps.scheme = "https"
        comps.host = "api.ipapi.is"
        comps.path = "/"
        comps.queryItems = [URLQueryItem(name: "q", value: base.ip)]
        guard let url = comps.url else { return base }

        var req = URLRequest(url: url, timeoutInterval: 3.5)
        req.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse else { return base }
            if http.statusCode == 429 || http.statusCode >= 500 {
                markCooldown("api.ipapi.is")
                return base
            }
            guard http.statusCode == 200,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return base
            }

            let isDC = (json["is_datacenter"] as? Bool) ?? false
            let isProxy = (json["is_proxy"] as? Bool) ?? false
            let isVPN = (json["is_vpn"] as? Bool) ?? false
            let isTor = (json["is_tor"] as? Bool) ?? false
            let isAbuser = (json["is_abuser"] as? Bool) ?? false
            let isMobile = (json["is_mobile"] as? Bool) ?? false

            var explicitType: String? = nil
            var asnStr = base.asn
            if let asnDict = json["asn"] as? [String: Any] {
                explicitType = asnDict["type"] as? String
                if asnStr.isEmpty, let num = asnDict["asn"], let org = asnDict["org"] as? String {
                    asnStr = "AS\(num) \(org)"
                }
            }
            if explicitType == nil, let compDict = json["company"] as? [String: Any] {
                explicitType = compDict["type"] as? String
            }

            let baseHadProxy = base.riskFlags.contains("代理/VPN")
            let baseHadHosting = base.riskFlags.contains("机房托管")

            return PurityClassifier.buildPurityInfo(
                ip: base.ip,
                countryCode: base.countryCode,
                city: base.city,
                isp: base.isp,
                org: "",
                asn: asnStr,
                isMobile: isMobile || base.ispType.contains("移动"),
                isProxy: baseHadProxy || isProxy,
                isVPN: isVPN,
                isTor: isTor,
                isAbuser: isAbuser,
                isHosting: baseHadHosting || isDC,
                explicitASNType: explicitType
            )
        } catch {
            return base
        }
    }
}
