import Foundation
import NaturalLanguage

/// 第二层：汉字为主、文字构成无法定论的文本（学校、寿司、手机、医院…）究竟是中文还是日语。
///
/// 这类文本没有任何单一可靠的信号，所以把几路证据按权重相加，分数为正判日语，否则判中文：
/// - 系统语言识别：判日语时很可靠；判中文时偏向中文，只算弱证据
/// - 有道词典收录：只有日语词典收录 → 日语；只有中文词典收录 → 中文；
///   两边都收录说明中日通用，没有信息；两边都没有多半是中文新词（新冠疫情、抖音）
/// - Google 语言检测（能连上时）
///
/// 权重和阈值来自对 200 多个中日词汇的实测（见 LanguageTests）。
enum LanguageIdentifier {
    struct Result {
        var lang: Lang
        var score: Double
        var trace: [String]
    }

    private enum Weight {
        static let recognizerJapanese = 4.0
        static let recognizerTraditionalChinese = -4.0
        static let recognizerChinese = -1.5
        static let dictionaryJapaneseOnly = 4.0
        static let dictionaryChineseOnly = -3.5
        static let dictionaryMissing = -2.0
        static let jlptLevel = 1.0
        static let inChineseVocabulary = -1.2
        static let outsideChineseVocabulary = 1.0
        static let google = 3.0
        /// 本地证据已经足够，不再发网络请求
        static let confident = 3.5
    }

    private static let recognizerThreshold = 0.7
    /// 只对词和短语查词典
    private static let dictionaryMaxLength = 10
    private static let cache = Cache<Lang>()

    /// 先看文字构成；歧义时才走证据合并
    static func identify(_ text: String) async -> Result {
        if case .certain(let lang) = LanguageDetector.analyze(text) {
            return Result(lang: lang, score: lang == .ja ? .infinity : -.infinity, trace: ["script"])
        }
        return await resolveAmbiguous(text)
    }

    /// 系统自带的中文词向量词表（约 3 万常用词）。日语里的词多半不在其中；词表外的中文新词会被词典缺失扣分抵消
    private static let vocabularyLock = NSLock()
    nonisolated(unsafe) private static var _chineseVocabularyLoaded = false
    nonisolated(unsafe) private static var _chineseVocabulary: NLEmbedding?
    private static let vocabularyMaxLength = 5

    private static func chineseVocabulary() -> NLEmbedding? {
        vocabularyLock.withLock {
            if !_chineseVocabularyLoaded {
                _chineseVocabulary = NLEmbedding.wordEmbedding(for: .simplifiedChinese)
                _chineseVocabularyLoaded = true
            }
            return _chineseVocabulary
        }
    }

    /// 启动后在后台预热词向量词表，避免首次查歧义词时卡顿
    static func prewarm() {
        Task.detached(priority: .utility) { _ = chineseVocabulary() }
    }

    static func vocabularyScore(_ text: String) -> Double {
        guard text.count <= vocabularyMaxLength, let vocabulary = chineseVocabulary() else { return 0 }
        return vocabulary.contains(text) ? Weight.inChineseVocabulary : Weight.outsideChineseVocabulary
    }

    /// 本地证据：系统语言识别（同时支持简体中文、繁体中文与日语）
    static func recognizerScore(_ text: String) -> Double {
        let recognizer = NLLanguageRecognizer()
        recognizer.languageConstraints = [.simplifiedChinese, .traditionalChinese, .japanese]
        recognizer.processString(text)
        let scores = recognizer.languageHypotheses(withMaximum: 3)
        if (scores[.japanese] ?? 0) >= recognizerThreshold { return Weight.recognizerJapanese }
        if (scores[.traditionalChinese] ?? 0) >= recognizerThreshold { return Weight.recognizerTraditionalChinese }
        let zhTotal = (scores[.simplifiedChinese] ?? 0) + (scores[.traditionalChinese] ?? 0)
        if zhTotal >= recognizerThreshold { return Weight.recognizerChinese }
        return 0
    }

    static func resolveAmbiguous(_ text: String) async -> Result {
        if let lang = cache[text] {
            return Result(lang: lang, score: 0, trace: ["cache"])
        }

        // 把 NLLanguageRecognizer 与 NLEmbedding 的 CPU/资产加载移到后台线程，避免阻塞 UI
        let (recScore, vocabScore) = await Task.detached(priority: .userInitiated) {
            (recognizerScore(text), vocabularyScore(text))
        }.value

        var score = 0.0
        var trace: [String] = []
        func add(_ name: String, _ value: Double) {
            guard value != 0 else { return }
            score += value
            trace.append("\(name) \(value > 0 ? "+" : "")\(value)")
        }

        add("recognizer", recScore)
        add("vocabulary", vocabScore)
        // 本地证据已经足够，或取到了网络证据，结论才可靠
        var conclusive = abs(score) >= Weight.confident

        if abs(score) < Weight.confident, !Task.isCancelled {
            let needDict = text.count <= dictionaryMaxLength
            let canUseGoogle = await !GoogleTranslateService.isBlocked

            // 有道词典收录和 Google 探测并发执行，避免通用词（dict-both）串行等待两轮网络 RTT
            async let presenceTask: YoudaoDictService.Presence? = needDict ? YoudaoDictService.presence(of: text) : nil
            async let googleTask: Lang? = canUseGoogle ? (try? await GoogleTranslateService.detect(text)) : nil

            if let presence = await presenceTask {
                conclusive = true
                switch (presence.japanese, presence.chinese) {
                case (true, false): add("dict-ja-only", Weight.dictionaryJapaneseOnly)
                case (false, true): add("dict-zh-only", Weight.dictionaryChineseOnly)
                case (false, false): add("dict-missing", Weight.dictionaryMissing)
                case (true, true): trace.append("dict-both")
                }
                if presence.hasJLPTLevel { add("jlpt", Weight.jlptLevel) }
            }

            if abs(score) < Weight.confident, !Task.isCancelled, let detected = await googleTask {
                conclusive = true
                switch detected {
                case .ja: add("google-ja", Weight.google)
                case .zh: add("google-zh", -Weight.google)
                default: break
                }
            }
        }

        let lang: Lang = score > 0 ? .ja : .zh
        // 被取消或网络没取到证据时不缓存（离线时只凭本地证据的结论，联网后应重新判断）
        if !Task.isCancelled, conclusive { cache[text] = lang }
        return Result(lang: lang, score: score, trace: trace)
    }
}
