import Foundation

/// Bing 翻译网页接口（ttranslatev3）。先从 bing.com/translator 页面取 IG / IID / token，有效期约 1 小时
@MainActor
enum BingTranslateService {
    private struct Credentials: Sendable {
        /// 国内访问 www.bing.com 可能被重定向到 cn.bing.com，token 与域名配套
        var host: String
        var ig: String
        var iid: String
        var key: String
        var token: String
        var expires: Date
    }
    private static var credentials: Credentials?
    /// 中、日两个译文同时开始查询时共用同一次取 token
    private static var pendingCredentials: Task<Credentials, Error>?

    private static let igRegex = try! NSRegularExpression(pattern: #"IG:"([0-9A-Fa-f]+)""#)
    private static let iidRegex = try! NSRegularExpression(pattern: #"data-iid="(translator\.[0-9]+)""#)
    private static let helperRegex = try! NSRegularExpression(pattern: #"params_AbusePreventionHelper\s*=\s*\[([^\]]+)\]"#)

    /// 网页 cookie 要和 token 配套，用独立 session 保存
    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        config.httpCookieStorage = HTTPCookieStorage()
        return URLSession(configuration: config)
    }()

    /// 网页接口单次最多 1000 字符，长文由 MachineTranslator 先切好段
    static func translate(_ text: String, from: Lang, to: Lang) async throws -> String {
        let creds = try await currentCredentials()
        do {
            return try await request(text, from: from, to: to, credentials: creds)
        } catch TranslatorError.badResponse {
            // token 过期或失效时页面会返回空结果 / 错误码，重新取一次；凭证获取本身失败时不会重复请求
            credentials = nil
            return try await request(text, from: from, to: to, credentials: try await currentCredentials())
        } catch TranslatorError.http(let code) where code == 401 || code == 403 {
            credentials = nil
            return try await request(text, from: from, to: to, credentials: try await currentCredentials())
        }
    }

    private static func currentCredentials() async throws -> Credentials {
        if let c = credentials, Date() < c.expires { return c }
        let task: Task<Credentials, Error>
        if let pending = pendingCredentials {
            task = pending
        } else {
            let created = Task {
                let c = try await fetchCredentials()
                credentials = c
                return c
            }
            pendingCredentials = created
            task = created
            Task {
                _ = try? await created.value
                if pendingCredentials == created { pendingCredentials = nil }
            }
        }
        return try await HTTP.awaitCancellable(task)
    }

    private static func fetchCredentials() async throws -> Credentials {
        let (data, resp) = try await HTTP.send(URLRequest(url: URL(string: "https://www.bing.com/translator")!), session: session)
        guard let html = String(data: data, encoding: .utf8),
              let ig = firstMatch(igRegex, in: html),
              let iid = firstMatch(iidRegex, in: html),
              let helper = firstMatch(helperRegex, in: html)
        else { throw TranslatorError.badResponse }
        // [key, "token", 有效期毫秒]
        let parts = helper.split(separator: ",").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\" ")) }
        guard parts.count >= 2 else { throw TranslatorError.badResponse }
        let ttl = parts.count >= 3 ? (Double(parts[2]) ?? 3_600_000) / 1000 : 3600
        return Credentials(host: resp.url?.host ?? "www.bing.com", ig: ig, iid: iid, key: parts[0], token: parts[1],
                           expires: Date().addingTimeInterval(max(60, ttl - 120)))
    }

    private static func request(_ text: String, from: Lang, to: Lang, credentials c: Credentials) async throws -> String {
        guard let url = HTTP.url("https://\(c.host)/ttranslatev3", query: ["isVertical": "1", "IG": c.ig, "IID": c.iid]) else {
            throw TranslatorError.badResponse
        }
        var req = HTTP.postForm(url, ["fromLang": from.bingCode, "to": to.bingCode, "text": text, "token": c.token, "key": c.key])
        req.setValue("https://\(c.host)/translator", forHTTPHeaderField: "Referer")
        let root = try await HTTP.json(req, session: session)
        guard let result = root.array.first?["translations"].array.first?["text"].string else {
            throw TranslatorError.badResponse
        }
        return result
    }

    private static func firstMatch(_ re: NSRegularExpression, in text: String) -> String? {
        guard let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let r = Range(m.range(at: 1), in: text) else { return nil }
        return String(text[r])
    }
}
