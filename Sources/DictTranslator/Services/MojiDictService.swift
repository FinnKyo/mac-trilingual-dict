import Foundation

/// MOJi 辞書（mojidict.com）网页版使用的接口：日语词条、中文反查日语、真人发音。
/// 搜索走 REST 接口；完整词条和发音走 Parse 云函数（匿名可用，REST 的词条接口未登录时只返回第一个义项）
enum MojiDictService {
    private static let parseURL = "https://api.mojidict.com/parse/functions/"
    private static let restURL = "https://api.mojidict.com/app/mojidict"
    private static let applicationId = "E62VyFVLMiW7kvbtVq3p"
    private static let appVersion = "4.6.0"

    static let wordType = 102
    static let exampleType = 103

    private static let deviceId: String = {
        let key = "mojiDeviceId"
        if let id = UserDefaults.standard.string(forKey: key) { return id }
        let id = UUID().uuidString.lowercased()
        UserDefaults.standard.set(id, forKey: key)
        return id
    }()

    private static let searchCache = Cache<[JapaneseCandidate]>()
    private static let entryCache = Cache<JapaneseEntry>()
    /// 音频 CDN 链接可能带时效签名，20 分钟后过期重取
    private static let audioCache = Cache<URL>(countLimit: 200, ttl: 20 * 60)
    private static let searchCoalescer = RequestCoalescer<[JapaneseCandidate]>()
    private static let entryCoalescer = RequestCoalescer<JapaneseEntry>()

