import Foundation

/// 为日文文本生成假名注音：优先用 MeCab + IPADic（带词的原形，可点击查词），
/// 词典不可用时退回系统分词器（CFStringTokenizer，多音字、数量词常读错）
enum FuriganaService {
    /// 后台线程生成假名注音，避免长文分词或首次加载 IPADic 时阻塞主线程
    static func tokensAsync(for text: String) async -> [RubyToken] {
        guard !text.isEmpty else { return [] }
        return await Task.detached(priority: .userInitiated) {
            tokens(for: text)
        }.value
    }

    static func tokens(for text: String) -> [RubyToken] {
        guard !text.isEmpty else { return [] }
        guard let morphemes = JapaneseAnalyzer.analyze(text) else { return systemTokens(for: text) }

        var result: [RubyToken] = []
        var word: (index: Int, lemma: String)?
        for (i, m) in JapaneseNumerals.apply(morphemes).enumerated() {
            if let lemma = m.lemma {
                word = (i, lemma)
            } else if !m.attachesToPrevious {
                word = nil
            }
            var pieces = [RubyToken(surface: m.surface, reading: nil)]
            if containsKanji(m.surface), let r = m.reading {
                pieces = splitOkurigana(surface: m.surface, reading: r)
            }
            for var p in pieces {
                p.lemma = word?.lemma
                p.word = word?.index
                result.append(p)
            }
        }
        return merge(result)
    }

    static func systemTokens(for text: String) -> [RubyToken] {
        let cfText = text as CFString
        let fullRange = CFRange(location: 0, length: CFStringGetLength(cfText))
        guard let tokenizer = CFStringTokenizerCreate(
            kCFAllocatorDefault, cfText, fullRange,
            kCFStringTokenizerUnitWordBoundary, Locale(identifier: "ja") as CFLocale
        ) else {
            return [RubyToken(surface: text, reading: nil)]
        }

        let ns = text as NSString
        var result: [RubyToken] = []
        var cursor = 0

        while true {
            let type = CFStringTokenizerAdvanceToNextToken(tokenizer)
            if type.isEmpty { break }
            let range = CFStringTokenizerGetCurrentTokenRange(tokenizer)
            guard range.location != kCFNotFound, range.length > 0 else { continue }
            if range.location > cursor {
                result.append(RubyToken(surface: ns.substring(with: NSRange(location: cursor, length: range.location - cursor)), reading: nil))
            }
            let surface = ns.substring(with: NSRange(location: range.location, length: range.length))
            cursor = range.location + range.length

            guard containsKanji(surface),
                  let latin = CFStringTokenizerCopyCurrentTokenAttribute(tokenizer, kCFStringTokenizerAttributeLatinTranscription) as? String,
                  let hira = latinToHiragana(latin)
            else {
                result.append(RubyToken(surface: surface, reading: nil))
                continue
            }
            result.append(contentsOf: splitOkurigana(surface: surface, reading: hira))
        }
        if cursor < ns.length {
            result.append(RubyToken(surface: ns.substring(from: cursor), reading: nil))
        }
        return merge(result)
    }

    static func containsKanji(_ s: String) -> Bool {
        s.unicodeScalars.contains(where: LanguageDetector.isCJKIdeograph)
    }

    static func latinToHiragana(_ latin: String) -> String? {
        let m = NSMutableString(string: latin) as CFMutableString
        guard CFStringTransform(m, nil, kCFStringTransformLatinHiragana, false) else { return nil }
        let s = m as String
        // 转换失败时会残留拉丁字母，此时不显示注音
        if s.unicodeScalars.contains(where: { LanguageDetector.isLatinLetter($0) }) { return nil }
        return s
    }

    /// 把「食べる/たべる」拆成「食(た)」+「べる」，让注音只标在汉字上
    static func splitOkurigana(surface: String, reading: String) -> [RubyToken] {
        let sChars = Array(surface)
        var rChars = Array(reading)
        let sHira = sChars.map { String($0).hiragana }
        // 片假名的长音符号在读音里可能写成母音（ビール / びいる）
        func same(_ i: Int, _ r: Character) -> Bool {
            sHira[i] == String(r) || (sHira[i] == "ー" && "あいうえおぁぃぅぇぉー".contains(r))
        }

        // 公共前缀（假名开头，如「お茶」）
        var prefix = 0
        while prefix < sChars.count, prefix < rChars.count,
              !containsKanji(String(sChars[prefix])),
              same(prefix, rChars[prefix]) {
            prefix += 1
        }
        // 公共后缀（送假名）
        var suffix = 0
        while suffix < sChars.count - prefix, suffix < rChars.count - prefix,
              !containsKanji(String(sChars[sChars.count - 1 - suffix])),
              same(sChars.count - 1 - suffix, rChars[rChars.count - 1 - suffix]) {
            suffix += 1
        }
        var out: [RubyToken] = []
        if prefix > 0 { out.append(RubyToken(surface: String(sChars[0..<prefix]), reading: nil)) }
        let coreSurface = String(sChars[prefix..<(sChars.count - suffix)])
        rChars = Array(rChars[prefix..<(rChars.count - suffix)])
        let coreReading = String(rChars)
        if !coreSurface.isEmpty {
            out.append(RubyToken(surface: coreSurface,
                                 reading: (coreReading.isEmpty || coreReading == coreSurface) ? nil : coreReading))
        }
        if suffix > 0 { out.append(RubyToken(surface: String(sChars[(sChars.count - suffix)...]), reading: nil)) }
        return out
    }

    /// 合并相邻的无注音片段（同属一个词或都不可点击），减少视图数量
    static func merge(_ tokens: [RubyToken]) -> [RubyToken] {
        var out: [RubyToken] = []
        for t in tokens {
            if t.reading == nil, let last = out.last, last.reading == nil, last.word == t.word {
                out[out.count - 1].surface += t.surface
            } else {
                out.append(t)
            }
        }
        return out
    }
}
