import Foundation

/// 有道词典网页版 jsonapi：英汉、汉英词典与发音；日语的收录情况只用于中日语言识别（日语词条见 MojiDictService）
enum YoudaoDictService {
    /// le: "en" 英汉/汉英, "ja" 日汉/汉日（只用于语言识别的收录判断）
    private static let cache = Cache<JSONValue>()
    private static let coalescer = RequestCoalescer<JSONValue>()
    private static let parenRegex = try! NSRegularExpression(pattern: #"\([^)]*\)|（[^）]*）"#)
    private static let posRegex = try! NSRegularExpression(pattern: #"^((?:[a-z]+\.\s*(?:&|和|/)?\s*)+)\s*(.+)$"#, options: [.dotMatchesLineSeparators])

    static func fetch(_ query: String, le: String, session: URLSession = HTTP.session) async throws -> JSONValue {
        // 同一个词在返回、重试、补充词条时会重复查询，缓存成功的结果
        let key = "\(le)|\(query)"
        if let hit = cache[key] { return hit }
        return try await coalescer.run(key: key) {
            if let hit = cache[key] { return hit }
            guard let url = HTTP.url("https://dict.youdao.com/jsonapi",
                                     query: ["q": query, "le": le, "client": "web", "keyfrom": "webdict"]) else {
                throw TranslatorError.badResponse
            }
            var req = URLRequest(url: url)
            req.setValue("https://dict.youdao.com/", forHTTPHeaderField: "Referer")
            let value = try await HTTP.json(req, session: session)
            cache[key] = value
            return value
        }
    }

    struct Presence {
        var japanese: Bool      // 日汉词典收录
        var chinese: Bool       // 汉日词典收录
        var hasJLPTLevel: Bool  // 是日语能力考试词汇
    }

    /// 一个汉字词在日语词典、中文词典里分别有没有收录（同一次请求，结果会缓存供后续查词复用）。
    /// 只有一边收录时可以据此判断语言；网络失败返回 nil
    static func presence(of word: String) async -> Presence? {
        guard let root = try? await fetch(word, le: "ja", session: HTTP.detectSession) else { return nil }
        return Presence(
            japanese: root["newjc"]["word"].hasContent || root["jc"]["word"].hasContent,
            chinese: root["cj"]["word"].hasContent || root["newcj"].hasContent,
            hasJLPTLevel: !root["newjc"]["exam_type"].stringArray.isEmpty
        )
    }

    // MARK: - 中 → 日

    /// 《现代日汉汉日词典》里中文词的日语对应词，按义项顺序（走 → 歩く、歩む、行く、動く…）。
    /// 与 presence 是同一个请求（共用缓存）。这本词典的假名是旧式排印（ベツド、おつと），调用方需用 MOJi 校验
    static func japaneseTerms(of word: String) async throws -> [String] {
        parseJapaneseTerms(try await fetch(word, le: "ja"))
    }

    static func parseJapaneseTerms(_ root: JSONValue) -> [String] {
        var terms: [String] = []
        for tr in (root["cj"]["word"].array.first ?? JSONValue(nil))["trs"].array {
            // 每个义项形如「歩く。歩む。行く。」「主人。夫(おつと)。」「(助数詞)枚。」
            let text = tr["tr"].array.first?["l"]["i"].flattenedText ?? ""
            for part in text.components(separatedBy: CharacterSet(charactersIn: "。；;，,、")) {
                var t = part.trimmingCharacters(in: .whitespaces)
                // 「(助数詞)枚」这类带用法标注的是别的义项（量词等），不是对应词；词后的括号是读音（夫(おつと)），去掉
                if t.hasPrefix("(") || t.hasPrefix("（") { continue }
                t = parenRegex.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: "")
                    .trimmingCharacters(in: .whitespaces)
                if !t.isEmpty, !terms.contains(t) { terms.append(t) }
            }
        }
        return terms
    }

    // MARK: - 英 → 中

    static func lookupEnglish(_ word: String) async throws -> EnglishEntry? {
        parseEnglish(try await fetch(word, le: "en"), query: word)
    }

    static func parseEnglish(_ root: JSONValue, query: String) -> EnglishEntry? {
        let ec = root["ec"]
        let w = ec["word"].array.first ?? JSONValue(nil)

        var defs: [EnglishEntry.Definition] = []
        for tr in w["trs"].array {
            for t in tr["tr"].array {
                let text = t["l"]["i"].flattenedText
                guard !text.isEmpty else { continue }
                defs.append(splitPOS(text))
            }
        }

        let forms: [EnglishEntry.WordForm] = w["wfs"].array.compactMap { item in
            let wf = item["wf"]
            guard let name = wf["name"].nonEmptyString, let value = wf["value"].nonEmptyString else { return nil }
            return EnglishEntry.WordForm(name: name, value: value)
        }

        let phrases: [EnglishEntry.Phrase] = root["phrs"]["phrs"].array.prefix(8).compactMap { item in
            let phr = item["phr"]
            let head = phr["headword"]["l"]["i"].flattenedText
            let meaning = phr["trs"].array.map { $0["tr"]["l"]["i"].flattenedText }.filter { !$0.isEmpty }.joined(separator: "；")
            guard !head.isEmpty, !meaning.isEmpty else { return nil }
            return EnglishEntry.Phrase(phrase: head, meaning: meaning)
        }

        let sentences: [EnglishEntry.Sentence] = root["blng_sents_part"]["sentence-pair"].array.prefix(3).compactMap { item in
            let en = (item["sentence-eng"].string ?? item["sentence"].string ?? "").strippingHTML
            let zh = (item["sentence-translation"].string ?? "").strippingHTML
            guard !en.isEmpty, !zh.isEmpty else { return nil }
            return EnglishEntry.Sentence(english: en, chinese: zh)
        }

        let web = webTranslations(root, query: query)

        let headword = w["return-phrase"]["l"]["i"].flattenedText
        let simple = root["simple"]["word"].array.first ?? JSONValue(nil)
        let uk = w["ukphone"].nonEmptyString ?? simple["ukphone"].nonEmptyString
        let us = w["usphone"].nonEmptyString ?? simple["usphone"].nonEmptyString

        guard !defs.isEmpty || !web.isEmpty else { return nil }
        return EnglishEntry(
            word: headword.isEmpty ? query : headword,
            ukPhone: uk, usPhone: us,
            examTypes: ec["exam_type"].stringArray,
            definitions: defs,
            wordForms: forms,
            phrases: phrases,
            sentences: sentences,
            webTranslations: defs.isEmpty ? web : []
        )
    }

    /// "v. 跑，奔跑" → (v., 跑，奔跑)
    static func splitPOS(_ text: String) -> EnglishEntry.Definition {
        if let m = posRegex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let r1 = Range(m.range(at: 1), in: text), let r2 = Range(m.range(at: 2), in: text) {
            return .init(pos: text[r1].trimmingCharacters(in: .whitespaces), text: String(text[r2]))
        }
        return .init(pos: "", text: text)
    }

    static func webTranslations(_ root: JSONValue, query: String) -> [String] {
        let items = root["web_trans"]["web-translation"].array
        let match = items.first { $0["key"].string?.lowercased() == query.lowercased() } ?? items.first
        guard let match else { return [] }
        return Array(match["trans"].array.compactMap { $0["value"].nonEmptyString?.strippingHTML }.prefix(5))
    }

    // MARK: - 中 → 英

    static func lookupChineseEnglish(_ word: String) async throws -> ChineseEnglishEntry? {
        parseChineseEnglish(try await fetch(word, le: "en"))
    }

    static func parseChineseEnglish(_ root: JSONValue) -> ChineseEnglishEntry? {
        let w = root["ce"]["word"].array.first ?? JSONValue(nil)
        var items: [ChineseEnglishEntry.Item] = []
        for tr in w["trs"].array {
            for t in tr["tr"].array {
                let l = t["l"]
                // 「i」由纯文本与可点击单词交替组成（如 What␣are␣you…?），先拼回原文，
                // 再按真正的分隔符（;）拆成多个译法
                let words = l["i"].flattenedText
                    .split(whereSeparator: { $0 == ";" || $0 == "；" })
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                let tran = (l["#tran"].string ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "；; "))
                let pos = l["pos"].nonEmptyString ?? ""
                if words.isEmpty && tran.isEmpty { continue }
                items.append(.init(pos: pos, words: words, explanation: tran))
            }
        }
        // 汉英大辞典作为补充
        let w2 = root["ce_new"]["word"].array.first ?? JSONValue(nil)
        if items.isEmpty {
            for tr in w2["trs"].array {
                for t in tr["tr"].array {
                    let text = t["l"]["i"].flattenedText.trimmingCharacters(in: CharacterSet(charactersIn: ":： "))
                    guard !text.isEmpty else { continue }
                    let words = text.split(whereSeparator: { $0 == ";" || $0 == "；" })
                        .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                    items.append(.init(pos: "", words: words, explanation: ""))
                }
            }
        }
        guard !items.isEmpty else { return nil }
        let pinyin = w["phone"].nonEmptyString ?? w2["phone"].nonEmptyString
        return ChineseEnglishEntry(pinyin: pinyin, items: items)
    }

    // MARK: - 发音

    static func englishAudioURL(_ word: String, american: Bool) -> URL? {
        HTTP.url("https://dict.youdao.com/dictvoice", query: ["audio": word, "type": american ? "2" : "1"])
    }
}
