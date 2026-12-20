import Foundation

enum HTTP {
    static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        config.requestCachePolicy = .useProtocolCachePolicy
        config.urlCache = URLCache(memoryCapacity: 8 * 1024 * 1024, diskCapacity: 0)
        return URLSession(configuration: config)
    }()

    /// 语言检测是查询的前置步骤，超时要短，失败就换下一个服务
    static let detectSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 3
        config.timeoutIntervalForResource = 4
        return URLSession(configuration: config)
    }()

    /// 查询参数值的百分号编码。URLComponents 不会编码「+」（服务器会当成空格），所以自己编码
    static func encodeQueryValue(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
    }

    static func url(_ base: String, query: KeyValuePairs<String, String>) -> URL? {
        let qs = query.map { "\($0.key)=\(encodeQueryValue($0.value))" }.joined(separator: "&")
        return URL(string: base + "?" + qs)
    }

    static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"

    static func get(_ url: URL, referer: String? = nil, session: URLSession = HTTP.session) async throws -> Data {
        var req = URLRequest(url: url)
        if let referer { req.setValue(referer, forHTTPHeaderField: "Referer") }
        return try await send(req, session: session).data
    }

    /// 发送请求（未指定 User-Agent 时用浏览器的），非 2xx 状态码抛出 TranslatorError.http
    static func send(_ request: URLRequest, session: URLSession = HTTP.session) async throws -> (data: Data, response: URLResponse) {
        var req = request
        if req.value(forHTTPHeaderField: "User-Agent") == nil { req.setValue(userAgent, forHTTPHeaderField: "User-Agent") }
        do {
            return try await sendOnce(req, session: session)
        } catch where isTransient(error) && session !== detectSession && !Task.isCancelled {
            // 连接中断、服务器偶发 5xx（Weblio 常见）多半再试一次就好，不必让用户去点「重试」
            try await Task.sleep(nanoseconds: 300_000_000)
            return try await sendOnce(req, session: session)
        }
    }

    private static func sendOnce(_ req: URLRequest, session: URLSession) async throws -> (data: Data, response: URLResponse) {
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw TranslatorError.http(http.statusCode)
        }
        return (data, resp)
    }

    /// 值得马上重试的失败。超时不算（已经等了很久）；语言检测的请求要快，也不重试
    static func isTransient(_ error: Error) -> Bool {
        if case TranslatorError.http(let code) = error { return [500, 502, 503, 504].contains(code) }
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain && [NSURLErrorNetworkConnectionLost, NSURLErrorCannotConnectToHost,
                                                 NSURLErrorDNSLookupFailed, NSURLErrorSecureConnectionFailed].contains(ns.code)
    }

    /// 发送请求并解析 JSON
    static func json(_ request: URLRequest, session: URLSession = HTTP.session) async throws -> JSONValue {
        let data = try await send(request, session: session).data
        guard let obj = try? JSONSerialization.jsonObject(with: data) else { throw TranslatorError.badResponse }
        return JSONValue(obj)
    }

    /// 带 JSON 请求体的 POST
    static func postJSON(_ url: URL, body: Any, headers: [String: String] = [:]) throws -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        headers.forEach { req.setValue($0.value, forHTTPHeaderField: $0.key) }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        return req
    }

    /// 表单编码的 POST
    static func postForm(_ url: URL, _ form: KeyValuePairs<String, String>) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded;charset=UTF-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = form.map { "\($0.key)=\(encodeQueryValue($0.value))" }.joined(separator: "&").data(using: .utf8)
        return req
    }

    /// 异步等待一个共享 Task，同时允许当前调用方被取消时立即返回 CancellationError，而不中断共享 Task 本身
    static func awaitCancellable<T: Sendable>(_ task: Task<T, Error>) async throws -> T {
        try Task.checkCancellation()
        let box = CancellableWaitBox<T>()
        Task {
            do { box.finish(.success(try await task.value)) }
            catch { box.finish(.failure(error)) }
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                box.install(cont)
            }
        } onCancel: {
            box.finish(.failure(CancellationError()))
        }
    }
}

private final class CancellableWaitBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var result: Result<T, Error>?

    func install(_ cont: CheckedContinuation<T, Error>) {
        let ready: Result<T, Error>? = lock.withLock {
            if let r = result { return r }
            continuation = cont
            return nil
        }
        if let ready { cont.resume(with: ready) }
    }

    func finish(_ r: Result<T, Error>) {
        let cont: CheckedContinuation<T, Error>? = lock.withLock {
            guard result == nil else { return nil }
            result = r
            let c = continuation
            continuation = nil
            return c
        }
        cont?.resume(with: r)
    }
}

/// NSCache 只能存对象，这里包一层以便缓存结构体、可选值；支持条目上限与可选过期时间（TTL）
final class Cache<Value>: @unchecked Sendable {
    private final class Box {
        let value: Value
        let expiresAt: Date?
        init(_ v: Value, expiresAt: Date?) {
            self.value = v
            self.expiresAt = expiresAt
        }
    }
    private let storage = NSCache<NSString, Box>()
    private let ttl: TimeInterval?

    init(countLimit: Int = 500, ttl: TimeInterval? = nil) {
        self.ttl = ttl
        storage.countLimit = countLimit
    }

    subscript(key: String) -> Value? {
        get {
            guard let box = storage.object(forKey: key as NSString) else { return nil }
            if let exp = box.expiresAt, Date() >= exp {
                storage.removeObject(forKey: key as NSString)
                return nil
            }
            return box.value
        }
        set {
            if let newValue {
                let exp = ttl.map { Date().addingTimeInterval($0) }
                storage.setObject(Box(newValue, expiresAt: exp), forKey: key as NSString)
            } else {
                storage.removeObject(forKey: key as NSString)
            }
        }
    }

    func removeAll() {
        storage.removeAllObjects()
    }
}

/// 合并并发的相同请求，避免同一时间对同一 key 发出重复网络请求；单个调用方取消时不影响其他等待者
actor RequestCoalescer<Value: Sendable> {
    private var inFlight: [String: Task<Value, Error>] = [:]

    func run(key: String, operation: @escaping @Sendable () async throws -> Value) async throws -> Value {
        let task: Task<Value, Error>
        if let existing = inFlight[key] {
            task = existing
        } else {
            let created = Task {
                try await operation()
            }
            inFlight[key] = created
            task = created
            Task {
                _ = try? await created.value
                self.clear(key: key, task: created)
            }
        }
        return try await HTTP.awaitCancellable(task)
    }

    private func clear(key: String, task: Task<Value, Error>) {
        if inFlight[key] == task { inFlight[key] = nil }
    }
}

enum TranslatorError: LocalizedError {
    case http(Int)
    case badResponse
    case empty
    case unavailable(String)

    var errorDescription: String? {
        switch self {
        case .http(let code): return "网络请求失败（HTTP \(code)）"
        case .badResponse: return "返回数据无法解析"
        case .empty: return "没有结果"
        case .unavailable(let msg): return msg
        }
    }
}

extension Error {
    var friendlyMessage: String {
        if let e = self as? LocalizedError, let d = e.errorDescription { return d }
        let ns = self as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorNotConnectedToInternet: return "网络未连接"
            case NSURLErrorTimedOut: return "请求超时"
            case NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost: return "无法连接服务器"
            case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateHasBadDate,
                 NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasUnknownRoot,
                 NSURLErrorServerCertificateNotYetValid: return "服务器证书异常，暂时无法连接"
            default: return "网络错误（\(ns.code)）"
            }
        }
        return ns.localizedDescription
    }
}
