import Foundation

/// 各服务返回的 JSON 结构多变（同一字段可能是字符串、数组或对象），用宽松的方式读取。
struct JSONValue: @unchecked Sendable {
    let raw: Any?

    init(_ raw: Any?) { self.raw = raw }

    subscript(key: String) -> JSONValue {
        JSONValue((raw as? [String: Any])?[key])
    }

    /// 存在且不是空容器 / 空字符串
    var hasContent: Bool {
        switch raw {
        case let d as [String: Any]: return !d.isEmpty
        case let a as [Any]: return !a.isEmpty
        case let s as String: return !s.isEmpty
        case nil, is NSNull: return false
        default: return true
        }
    }

    var array: [JSONValue] {
        if let arr = raw as? [Any] { return arr.map(JSONValue.init) }
        if raw is [String: Any] { return [self] }
        return []
    }

    var string: String? {
        if let s = raw as? String { return s }
        if let n = raw as? NSNumber { return n.stringValue }
        return nil
    }

    var nonEmptyString: String? {
        guard let s = string?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        return s
    }

    var stringArray: [String] {
        array.compactMap { $0.nonEmptyString }
    }

    /// 把任意嵌套结构里的文本拼接起来（字符串、数组、{"#text": ...}）
    var flattenedText: String {
        JSONValue.flatten(raw).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func flatten(_ any: Any?) -> String {
        switch any {
        case let s as String:
            return s
        case let n as NSNumber:
            return n.stringValue
        case let arr as [Any]:
            return arr.map { flatten($0) }.joined()
        case let dict as [String: Any]:
            if let t = dict["#text"] { return flatten(t) }
            if let i = dict["i"] { return flatten(i) }
            if let l = dict["l"] { return flatten(l) }
            return ""
        default:
            return ""
        }
    }
}

private let htmlTagRegex = try! NSRegularExpression(pattern: "<[^>]+>")

extension String {
    /// 片假名转平假名（比较读音用）
    var hiragana: String {
        applyingTransform(.hiraganaToKatakana, reverse: true) ?? self
    }

    /// 去掉返回内容中的 <b> 等 HTML 标签
    var strippingHTML: String {
        htmlTagRegex.stringByReplacingMatches(in: self, range: NSRange(startIndex..., in: self), withTemplate: "")
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")   // 必须最后替换，否则「&amp;lt;」会被还原两次
    }
}