    private static let originRegex = try! NSRegularExpression(pattern: #"^[A-Za-z][A-Za-z .\-']*"#)
    private static let rubyNotationRegex = try! NSRegularExpression(
        pattern: #"<ruby[^>]*><rb>(.*?)</rb>.*?<rt[^>]*hiragana="([^"]*)"[^>]*>.*?</ruby>|<span[^>]*>(.*?)</span>"#,
        options: [.dotMatchesLineSeparators]
    )

    // MARK: - 查词

    /// 查日语单词（支持活用形，如「食べた」→「食べる」）。搜索结果和查询不相关时返回 nil。
    /// preferredId：指定同形词里的某一条（点「其他读音」里的なまもの时，查「生物」要显示它而不是せいぶつ）
    static func lookup(_ query: String, preferredId: String? = nil) async throws -> JapaneseEntry? {
        var candidates = try await search(query)
        var match = candidates.first(where: { $0.id == preferredId }) ?? bestMatch(for: query, in: candidates)
        // MOJi 的搜索认不出的活用形（静かだった → 静か）：用本机的形态素分析取原形再查一次
        if match == nil, preferredId == nil, let lemma = JapaneseAnalyzer.dictionaryForm(of: query), lemma != query {
            let again = try await search(lemma)
            if let m = bestMatch(for: lemma, in: again) { candidates = again; match = m }
        }
        guard var best = match else { return nil }
        var entry = try await fetchEntry(id: best.id)
        // 用户投稿的词条（推し、エモい）匿名取不到义项；同一个词常另有一条完整的，换用它
        if entry.senses.isEmpty, preferredId == nil {
            for other in candidates.prefix(5) where other.id != best.id && other.spell == best.spell && other.reading == best.reading {
                if let e = try? await fetchEntry(id: other.id), !e.senses.isEmpty { entry = e; best = other; break }
            }
        }
        // 仍然没有义项时，用搜索结果里的简明中文释义，不能只显示一个词头
        if entry.senses.isEmpty, let gloss = briefGloss(best.excerpt) {
            entry.senses = [.init(chinese: gloss, examples: [])]
        }
        let others = candidates.filter { $0.id != best.id }
        entry.otherReadings = otherReadings(of: entry, from: others)
        entry.related = Array(related(to: entry, from: others.filter { $0.spell != entry.headword }).prefix(6))
        return entry
    }

    /// 写法相同、读音不同的词条（生物：せいぶつ / なまもの / いきもの），同一读音只留一条
    static func otherReadings(of entry: JapaneseEntry, from candidates: [JapaneseCandidate]) -> [JapaneseCandidate] {
        var seen: Set<String> = [(entry.reading ?? entry.headword).hiragana]
        return candidates.filter { c in
            guard c.spell == entry.headword, let r = c.reading else { return false }
            return seen.insert(r.hiragana).inserted
        }
    }

    /// 搜索结果里按读音模糊匹配的词很多（やばい → 夜番、野蛮），只留同音词（读音相同）和同词干的词（食べる → 食べ物）
    static func related(to entry: JapaneseEntry, from candidates: [JapaneseCandidate]) -> [JapaneseCandidate] {
        let reading = (entry.reading ?? entry.headword).hiragana
        let stem = stemOf(entry.headword)
        return candidates.filter { c in
            if (c.reading ?? c.spell).hiragana == reading { return true }
            return !stem.isEmpty && c.spell.hasPrefix(stem)
        }
    }

    /// 中文词的日语对应。词典（有道《现代日汉汉日词典》）给出的对应词逐个在 MOJi 里查到同样写法的词条才采用
    /// （词典的假名是旧式排印，也可能是说明性的短语），再补上 MOJi 搜索结果里释义有这个中文词的
    static func chineseToJapanese(_ word: String) async throws -> ChineseJapaneseEntry? {
        async let searched = search(word)
        let terms = Array(((try? await YoudaoDictService.japaneseTerms(of: word)) ?? []).prefix(6))
        let verified = await withTaskGroup(of: (Int, JapaneseCandidate?).self) { group in
            for (i, term) in terms.enumerated() {
                group.addTask { (i, preferred(spelled: term, in: (try? await search(term)) ?? [])) }
            }
            var found: [(Int, JapaneseCandidate)] = []
            for await (i, c) in group { if let c { found.append((i, c)) } }
            return found.sorted { $0.0 < $1.0 }.map(\.1)
        }
        let candidates = try await searched
        var equivalents: [JapaneseCandidate] = []
        for c in verified + FalseFriendDetector.glossEquivalents(word, candidates: candidates)
        where !equivalents.contains(where: { $0.id == c.id || $0.spell == c.spell }) {
            equivalents.append(c)
        }
        guard !equivalents.isEmpty || !candidates.isEmpty else { return nil }
        return ChineseJapaneseEntry(equivalents: Array(equivalents.prefix(5)), candidates: candidates)
    }

    /// 搜索日语词条。输入中文时返回对应的日语词（「学习」→ 学習、習う、学ぶ…）
    static func search(_ text: String) async throws -> [JapaneseCandidate] {
        if let hit = searchCache[text] { return hit }
        return try await searchCoalescer.run(key: text) {
            if let hit = searchCache[text] { return hit }
            guard let url = HTTP.url(restURL + "/api/v2/search/all", query: ["text": text, "types": String(wordType), "highlight": "false"]) else {
                throw TranslatorError.badResponse
            }
            var req = URLRequest(url: url)
            restHeaders.forEach { req.setValue($0.value, forHTTPHeaderField: $0.key) }
            let candidates = try await HTTP.json(req)["word"]["list"].array.compactMap(parseCandidate)
            searchCache[text] = candidates
            return candidates
        }
    }

    static func fetchEntry(id: String) async throws -> JapaneseEntry {
        if let hit = entryCache[id] { return hit }
        return try await entryCoalescer.run(key: id) {
            if let hit = entryCache[id] { return hit }
            let result = try await callFunction("nlt-fetchManyLatestWords", [
                "itemsJson": [["objectId": id]],
                "skipAccessories": false,
            ])
            guard let item = result["result"].array.first, let entry = parseEntry(item) else { throw TranslatorError.empty }
            entryCache[id] = entry
            return entry
        }
    }

    /// 真人发音的音频地址。type：单词 102，例句 103
    static func audioURL(id: String, type: Int) async throws -> URL {
        let key = "\(type)#\(id)"
        if let hit = audioCache[key] { return hit }
        let result = try await callFunction("fetchTts_v2", ["tarId": id, "tarType": type])
        guard result["code"].string == "200", let s = result["result"]["url"].nonEmptyString, let url = URL(string: s) else {
            throw TranslatorError.empty
        }
        audioCache[key] = url
        return url
    }

    static func invalidateAudioCache(id: String, type: Int) {
        audioCache["\(type)#\(id)"] = nil
    }

    // MARK: - 选择最相关的词条

    /// MOJi 的搜索总会返回一些结果（输入乱码也会），只采用和查询对得上的：
    /// 词头或读音完全一致，或查询是词条的活用形（词干相同、后面只多了假名）
    static func bestMatch(for query: String, in candidates: [JapaneseCandidate]) -> JapaneseCandidate? {
        let q = query.hiragana
        let top = candidates.prefix(5)
        if let exact = top.first(where: { $0.spell.hiragana == q || $0.reading?.hiragana == q }) {
            // 同形异读（車：しゃ / くるま）MOJi 不一定把常用的排在前面：有考试等级标签的那条更常用
            if exact.tags.isEmpty, exact.spell.hiragana == q,
               let common = top.first(where: { $0.spell == exact.spell && !$0.tags.isEmpty }) {
                return common
            }
            return exact
        }
        guard let top = candidates.first else { return nil }
        for form in [top.spell, top.reading].compactMap({ $0?.hiragana }) {
            let stem = stemOf(form)
            guard !stem.isEmpty, q.hasPrefix(stem), q != stem else { continue }
            let rest = q.dropFirst(stem.count)
            if rest.unicodeScalars.allSatisfy(LanguageDetector.isKana) { return top }
        }
        return nil
    }

    /// 搜索结果前几条里写法完全一致的词条；有几条（同形异读）时优先有考试等级标签的
    static func preferred(spelled spell: String, in candidates: [JapaneseCandidate]) -> JapaneseCandidate? {
        let same = candidates.prefix(5).filter { $0.spell == spell }
        return same.first { !$0.tags.isEmpty } ?? same.first
    }

    /// 「[名] 推荐；支持」→「推荐；支持」
    static func briefGloss(_ excerpt: String) -> String? {
        var s = excerpt
        if s.hasPrefix("["), let close = s.firstIndex(of: "]") { s = String(s[s.index(after: close)...]) }
        // 投稿词条的释义偶尔以标点开头（「，感情强烈的」）
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: " 　，,；;、。"))
        return s.isEmpty ? nil : s
    }

    /// MOJi 的读音有时按词素加了空格（新聞：しん ぶん）；词头本身没有空格时去掉
    static func normalizedReading(_ reading: String?, spell: String) -> String? {
        guard let reading, !spell.contains(" "), !spell.contains("　") else { return reading }
        return reading.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "　", with: "")
    }

    /// 去掉词尾的送假名得到词干（食べる → 食べ，たべる → たべ，大丈夫 → 大丈夫）
    private static func stemOf(_ word: String) -> String {
        if word.unicodeScalars.contains(where: LanguageDetector.isCJKIdeograph) {
            var s = Substring(word)
            while let last = s.unicodeScalars.last, LanguageDetector.isKana(last), s.count > 1 { s = s.dropLast() }
            // 留下一个送假名（食べる → 食べ），避免「食」这类过短的词干误配
            let kept = word.prefix(s.count + 1)
            return kept.count < word.count ? String(kept) : String(s)
        }
        return word.count > 2 ? String(word.dropLast()) : ""
    }

    // MARK: - 解析

    /// 搜索结果的标题形如「食べる | たべる ② | N2·N5」；同音词、片假名词有时把写法放在后面：
    /// 「かける | 架ける」「こんぴゅーたー | コンピューター ③」
    static func parseCandidate(_ item: JSONValue) -> JapaneseCandidate? {
        guard let id = item["targetId"].nonEmptyString, let title = item["title"].nonEmptyString else { return nil }
        let parts = title.components(separatedBy: " | ").map { $0.trimmingCharacters(in: .whitespaces) }
        var spell = parts[0]
        var reading: String?
        var tone: String?
        if parts.count > 1 {
            var words: [String] = []
            for w in parts[1].split(separator: " ").map(String.init) {
                if w.unicodeScalars.allSatisfy(isCircledDigit) { tone = w } else { words.append(w) }
            }
            reading = words.isEmpty ? nil : words.joined(separator: " ")
        }
        // 前面是纯平假名、后面是汉字或片假名写法时，后面那个才是词头
        if let r = reading, isAll(spell, katakana: false),
           isAll(r, katakana: true) || r.unicodeScalars.contains(where: LanguageDetector.isCJKIdeograph) {
            reading = spell
            spell = r
        }
        let tags = parts.count > 2 ? parts[2].components(separatedBy: "·").filter { !$0.isEmpty } : []
        reading = normalizedReading(reading, spell: spell)
        return JapaneseCandidate(id: id, spell: spell, reading: reading == spell ? nil : reading, tone: tone,
                                 tags: tags, excerpt: item["excerpt"].nonEmptyString ?? "")
    }

    static func parseEntry(_ item: JSONValue) -> JapaneseEntry? {
        let w = item["word"]
        guard let id = w["objectId"].nonEmptyString, let spell = w["spell"].nonEmptyString else { return nil }
        let pron = normalizedReading(w["pron"].nonEmptyString, spell: spell)
        let excerpt = w["excerpt"].nonEmptyString ?? ""

        // 「[他动·一段] 吃；生活」→ 词性
        var partOfSpeech = ""
        if excerpt.hasPrefix("["), let close = excerpt.firstIndex(of: "]") {
            partOfSpeech = String(excerpt[excerpt.index(after: excerpt.startIndex)..<close])
        }

        let examplesBySense = Dictionary(grouping: item["examples"].array.compactMap { e -> (String, JapaneseEntry.Example)? in
            guard let sid = e["subdetailsId"].nonEmptyString, let title = e["title"].nonEmptyString else { return nil }
            let tokens = e["notationTitle"].nonEmptyString.flatMap(rubyTokens(fromNotation:)) ?? FuriganaService.tokens(for: title)
            let audio = e["objectId"].nonEmptyString.map { PronunciationSource.moji(id: $0, type: exampleType, text: title) }
            return (sid, .init(tokens: tokens, translation: (e["trans"].string ?? "").strippingHTML, audio: audio))
        }, by: \.0).mapValues { $0.map(\.1) }

        let subdetails = item["subdetails"].array
        var origin: String?
        var senses: [JapaneseEntry.Sense] = []
        // lang = ja 的是日文释义（日文解释看国语辞典），不用
        for s in subdetails where s["lang"].string != "ja" {
            guard let sid = s["objectId"].nonEmptyString, let title = s["title"].nonEmptyString?.strippingHTML else { continue }
            var chinese = chineseGloss(title)
            if senses.isEmpty, let (o, rest) = splitOrigin(chinese) { origin = o; chinese = rest }
            senses.append(.init(chinese: chinese, examples: examplesBySense[sid] ?? []))
        }
        guard !senses.isEmpty || !excerpt.isEmpty else { return nil }

        // 片假名词条的平假名转写（如「こんぴゅーたー」）对学习没有帮助，不显示
        let reading: String? = (pron == spell || isAll(spell, katakana: true)) ? nil : pron
        return JapaneseEntry(
            id: id,
            headword: spell,
            reading: reading,
            tone: w["accent"].nonEmptyString,
            romaji: w["romaji"].nonEmptyString,
            examTypes: (w["tags"].string ?? "").components(separatedBy: "#").filter { !$0.isEmpty },
            partOfSpeech: partOfSpeech,
            senses: senses,
            origin: origin,
            audio: .moji(id: id, type: wordType, text: spell)
        )
    }

    /// 「挂上，悬挂（つるす。）」→「挂上，悬挂」：去掉末尾括号里的日文释义
    static func chineseGloss(_ title: String) -> String {
        guard title.hasSuffix("）") else { return title }
        var depth = 0
        var i = title.endIndex
        while i > title.startIndex {
            i = title.index(before: i)
            if title[i] == "）" { depth += 1 }
            if title[i] == "（" { depth -= 1; if depth == 0 { break } }
        }
        guard depth == 0, title[i] == "（" else { return title }
        let inner = title[title.index(after: i)..<title.index(before: title.endIndex)]
        // 只有含假名才算日文（「（幕等）」这类是中文说明）
        guard inner.unicodeScalars.contains(where: LanguageDetector.isKana) else { return title }
        return String(title[..<i]).trimmingCharacters(in: .whitespaces)
    }

    /// 外来语释义开头的原词：「computer（电子）计算机，电脑」→（computer, （电子）计算机，电脑）
    private static func splitOrigin(_ chinese: String) -> (String, String)? {
        guard let m = originRegex.firstMatch(in: chinese, range: NSRange(chinese.startIndex..., in: chinese)),
              let r = Range(m.range, in: chinese) else { return nil }
        let origin = chinese[r].trimmingCharacters(in: .whitespaces)
        let rest = chinese[r.upperBound...].trimmingCharacters(in: .whitespaces)
        guard origin.count >= 2, !rest.isEmpty else { return nil }
        return (origin, rest)
    }

    /// MOJi 例句自带的注音（<ruby><rb>食べ</rb>…<rt hiragana="たべ">），比本地分词更准确
    static func rubyTokens(fromNotation html: String) -> [RubyToken]? {
        let ns = html as NSString
        var tokens: [RubyToken] = []
        for m in rubyNotationRegex.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            if m.range(at: 1).location != NSNotFound {
                let surface = ns.substring(with: m.range(at: 1)).strippingHTML
                let reading = ns.substring(with: m.range(at: 2))
                tokens += reading.isEmpty ? [RubyToken(surface: surface, reading: nil)]
                                          : FuriganaService.splitOkurigana(surface: surface, reading: reading)
            } else if m.range(at: 3).location != NSNotFound {
                tokens.append(RubyToken(surface: ns.substring(with: m.range(at: 3)).strippingHTML, reading: nil))
            }
        }
        return tokens.isEmpty ? nil : FuriganaService.merge(tokens)
    }

    private static func isCircledDigit(_ s: Unicode.Scalar) -> Bool {
        (0x2460...0x2473).contains(s.value) || s.value == 0x24EA || (0x24F5...0x24FE).contains(s.value)
    }

    private static func isAll(_ s: String, katakana: Bool) -> Bool {
        let range: ClosedRange<UInt32> = katakana ? 0x30A0...0x30FF : 0x3040...0x309F
        return !s.isEmpty && s.unicodeScalars.allSatisfy { range.contains($0.value) || $0.value == 0x30FC }
    }

    // MARK: - 请求

    private static var restHeaders: [String: String] {
        [
            "User-Agent": HTTP.userAgent,
            "Origin": "https://www.mojidict.com",
            "Referer": "https://www.mojidict.com/",
            "X-MOJI-OS": "PCWeb",
            "X-MOJI-APP-VERSION": appVersion,
            "X-MOJI-DEVICE-ID": deviceId,
        ]
    }

    private static func callFunction(_ name: String, _ params: [String: Any]) async throws -> JSONValue {
        var body = params
        body["_ApplicationId"] = applicationId
        body["_ClientVersion"] = "js3.4.1"
        body["g_os"] = "PCWeb"
        body["g_ver"] = "v\(appVersion)"
        let req = try HTTP.postJSON(URL(string: parseURL + name)!, body: body, headers: ["Origin": "https://www.mojidict.com"])
        return try await HTTP.json(req)["result"]
    }
}
