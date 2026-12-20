import Foundation

/// Weblio 辞書网页上的《デジタル大辞泉》（小学館）：详细的日文释义（国语辞典）
enum WeblioService {
    struct RawEntry: Sendable {
        var title: String
        var heading: String
        var lines: [String]
    }

    /// 按词头缓存整页解析出的全部大辞泉条目（同形异读词切换读音时零网络开销；查不到缓存为空数组）
    private static let pageCache = Cache<[RawEntry]>()
    private static let coalescer = RequestCoalescer<[RawEntry]>()

    // 预编译正则，兼容有/无引号的属性、属性顺序变化及额外 class
    private static let entryRegex = try! NSRegularExpression(
        pattern: #"<h2\b([^>]*\bclass=(?:"[^"]*\bmidashigo\b[^"]*"|midashigo\b)[^>]*)>((?:(?!</h2>).)*)</h2>\s*<div\b[^>]*\bclass=(?:"[^"]*\bSgkdj\b[^"]*"|Sgkdj\b)[^>]*>"#,
        options: [.dotMatchesLineSeparators]
    )
    private static let titleAttrRegex = try! NSRegularExpression(pattern: #"\btitle=(?:"([^"]*)"|'([^']*)'|([^\s>]+))"#)
    private static let divTagRegex = try! NSRegularExpression(pattern: #"</?div\b"#)
    private static let paragraphRegex = try! NSRegularExpression(pattern: #"<p[^>]*>(.*?)</p>"#, options: [.dotMatchesLineSeparators])
    private static let whitespaceRegex = try! NSRegularExpression(pattern: #"\s+"#)
    private static let historicalKanaRegex = try! NSRegularExpression(pattern: #"〔[^〕]*〕"#)
    private static let numericEntityRegex = try! NSRegularExpression(pattern: #"&#(x?)([0-9a-fA-F]+);"#)

    /// 查不到（或页面里没有大辞泉的条目）时返回 nil。reading：同形异读词（生物：せいぶつ / なまもの）按读音取对应的条目
    static func daijisen(_ word: String, reading: String? = nil) async throws -> KokugoEntry? {
        let entries = try await fetchEntries(for: word)
        return selectEntry(from: entries, word: word, reading: reading)
    }

    private static func fetchEntries(for word: String) async throws -> [RawEntry] {
        if let hit = pageCache[word] { return hit }
        return try await coalescer.run(key: word) {
            if let hit = pageCache[word] { return hit }
            guard let url = URL(string: "https://www.weblio.jp/content/" + HTTP.encodeQueryValue(word)) else { return [] }
            let entries: [RawEntry]
            do {
                let data = try await HTTP.get(url, referer: "https://www.weblio.jp/")
                entries = parseAllDaijisen(String(decoding: data, as: UTF8.self))
            } catch TranslatorError.http(404) {
                entries = []   // 没有这个词
            }
            pageCache[word] = entries
            return entries
        }
    }

    /// 页面里每个辞典的条目是「<h2 class=midashigo title="掛ける">か・ける【掛ける／懸ける】</h2><div class=Sgkdj>…</div>」，
    /// Sgkdj 即大辞泉。同音词（掛ける、欠ける、駆ける…）、同形词（せい‐ぶつ【生物】、なま‐もの【生物】）各有一条，
    /// 优先取词头、读音都一致的，其次词头一致的
    static func parseDaijisen(_ html: String, word: String, reading: String? = nil) -> KokugoEntry? {
        selectEntry(from: parseAllDaijisen(html), word: word, reading: reading)
    }

    static func parseAllDaijisen(_ html: String) -> [RawEntry] {
        let ns = html as NSString
        let matches = entryRegex.matches(in: html, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return [] }
        return matches.map { m in
            let attrs = ns.substring(with: m.range(at: 1))
            let title = extractTitle(from: attrs)
            let heading = ns.substring(with: m.range(at: 2)).strippingHTML.trimmingCharacters(in: .whitespacesAndNewlines)
            let lines = paragraphs(blockContent(ns, from: m.range.location + m.range.length))
            return RawEntry(title: title, heading: heading, lines: lines)
        }
    }

    private static func selectEntry(from entries: [RawEntry], word: String, reading: String?) -> KokugoEntry? {
        guard !entries.isEmpty else { return nil }
        let sameWord = entries.filter { $0.title == word }
        let sameReading = reading.flatMap { r in sameWord.first { headingReading($0.heading) == r.hiragana } }
        var chosen = sameReading ?? sameWord.first ?? entries[0]

        // 只有一行「［動カ五（四）］⇒ゆく」的是参见条目（い・く【行く】），正文在同一页的另一条里
        if chosen.lines.count == 1, let target = redirectTarget(chosen.lines[0]),
           let real = entries.first(where: { $0.heading != chosen.heading && headingReading($0.heading) == target && !$0.lines.isEmpty }) {
            chosen = real
        }
        return chosen.lines.isEmpty ? nil : KokugoEntry(heading: chosen.heading, lines: chosen.lines)
    }

    private static func extractTitle(from attrs: String) -> String {
        let ns = attrs as NSString
        guard let m = titleAttrRegex.firstMatch(in: attrs, range: NSRange(location: 0, length: ns.length)) else { return "" }
        for g in 1...3 where m.range(at: g).location != NSNotFound {
            return ns.substring(with: m.range(at: g))
        }
        return ""
    }

    /// 标题里的读音：「なま‐もの【生物】」→「なまもの」，「だい‐じょうぶ〔‐ヂヤウブ〕【大丈夫】」→「だいじょうぶ」
    static func headingReading(_ heading: String) -> String {
        var kana = heading.components(separatedBy: "【").first ?? heading
        // 〔 〕里是历史假名遣
        kana = historicalKanaRegex.stringByReplacingMatches(in: kana, range: NSRange(kana.startIndex..., in: kana), withTemplate: "")
        return kana.filter { !"‐・-･ 　".contains($0) }.hiragana
    }

    /// 「［動カ五（四）］⇒ゆく」→「ゆく」
    static func redirectTarget(_ line: String) -> String? {
        guard let arrow = line.range(of: "⇒") else { return nil }
        let target = line[arrow.upperBound...].trimmingCharacters(in: .whitespaces).hiragana
        return !target.isEmpty && target.unicodeScalars.allSatisfy(LanguageDetector.isKana) ? target : nil
    }

    /// 从 <div class=Sgkdj> 之后取到与之配对的 </div>（中间可能嵌套 div）
    private static func blockContent(_ ns: NSString, from start: Int) -> String {
        let rest = ns.substring(from: start)
        let restNS = rest as NSString
        var depth = 1
        var offset = 0
        while offset < restNS.length,
              let m = divTagRegex.firstMatch(in: rest, range: NSRange(location: offset, length: restNS.length - offset)) {
            let isClose = restNS.substring(with: NSRange(location: m.range.location, length: 2)) == "</"
            depth += isClose ? -1 : 1
            if depth == 0 { return restNS.substring(to: m.range.location) }
            offset = m.range.location + m.range.length
        }
        return rest
    }

    /// 段落转成文本行。「１」「２」这类单独成段的义项编号并到下一行；读音行（読み方：…）不要
    private static func paragraphs(_ body: String) -> [String] {
        let ns = body as NSString
        var lines: [String] = []
        var pendingNumber: String?
        for m in paragraphRegex.matches(in: body, range: NSRange(location: 0, length: ns.length)) {
            let decoded = decodeEntities(ns.substring(with: m.range(at: 1)).strippingHTML)
            let text = whitespaceRegex.stringByReplacingMatches(in: decoded, range: NSRange(decoded.startIndex..., in: decoded), withTemplate: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, !text.hasPrefix("読み方：") else { continue }
            if text.count <= 3, text.allSatisfy({ $0.isNumber }) {
                pendingNumber = text
                continue
            }
            if let n = pendingNumber {
                lines.append("\(n) \(text)")
                pendingNumber = nil
            } else {
                lines.append(text)
            }
        }
        return lines
    }

    private static func decodeEntities(_ s: String) -> String {
        guard s.contains("&#") else { return s }
        var out = s
        for m in numericEntityRegex.matches(in: s, range: NSRange(location: 0, length: (s as NSString).length)).reversed() {
            let ns = out as NSString
            let hex = ns.substring(with: m.range(at: 1)) == "x"
            guard let v = UInt32(ns.substring(with: m.range(at: 2)), radix: hex ? 16 : 10), let u = Unicode.Scalar(v) else { continue }
            out = ns.replacingCharacters(in: m.range, with: String(u))
        }
        return out
    }
}
