import Foundation

enum OpenClashAPIError: LocalizedError {
    case invalidURL
    case httpError(Int, String)
    case decodingError
    case unreachable(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "API 地址格式无效"
        case .httpError(let code, let msg):
            if code == 401 { return "Secret 认证失败 (401)" }
            return "接口返回错误 (\(code)) \(msg)"
        case .decodingError:
            return "OpenClash 响应解析失败"
        case .unreachable(let detail):
            return "无法连接软路由：\(detail)"
        }
    }
}

final class OpenClashClient {
    private let session: URLSession

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 3.5
        config.timeoutIntervalForResource = 5.0
        config.waitsForConnectivity = false
        // 直连局域网，绝不走系统代理，防止代理挂了导致连不上软路由本身
        config.connectionProxyDictionary = [:]
        self.session = URLSession(configuration: config)
    }

    private func normalizedBaseURL(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !s.isEmpty && !s.hasPrefix("http://") && !s.hasPrefix("https://") {
            s = "http://" + s
        }
        while s.hasSuffix("/") {
            s.removeLast()
        }
        return s
    }

    func extractHost(from raw: String) -> String? {
        let normalized = normalizedBaseURL(raw)
        return URL(string: normalized)?.host
    }

    private func makeRequest(url: URL, method: String = "GET", secret: String, body: Data? = nil, timeout: TimeInterval = 3.5) -> URLRequest {
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = method
        if !secret.isEmpty {
            req.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return req
    }

    private func perform(_ request: URLRequest) async throws -> Data {
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw OpenClashAPIError.unreachable("非 HTTP 响应")
            }
            guard (200...299).contains(http.statusCode) else {
                let text = String(data: data, encoding: .utf8) ?? ""
                throw OpenClashAPIError.httpError(http.statusCode, text)
            }
            return data
        } catch let apiError as OpenClashAPIError {
            throw apiError
        } catch {
            throw OpenClashAPIError.unreachable(error.localizedDescription)
        }
    }

    func fetchMode(baseURL: String, secret: String) async throws -> String {
        let base = normalizedBaseURL(baseURL)
        guard let url = URL(string: "\(base)/configs") else {
            throw OpenClashAPIError.invalidURL
        }
        let data = try await perform(makeRequest(url: url, secret: secret))
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let mode = json["mode"] as? String {
            return mode.lowercased()
        }
        return "rule"
    }

    func setMode(_ mode: String, baseURL: String, secret: String) async throws {
        let base = normalizedBaseURL(baseURL)
        guard let url = URL(string: "\(base)/configs") else {
            throw OpenClashAPIError.invalidURL
        }
        let body = try JSONSerialization.data(withJSONObject: ["mode": mode])
        _ = try await perform(makeRequest(url: url, method: "PATCH", secret: secret, body: body))
    }

    func fetchVersion(baseURL: String, secret: String) async throws -> String {
        let base = normalizedBaseURL(baseURL)
        guard let url = URL(string: "\(base)/version") else {
            throw OpenClashAPIError.invalidURL
        }
        let data = try await perform(makeRequest(url: url, secret: secret))
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let version = json["version"] as? String {
            return version
        }
        return "OpenClash"
    }

    func fetchProxies(baseURL: String, secret: String) async throws -> (proxies: [String: ProxyNodeInfo], orderedGroups: [String]) {
        let base = normalizedBaseURL(baseURL)
        guard let url = URL(string: "\(base)/proxies") else {
            throw OpenClashAPIError.invalidURL
        }
        let data = try await perform(makeRequest(url: url, secret: secret))
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let proxiesDict = root["proxies"] as? [String: [String: Any]] else {
            throw OpenClashAPIError.decodingError
        }

        var result: [String: ProxyNodeInfo] = [:]
        for (name, obj) in proxiesDict {
            let type = obj["type"] as? String ?? ""
            let now = obj["now"] as? String
            let all = obj["all"] as? [String] ?? []
            var lastDelay: Int? = nil
            if let history = obj["history"] as? [[String: Any]], let last = history.last {
                if let d = last["delay"] as? Int, d > 0 {
                    lastDelay = d
                }
            }
            result[name] = ProxyNodeInfo(name: name, type: type, now: now, all: all, lastDelay: lastDelay)
        }

        // 优先使用 GLOBAL 中的顺序，过滤出策略组
        var ordered: [String] = []
        if let globalGroup = result["GLOBAL"] {
            for candidate in globalGroup.all {
                if let node = result[candidate], node.isSelectableGroup, candidate != "GLOBAL" {
                    ordered.append(candidate)
                }
            }
        }
        // 补全可能未在 GLOBAL 中列出的策略组
        let existing = Set(ordered)
        let extra = result.values
            .filter { $0.isSelectableGroup && $0.name != "GLOBAL" && !existing.contains($0.name) }
            .map { $0.name }
            .sorted()
        ordered.append(contentsOf: extra)

        return (result, ordered)
    }

    private static let rfc3986Unreserved = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))

    private func encodePathSegment(_ segment: String) -> String? {
        segment.addingPercentEncoding(withAllowedCharacters: Self.rfc3986Unreserved)
    }

    func testDelay(nodeName: String, baseURL: String, secret: String, testURL: String, timeoutMs: Int = 2000) async -> Int? {
        let upper = nodeName.uppercased()
        if upper == "DIRECT" || upper == "REJECT" || upper == "REJECT-DROP" || upper == "PASS" {
            return nil
        }

        let base = normalizedBaseURL(baseURL)
        guard let encodedName = encodePathSegment(nodeName),
              var comps = URLComponents(string: base) else {
            return nil
        }
        comps.percentEncodedPath = "/proxies/\(encodedName)/delay"
        comps.queryItems = [
            URLQueryItem(name: "timeout", value: String(timeoutMs)),
            URLQueryItem(name: "url", value: testURL.isEmpty ? "http://www.gstatic.com/generate_204" : testURL)
        ]
        guard let url = comps.url else { return nil }

        do {
            let data = try await perform(makeRequest(url: url, secret: secret, timeout: TimeInterval(timeoutMs) / 1000.0 + 1.5))
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let delay = json["delay"] as? Int, delay > 0 {
                return delay
            }
            return nil
        } catch {
            return nil
        }
    }

    func testDelays(nodeNames: [String], baseURL: String, secret: String, testURL: String, timeoutMs: Int = 2000) async -> [String: Int?] {
        let uniqueNames = Array(Set(nodeNames)).filter { name in
            let u = name.uppercased()
            return u != "DIRECT" && u != "REJECT" && u != "REJECT-DROP" && u != "PASS"
        }
        return await withTaskGroup(of: (String, Int?).self) { group in
            for name in uniqueNames {
                group.addTask { [weak self] in
                    let delay = await self?.testDelay(
                        nodeName: name,
                        baseURL: baseURL,
                        secret: secret,
                        testURL: testURL,
                        timeoutMs: timeoutMs
                    )
                    return (name, delay)
                }
            }
            var map: [String: Int?] = [:]
            for await (name, delay) in group {
                map[name] = delay
            }
            return map
        }
    }

    func selectProxy(groupName: String, nodeName: String, baseURL: String, secret: String) async throws {
        let base = normalizedBaseURL(baseURL)
        guard let encodedGroup = encodePathSegment(groupName),
              var comps = URLComponents(string: base) else {
            throw OpenClashAPIError.invalidURL
        }
        comps.percentEncodedPath = "/proxies/\(encodedGroup)"
        guard let url = comps.url else {
            throw OpenClashAPIError.invalidURL
        }
        let body = try JSONSerialization.data(withJSONObject: ["name": nodeName])
        _ = try await perform(makeRequest(url: url, method: "PUT", secret: secret, body: body))
    }

    // MARK: - 嵌套策略组穿透解析

    static func resolveLeaf(for groupName: String, proxies: [String: ProxyNodeInfo]) -> (selectedChild: String, leaf: String, testableTarget: String, isNested: Bool) {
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

    static func sortCandidates(
        _ candidates: [String],
        proxies: [String: ProxyNodeInfo],
        priorityKeywords: [String] = [],
        regionOrder: [String] = ["SG", "HK", "US", "JP", "TW"],
        customOrder: [String] = []
    ) -> [String] {
        // 先按默认智能规则排序
        let normalizedKeywords = priorityKeywords
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() }
            .filter { !$0.isEmpty }

        func matchesPriority(_ name: String) -> Bool {
            guard !normalizedKeywords.isEmpty else { return false }
            let upper = name.uppercased()
            return normalizedKeywords.contains { upper.contains($0) }
        }

        func tier(for name: String) -> Int {
            let upper = name.uppercased()
            if upper == "DIRECT" || upper == "REJECT" || upper == "REJECT-DROP" || upper == "PASS" {
                return 3
            }
            let isPriority = matchesPriority(name)
            if let info = proxies[name] {
                if info.isGroup {
                    if isPriority {
                        return 0
                    }
                    let lower = name.lowercased()
                    if info.isAutoTestGroup || lower.contains("auto") || lower.contains("smart") || lower.contains("fast") || name.contains("自动") {
                        return 1
                    }
                    return 2
                }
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

        // 用户手动拖拽过的节点严格按 customOrder 排在前面，新增节点跟在后面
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

    static func evaluateHealth(for leafName: String, delayMs: Int?) -> HealthStatus {
        let upper = leafName.uppercased()
        if upper == "DIRECT" || upper == "REJECT" || upper == "REJECT-DROP" || upper == "PASS" {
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
}
