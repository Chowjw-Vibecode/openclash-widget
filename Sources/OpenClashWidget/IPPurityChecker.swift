import Foundation
import SharedKit

final class IPPurityChecker {
    private let session: URLSession

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8.0
        config.timeoutIntervalForResource = 12.0
        config.waitsForConnectivity = false
        // 必须走系统/软路由代理，才能测出经过 OpenClash 分流后的真实落地出口 IP
        self.session = URLSession(configuration: config)
    }

    /// 探测当前默认出口（命中默认海外代理规则；若某探测源意外走 CN 直连则自动跳过，防止错挂到海外节点）
    func probeDefault() async -> IPPurityInfo? {
        if let primary = await queryIPAPI(ip: nil), primary.countryCode.uppercased() != "CN" {
            return await enrichWithIPAPIIs(base: primary)
        }
        if let fallback = await probeIPWhoIs(ip: nil), fallback.countryCode.uppercased() != "CN" {
            return await enrichWithIPAPIIs(base: fallback)
        }
        // 第三/四兜底：使用必然命中海外代理规则的 Cloudflare 域名（不用 1.1.1.1，避免走 DIRECT 直连）
        for traceURL in ["https://www.cloudflare.com/cdn-cgi/trace", "https://dash.cloudflare.com/cdn-cgi/trace"] {
            if let exitIP = await fetchTraceIP(urlString: traceURL) {
                if let info = await queryIPAPI(ip: exitIP), info.countryCode.uppercased() != "CN" {
                    return await enrichWithIPAPIIs(base: info)
                }
                if let info = await probeIPWhoIs(ip: exitIP), info.countryCode.uppercased() != "CN" {
                    return await enrichWithIPAPIIs(base: info)
                }
            }
        }
        return nil
    }

    /// 通过命中特定分流规则的 Cloudflare /cdn-cgi/trace 站点拿到该规则的真实出口 IP，再查该 IP 纯净度与风险标记
    func probeForGroup(_ groupName: String) async -> IPPurityInfo? {
        let urls = Self.traceURLs(for: groupName)
        guard !urls.isEmpty else { return nil }
        for urlStr in urls {
            if let exitIP = await fetchTraceIP(urlString: urlStr) {
                if let info = await queryIPAPI(ip: exitIP), info.countryCode.uppercased() != "CN" {
                    return await enrichWithIPAPIIs(base: info)
                }
                if let fallback = await probeIPWhoIs(ip: exitIP), fallback.countryCode.uppercased() != "CN" {
                    return await enrichWithIPAPIIs(base: fallback)
                }
            }
        }
        return nil
    }

    static func traceURLs(for groupName: String) -> [String] {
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

    static func isDefaultLikeGroup(_ groupName: String) -> Bool {
        let upper = groupName.uppercased()
        return groupName.contains("默认")
            || groupName.contains("节点选择")
            || groupName.contains("代理")
            || groupName.contains("漏网之鱼")
            || upper == "PROXY"
            || upper == "GLOBAL"
            || upper == "FINAL"
    }

    private func fetchTraceIP(urlString: String) async -> String? {
        guard let url = URL(string: urlString) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 8.0)
        req.setValue("curl/8.0", forHTTPHeaderField: "User-Agent")
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let text = String(data: data, encoding: .utf8) else {
                return nil
            }
            for line in text.components(separatedBy: .newlines) {
                if line.hasPrefix("ip=") {
                    let ip = String(line.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !ip.isEmpty { return ip }
                }
            }
            return nil
        } catch {
            return nil
        }
    }

    // MARK: - 主源：ip-api.com（含 ASN、ISP、Mobile、Proxy、Hosting）

    private func queryIPAPI(ip: String?) async -> IPPurityInfo? {
        let pathPart = (ip != nil && !ip!.isEmpty) ? "/\(ip!)" : ""
        guard let url = URL(string: "http://ip-api.com/json\(pathPart)?fields=status,countryCode,city,isp,org,as,asname,mobile,proxy,hosting,query") else {
            return nil
        }
        do {
            let (data, resp) = try await session.data(from: url)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (json["status"] as? String) == "success" else {
                return nil
            }
            let resolvedIP = (json["query"] as? String) ?? ip ?? ""
            let country = (json["countryCode"] as? String) ?? ""
            let city = (json["city"] as? String) ?? ""
            let isp = (json["isp"] as? String) ?? (json["org"] as? String) ?? ""
            let org = (json["org"] as? String) ?? ""
            let asField = (json["as"] as? String) ?? ""
            let isMobile = (json["mobile"] as? Bool) ?? false
            let isProxy = (json["proxy"] as? Bool) ?? false
            let isHostingAPI = (json["hosting"] as? Bool) ?? false

            return Self.buildPurityInfo(
                ip: resolvedIP,
                countryCode: country,
                city: city,
                isp: isp,
                org: org,
                asn: asField,
                isMobile: isMobile,
                isProxy: isProxy,
                isVPN: false,
                isTor: false,
                isAbuser: false,
                isHosting: isHostingAPI,
                explicitASNType: nil
            )
        } catch {
            return nil
        }
    }

    // MARK: - 增强源：api.ipapi.is/?q=<ip>（补充 asn.type / is_abuser / is_vpn / is_tor，429 时无感跳过）

    private func enrichWithIPAPIIs(base: IPPurityInfo) async -> IPPurityInfo {
        guard !base.ip.isEmpty,
              let url = URL(string: "https://api.ipapi.is/?q=\(base.ip)") else {
            return base
        }
        var req = URLRequest(url: url, timeoutInterval: 4.5)
        req.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200,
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

            return Self.buildPurityInfo(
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

    // MARK: - 兜底源：ipwho.is

    private func probeIPWhoIs(ip: String?) async -> IPPurityInfo? {
        let suffix = (ip != nil && !ip!.isEmpty) ? ip! : ""
        guard let url = URL(string: "https://ipwho.is/\(suffix)") else { return nil }
        do {
            let (data, resp) = try await session.data(from: url)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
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

            return Self.buildPurityInfo(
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

    // MARK: - ASN/ISP 性质与风险标记综合判定

    static func buildPurityInfo(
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

        // 常见云厂商 / VPS / 机房中转商关键词（弥补免费库对小众机房的漏标）
        let hostingKeywords = [
            "cloud", "hosting", "datacenter", "data center", "server", "vps",
            "digitalocean", "amazon", "aws", "google", "microsoft", "azure",
            "linode", "akamai connected", "vultr", "choopa", "hetzner", "ovh",
            "oracle", "alibaba", "aliyun", "tencent", "ucloud", "huawei",
            "akari", "sakura", "zenlayer", "dmit", "racknerd", "colocrossing",
            "leaseweb", "cogent", "quadranet", "psychz", "bandwagon", "it7",
            "misaka", "x Tom", "xtom", "hytron", "bwh", "cdn77", "m247", "datapacket"
        ]
        let heuristicHosting = hostingKeywords.contains { combined.contains($0.lowercased()) }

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
}
