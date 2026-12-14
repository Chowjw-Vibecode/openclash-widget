import Foundation
import SharedKit

enum OpenClashAPIError: LocalizedError {
    case invalidURL
    case httpError(Int, String)
    case decodingError
    case unreachable(String)
    case unauthorizedEndpoint(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "API 地址格式无效"
        case .httpError(let code, _):
            if code == 401 || code == 403 { return "Secret 认证失败 (\(code))" }
            return "控制器接口返回错误 (HTTP \(code))"
        case .decodingError:
            return "OpenClash 响应解析失败"
        case .unreachable(let detail):
            return "无法连接软路由：\(detail)"
        case .unauthorizedEndpoint(let url):
            return "发现需认证控制器 \(url)，请先在「设置」中确认绑定该地址"
        }
    }

    var isAuthenticationRejection: Bool {
        switch self {
        case .unauthorizedEndpoint:
            return true
        case .httpError(let code, _):
            return code == 401 || code == 403
        default:
            return false
        }
    }
}

enum ControllerProbeOutcome: Sendable {
    case openNoAuth(version: String)
    case requiresClashAuth
    case notController(Error)
}

/// 经身份核验与授权门禁签发的控制器会话令牌：
/// credential 与 isStillAuthorized 为 fileprivate，确保免认证目标全程空凭据，且每次实际发出携带密钥的请求前实时复核绑定仍然有效。
struct BoundControllerTarget: Sendable, Equatable {
    let baseURL: String
    let requiresAuth: Bool
    fileprivate let credential: String
    fileprivate let isStillAuthorized: @Sendable () async -> Bool

    static func == (lhs: BoundControllerTarget, rhs: BoundControllerTarget) -> Bool {
        lhs.baseURL == rhs.baseURL
            && lhs.requiresAuth == rhs.requiresAuth
            && lhs.credential == rhs.credential
    }
}

enum BoundedHTTPTransferError: Error {
    case responseTooLarge(limit: Int)
    case missingResponse
}

/// 严格限额与可选禁止重定向的 HTTP 读取器：在流式接收阶段即按字节上限拦截超大回包并取消任务，避免内存放大
final class BoundedDataTaskDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let maxBytes: Int
    private let allowRedirects: Bool
    private let lock = NSLock()
    private var buffer = Data()
    private var response: URLResponse?
    private var continuation: CheckedContinuation<(Data, URLResponse), Error>?
    private var exceededLimit = false

    init(maxBytes: Int, allowRedirects: Bool) {
        self.maxBytes = maxBytes
        self.allowRedirects = allowRedirects
    }

    func run(request: URLRequest, configuration: URLSessionConfiguration) async throws -> (Data, URLResponse) {
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        let task = session.dataTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                lock.lock()
                self.continuation = cont
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            task.cancel()
            session.invalidateAndCancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(allowRedirects ? request : nil)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        if response.expectedContentLength > Int64(maxBytes) {
            lock.lock()
            exceededLimit = true
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        lock.lock()
        self.response = response
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        if buffer.count + data.count > maxBytes {
            exceededLimit = true
            lock.unlock()
            dataTask.cancel()
            return
        }
        buffer.append(data)
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        defer { session.finishTasksAndInvalidate() }
        lock.lock()
        let cont = continuation
        continuation = nil
        let didExceed = exceededLimit
        let capturedResp = response
        let capturedData = buffer
        lock.unlock()

        guard let cont else { return }
        if didExceed {
            cont.resume(throwing: BoundedHTTPTransferError.responseTooLarge(limit: maxBytes))
            return
        }
        if let error {
            cont.resume(throwing: error)
            return
        }
        guard let capturedResp else {
            cont.resume(throwing: BoundedHTTPTransferError.missingResponse)
            return
        }
        cont.resume(returning: (capturedData, capturedResp))
    }
}

final class OpenClashClient: Sendable {
    private static let maxControllerResponseBytes = 4 * 1024 * 1024
    private static let maxProbeResponseBytes = 64 * 1024

