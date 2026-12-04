import Foundation
import SharedKit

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

final class OpenClashClient: Sendable {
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
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let mode = json["mode"] as? String else {
            throw OpenClashAPIError.decodingError
        }
        return mode.lowercased()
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
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = json["version"] as? String else {
            throw OpenClashAPIError.decodingError
        }
        return version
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

        var ordered: [String] = []
        if let globalGroup = result["GLOBAL"] {
            for candidate in globalGroup.all {
                if let node = result[candidate], node.isSelectableGroup, candidate != "GLOBAL" {
                    ordered.append(candidate)
                }
            }
        }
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
        if ProxyLogic.isSpecialNode(nodeName) {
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
        let uniqueNames = Array(Set(nodeNames)).filter { !ProxyLogic.isSpecialNode($0) }
        return await withTaskGroup(of: (String, Int?).self) { group in
            for name in uniqueNames {
                group.addTask { [self] in
                    let delay = await self.testDelay(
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
}
