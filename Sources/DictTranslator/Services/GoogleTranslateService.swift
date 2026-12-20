import Foundation
import Network

/// Google 翻译免费网页接口（translate_a/single, client=gtx），只用于中日语言识别
actor GoogleTranslateService {
    static let shared = GoogleTranslateService()

    /// 被限流（429 / 人机验证）或连不上（超时等）后按指数退避暂停使用，避免国内无代理环境每 2 分钟卡一次超时
    private var blockedUntil = Date.distantPast
    private var consecutiveUnreachable = 0
    private var pathMonitor: NWPathMonitor?

    private init() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { _ in
            Task { await GoogleTranslateService.shared.resetBackoff() }
        }
        monitor.start(queue: DispatchQueue(label: "dict.google.net", qos: .utility))
        pathMonitor = monitor
    }

    static var isBlocked: Bool {
        get async { await shared.checkBlocked() }
    }

    private func checkBlocked() -> Bool {
        Date() < blockedUntil
    }

    private func resetBackoff() {
        consecutiveUnreachable = 0
        blockedUntil = Date.distantPast
    }

    /// 让 Google 自动识别源语言，返回 zh / ja / en；其他语言返回 nil
    static func detect(_ text: String) async throws -> Lang? {
        try await shared.performDetect(text)
    }

    private func performDetect(_ text: String) async throws -> Lang? {
        let root: JSONValue
        do {
            root = try await request(text)
            consecutiveUnreachable = 0
        } catch {
            noteFailure(error)
            throw error
        }
        switch root["src"].string?.lowercased() {
        case "zh", "zh-cn", "zh-tw", "zh-hans", "zh-hant": return .zh
        case "ja": return .ja
        case "en": return .en
        default: return nil
        }
    }

    private func request(_ text: String) async throws -> JSONValue {
        let url = HTTP.url("https://translate.googleapis.com/translate_a/single", query: [
            "client": "gtx", "sl": "auto", "tl": "en", "dt": "t", "dj": "1", "ie": "UTF-8", "oe": "UTF-8",
        ])!
        return try await HTTP.json(HTTP.postForm(url, ["q": text]), session: HTTP.detectSession)
    }

    private func noteFailure(_ error: Error) {
        if isRateLimited(error) {
            blockedUntil = Date().addingTimeInterval(600)
        } else if isUnreachable(error) {
            consecutiveUnreachable += 1
            // 指数退避：2 分钟 → 10 分钟 → 30 分钟；切换网络/开关代理时由 NWPathMonitor 自动重置
            let intervals: [TimeInterval] = [120, 600, 1800]
            let delay = intervals[min(consecutiveUnreachable - 1, intervals.count - 1)]
            blockedUntil = Date().addingTimeInterval(delay)
        }
    }

    private func isUnreachable(_ error: Error) -> Bool {
        let ns = error as NSError
        guard ns.domain == NSURLErrorDomain else { return false }
        return [NSURLErrorTimedOut, NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost,
                NSURLErrorNetworkConnectionLost].contains(ns.code)
    }

    private func isRateLimited(_ error: Error) -> Bool {
        if case TranslatorError.http(let code) = error, code == 429 || code == 403 || code == 503 { return true }
        if case TranslatorError.badResponse = error { return true }   // 被重定向到人机验证页面
        return false
    }
}