    private func makeSessionConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 3.5
        config.timeoutIntervalForResource = 5.0
        config.waitsForConnectivity = false
        // 直连局域网，绝不走系统代理，防止代理挂了导致连不上软路由本身
        config.connectionProxyDictionary = [:]
        return config
    }

    init() {}

    static func normalizeControllerURL(_ raw: String) -> String {
        ProxyLogic.normalizeControllerURL(raw)
    }

    static func matchesPort(_ raw: String, expectedPort: Int) -> Bool {
        ProxyLogic.controllerURLMatchesPort(raw, expectedPort: expectedPort)
    }

    func extractHost(from raw: String) -> String? {
        let normalized = Self.normalizeControllerURL(raw)
        return URL(string: normalized)?.host
    }

    private func makeRequest(url: URL, method: String = "GET", credential: String, body: Data? = nil, timeout: TimeInterval = 3.5) -> URLRequest {
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = method
        if !credential.isEmpty {
            req.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return req
    }

    private func perform(_ request: URLRequest, verifying target: BoundControllerTarget) async throws -> Data {
        try Task.checkCancellation()
        if target.requiresAuth || !target.credential.isEmpty {
            guard await target.isStillAuthorized() else {
                throw CancellationError()
            }
            try Task.checkCancellation()
        }
        do {
            let delegate = BoundedDataTaskDelegate(
                maxBytes: Self.maxControllerResponseBytes,
                allowRedirects: false
            )
            let (data, response) = try await delegate.run(request: request, configuration: makeSessionConfiguration())
            guard let http = response as? HTTPURLResponse else {
                throw OpenClashAPIError.unreachable("非 HTTP 响应")
            }
            guard (200...299).contains(http.statusCode) else {
                throw OpenClashAPIError.httpError(http.statusCode, "")
            }
            return data
        } catch BoundedHTTPTransferError.responseTooLarge {
            throw OpenClashAPIError.unreachable("控制器响应体超出安全体积上限")
        } catch is CancellationError {
            throw CancellationError()
        } catch let urlErr as URLError where urlErr.code == .cancelled {
            throw CancellationError()
        } catch let apiError as OpenClashAPIError {
            throw apiError
        } catch {
            throw OpenClashAPIError.unreachable("网络请求失败 (\( (error as NSError).code ))")
        }
    }

    /// 零密钥身份预检：绝不附带 Bearer Secret，先确认对端是免认证控制器、需认证 Clash 控制器还是非目标主机
    func probeControllerIdentity(baseURL: String) async -> ControllerProbeOutcome {
        let normalized = Self.normalizeControllerURL(baseURL)
        guard let url = ProxyLogic.buildControllerURL(baseURL: normalized, encodedSubpath: "/version") else {
            return .notController(OpenClashAPIError.invalidURL)
        }
        let req = makeRequest(url: url, credential: "", timeout: 2.5)
        do {
            let delegate = BoundedDataTaskDelegate(
                maxBytes: Self.maxProbeResponseBytes,
                allowRedirects: false
            )
            let (data, response) = try await delegate.run(request: req, configuration: makeSessionConfiguration())
            guard let http = response as? HTTPURLResponse else {
                return .notController(OpenClashAPIError.unreachable("非 HTTP 响应"))
            }
            if (200...299).contains(http.statusCode),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let version = json["version"] as? String,
               !version.isEmpty {
                return .openNoAuth(version: version)
            }
            if http.statusCode == 401,
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               json["message"] is String {
                return .requiresClashAuth
            }
            let text = String(data: data, encoding: .utf8) ?? ""
            return .notController(OpenClashAPIError.httpError(http.statusCode, text))
        } catch {
            return .notController(OpenClashAPIError.unreachable(error.localizedDescription))
        }
    }

    /// 唯一合法的控制器会话签发入口：
    /// 1) 免认证控制器全程绑定空凭据（即使档案中存有 Secret 也绝不外发）；
    /// 2) 需认证控制器必须在零密钥预检返回后、构造 Authorization 请求前，通过 authorizeSecretBeforeSend 实时复核当前配置代次、取消状态与端点授权。
    func connectAuthorizedTarget(
        baseURL: String,
        authorizeSecretBeforeSend: @escaping @Sendable (String) async throws -> String,
        isStillAuthorized: @escaping @Sendable () async -> Bool
    ) async throws -> (target: BoundControllerTarget, version: String) {
        let normalized = Self.normalizeControllerURL(baseURL)
        guard !normalized.isEmpty else {
            throw OpenClashAPIError.invalidURL
        }
        try Task.checkCancellation()
        let probe = await probeControllerIdentity(baseURL: normalized)
        try Task.checkCancellation()
        switch probe {
        case .openNoAuth(let ver):
            return (
                BoundControllerTarget(
                    baseURL: normalized,
                    requiresAuth: false,
                    credential: "",
                    isStillAuthorized: isStillAuthorized
                ),
                ver
            )
        case .requiresClashAuth:
            let approvedSecret = try await authorizeSecretBeforeSend(normalized)
            try Task.checkCancellation()
            guard !approvedSecret.isEmpty else {
                throw OpenClashAPIError.httpError(401, "")
            }
            guard let url = ProxyLogic.buildControllerURL(baseURL: normalized, encodedSubpath: "/version") else {
                throw OpenClashAPIError.invalidURL
            }
            let candidateTarget = BoundControllerTarget(
                baseURL: normalized,
                requiresAuth: true,
                credential: approvedSecret,
                isStillAuthorized: isStillAuthorized
            )
            let data = try await perform(makeRequest(url: url, credential: approvedSecret), verifying: candidateTarget)
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let version = json["version"] as? String,
                  !version.isEmpty else {
                throw OpenClashAPIError.decodingError
            }
            return (candidateTarget, version)
        case .notController(let err):
            throw err
        }
    }

    func fetchMode(target: BoundControllerTarget) async throws -> String {
        guard let url = ProxyLogic.buildControllerURL(baseURL: target.baseURL, encodedSubpath: "/configs") else {
            throw OpenClashAPIError.invalidURL
        }
        let data = try await perform(makeRequest(url: url, credential: target.credential), verifying: target)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let mode = json["mode"] as? String else {
            throw OpenClashAPIError.decodingError
        }
        return mode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    func setMode(_ mode: String, target: BoundControllerTarget) async throws {
        guard let url = ProxyLogic.buildControllerURL(baseURL: target.baseURL, encodedSubpath: "/configs") else {
            throw OpenClashAPIError.invalidURL
        }
        let body = try JSONSerialization.data(withJSONObject: ["mode": mode])
        _ = try await perform(makeRequest(url: url, method: "PATCH", credential: target.credential, body: body), verifying: target)
    }

    func fetchProxies(target: BoundControllerTarget) async throws -> (proxies: [String: ProxyNodeInfo], orderedGroups: [String]) {
        guard let url = ProxyLogic.buildControllerURL(baseURL: target.baseURL, encodedSubpath: "/proxies") else {
            throw OpenClashAPIError.invalidURL
        }
        let data = try await perform(makeRequest(url: url, credential: target.credential), verifying: target)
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

    func testDelay(nodeName: String, target: BoundControllerTarget, testURL: String, timeoutMs: Int = 2000) async throws -> Int? {
        if Task.isCancelled || ProxyLogic.isSpecialNode(nodeName) {
            return nil
        }
        guard let encodedName = encodePathSegment(nodeName),
              let url = ProxyLogic.buildControllerURL(
                baseURL: target.baseURL,
                encodedSubpath: "/proxies/\(encodedName)/delay",
                queryItems: [
                    URLQueryItem(name: "timeout", value: String(timeoutMs)),
                    URLQueryItem(name: "url", value: testURL.isEmpty ? "http://www.gstatic.com/generate_204" : testURL)
                ]
              ) else {
            return nil
        }

        do {
            let data = try await perform(
                makeRequest(url: url, credential: target.credential, timeout: TimeInterval(timeoutMs) / 1000.0 + 1.5),
                verifying: target
            )
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let delay = json["delay"] as? Int, delay > 0 {
                return delay
            }
            return nil
        } catch let apiError as OpenClashAPIError where apiError.isAuthenticationRejection {
            throw apiError
        } catch {
            return nil
        }
    }

    func testDelays(nodeNames: [String], target: BoundControllerTarget, testURL: String, timeoutMs: Int = 2000) async throws -> [String: Int?] {
        if Task.isCancelled { return [:] }
        let uniqueNames = Array(Set(nodeNames)).filter { !ProxyLogic.isSpecialNode($0) }
        return try await withThrowingTaskGroup(of: (String, Int?).self) { group in
            for name in uniqueNames {
                if Task.isCancelled { break }
                group.addTask { [self] in
                    guard !Task.isCancelled else { return (name, nil) }
                    let delay = try await self.testDelay(
                        nodeName: name,
                        target: target,
                        testURL: testURL,
                        timeoutMs: timeoutMs
                    )
                    return (name, delay)
                }
            }
            var map: [String: Int?] = [:]
            for try await (name, delay) in group {
                map[name] = delay
            }
            return map
        }
    }

    func selectProxy(groupName: String, nodeName: String, target: BoundControllerTarget) async throws {
        guard let encodedGroup = encodePathSegment(groupName),
              let url = ProxyLogic.buildControllerURL(baseURL: target.baseURL, encodedSubpath: "/proxies/\(encodedGroup)") else {
            throw OpenClashAPIError.invalidURL
        }
        let body = try JSONSerialization.data(withJSONObject: ["name": nodeName])
        _ = try await perform(makeRequest(url: url, method: "PUT", credential: target.credential, body: body), verifying: target)
    }
}
