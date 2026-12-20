import XCTest
@testable import DictTranslator

/// 纯离线单元测试：不依赖外网，覆盖本次优化的并发、缓存、读音、语言识别、HTML 解析与 ViewModel 状态机
final class OfflineUnitTests: XCTestCase {
    private func ruby(_ text: String) -> String {
        FuriganaService.tokens(for: text).map { $0.surface + ($0.reading.map { "(\($0))" } ?? "") }.joined()
    }

    // MARK: - JapaneseNumerals 修复回归

    func testSixCounterGeminationOnlyForPAndKRows() throws {
        try XCTSkipUnless(JapaneseAnalyzer.isAvailable)
        // 6（ろく）对 は行 / か行 促音化
        XCTAssertEqual(ruby("六本"), "六本(ろっぽん)")
        XCTAssertEqual(ruby("六回"), "六回(ろっかい)")
        XCTAssertEqual(ruby("六個"), "六個(ろっこ)")
        // 6（ろく）对 さ行 / た行 不促音化
        XCTAssertEqual(ruby("六冊"), "六冊(ろくさつ)")
        XCTAssertEqual(ruby("六歳"), "六歳(ろくさい)")
        XCTAssertEqual(ruby("六点"), "六点(ろくてん)")
        XCTAssertEqual(ruby("六週間"), "六週間(ろくしゅうかん)")
        XCTAssertEqual(ruby("六通"), "六通(ろくつう)")
        XCTAssertEqual(ruby("六着"), "六着(ろくちゃく)")
    }

    func testArabicNumeralDurationWithChuReadsJuu() throws {
        try XCTSkipUnless(JapaneseAnalyzer.isAvailable)
        XCTAssertEqual(ruby("1年中"), "1年中(ねんじゅう)")
        XCTAssertEqual(ruby("3時間中"), "3時間中(じかんじゅう)")
        XCTAssertEqual(ruby("一日中"), "一日中(いちにちじゅう)")
    }

    // MARK: - 繁体中文识别与手动切换

    func testTraditionalChineseNotLockedAsJapanese() async {
        // 含繁体常用字（們、臺、學、經、發、關、係、個、腦）不应判成确定日语
        for sample in ["臺灣大學", "經濟發展", "我們今天去台北吃飯", "這個多少錢", "電腦網路", "沒關係"] {
            XCTAssertNotEqual(LanguageDetector.analyze(sample), .certain(.ja), sample)
            let identified = await LanguageIdentifier.identify(sample)
            XCTAssertEqual(identified.lang, .zh, "\(sample) -> \(identified.trace)")
        }
        // 繁体中文与中日共用汉字允许手动切换；含假名、简体专属字、日本新字体时不允许
        XCTAssertTrue(LanguageDetector.allowsChineseJapaneseToggle("学校"))
        XCTAssertTrue(LanguageDetector.allowsChineseJapaneseToggle("影響"))
        XCTAssertTrue(LanguageDetector.allowsChineseJapaneseToggle("電話"))
        XCTAssertTrue(LanguageDetector.allowsChineseJapaneseToggle("臺灣大學"))
        XCTAssertFalse(LanguageDetector.allowsChineseJapaneseToggle("経済"))
        XCTAssertFalse(LanguageDetector.allowsChineseJapaneseToggle("図書館"))
        XCTAssertFalse(LanguageDetector.allowsChineseJapaneseToggle("我们"))
        XCTAssertFalse(LanguageDetector.allowsChineseJapaneseToggle("食べた"))
    }

    // MARK: - Weblio HTML 容错解析

    func testWeblioParsesQuotedAndReorderedAttributes() {
        let html = """
        <h2 title="生物" class="midashigo extra">せい‐ぶつ【生物】</h2>
        <div class="Sgkdj dict-body"><p>読み方：せいぶつ</p><p>１</p><p>生命をもつもの。</p></div>
        <h2 class="midashigo" data-x="1" title="生物">なま‐もの【生物】</h2>
        <div id="d2" class="Sgkdj"><p>煮たり焼いたりしていない食べ物。</p></div>
        """
        let a = WeblioService.parseDaijisen(html, word: "生物", reading: "せいぶつ")
        XCTAssertEqual(a?.lines, ["１ 生命をもつもの。"])
        let b = WeblioService.parseDaijisen(html, word: "生物", reading: "なまもの")
        XCTAssertEqual(b?.lines, ["煮たり焼いたりしていない食べ物。"])
    }

    // MARK: - MachineTranslator 缓存键与可用性

    @MainActor
    func testMachineTranslatorCacheKeyReflectsAvailability() {
        let k1 = MachineTranslator.cacheKey(chain: [.hyMT2_7B, .bing], availability: [false, true], from: .zh, to: .ja, text: "你好")
        let k2 = MachineTranslator.cacheKey(chain: [.hyMT2_7B, .bing], availability: [true, true], from: .zh, to: .ja, text: "你好")
        XCTAssertNotEqual(k1, k2)
    }

    // MARK: - Cache TTL 与 RequestCoalescer 并发去重/独立取消

    func testCacheTTLExpiration() async throws {
        let cache = Cache<String>(countLimit: 10, ttl: 0.08)
        cache["k"] = "v"
        XCTAssertEqual(cache["k"], "v")
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertNil(cache["k"])
    }

    func testRequestCoalescerDeduplicatesAndIsolatesCancellation() async throws {
        let coalescer = RequestCoalescer<String>()
        let counterLock = NSLock()
        nonisolated(unsafe) var callCount = 0

        let t1 = Task {
            try await coalescer.run(key: "same") {
                counterLock.withLock { callCount += 1 }
                try await Task.sleep(nanoseconds: 150_000_000)
                return "ok"
            }
        }
        let t2 = Task {
            try await Task.sleep(nanoseconds: 20_000_000)
            return try await coalescer.run(key: "same") {
                counterLock.withLock { callCount += 1 }
                return "should-not-run"
            }
        }
        // 取消第一个等待者，不能中断第二个等待者
        try await Task.sleep(nanoseconds: 40_000_000)
        t1.cancel()

        let r2 = try await t2.value
        XCTAssertEqual(r2, "ok")
        XCTAssertEqual(counterLock.withLock { callCount }, 1)
    }

    // MARK: - ModelDownloader 校验态保护

    @MainActor
    func testModelDownloaderRefreshPreservesVerifyingState() {
        let d = ModelDownloader.shared
        let prev = d.phase(.hyMT2_1_8B)
        d.setPhaseForTesting(.hyMT2_1_8B, .verifying)
        d.refreshInstalled()
        XCTAssertEqual(d.phase(.hyMT2_1_8B), .verifying)
        d.setPhaseForTesting(.hyMT2_1_8B, prev)
    }

    // MARK: - LookupViewModel 离线状态机（流式输出 + 精准局部重试）

    @MainActor
    func testLookupViewModelStreamingAndSelectiveRetry() async throws {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            var dictCalls = 0
            var mtCalls = 0
            func incDict() -> Int { lock.withLock { dictCalls += 1; return dictCalls } }
            func incMT() -> Int { lock.withLock { mtCalls += 1; return mtCalls } }
        }
        let counter = Counter()

        let mock = LookupServices(
            identifyAmbiguous: { _ in .en },
            translate: { text, _, _, onPartial in
                let n = counter.incMT()
                if n == 1 {
                    throw TranslatorError.http(503)
                }
                onPartial?(MachineTranslation(text: "正在", engineName: "混元 7B"))
                try await Task.sleep(nanoseconds: 30_000_000)
                return MachineTranslation(text: "奔跑", engineName: "混元 7B")
            },
            lookupEnglish: { word in
                _ = counter.incDict()
                return EnglishEntry(word: word, ukPhone: "rʌn", usPhone: "rʌn", examTypes: [],
                                    definitions: [.init(pos: "v.", text: "跑")],
                                    wordForms: [], phrases: [], sentences: [], webTranslations: [])
            },
            lookupJapanese: { _, _ in nil },
            lookupKokugo: { _, _ in nil },
            lookupChineseEnglish: { _ in nil },
            lookupChineseJapanese: { _ in nil },
            furigana: { _ in [] }
        )

        let vm = LookupViewModel(services: mock)
        vm.lookup("run")
        for _ in 0..<50 where vm.isLoading { try await Task.sleep(nanoseconds: 20_000_000) }

        // 第一次：词典成功，翻译失败
        XCTAssertEqual(vm.englishEntry.value??.word, "run")
        XCTAssertTrue(vm.translations[.zh]?.isFailed == true)
        XCTAssertTrue(vm.hasFailures)
        XCTAssertEqual(counter.dictCalls, 1)
        XCTAssertEqual(counter.mtCalls, 1)

        // 局部重试：只重跑失败的翻译，不重复请求已经成功的词典，且支持流式中间态
        vm.retry()
        try await Task.sleep(nanoseconds: 10_000_000)
        XCTAssertEqual(vm.translations[.zh]?.value?.text, "正在")
        XCTAssertTrue(vm.streamingTargets.contains(.zh))

        for _ in 0..<50 where vm.isLoading { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(vm.translations[.zh]?.value?.text, "奔跑")
        XCTAssertFalse(vm.streamingTargets.contains(.zh))
        XCTAssertFalse(vm.hasFailures)
        XCTAssertEqual(counter.dictCalls, 1, "局部重试不应重复请求已成功的词典")
        XCTAssertEqual(counter.mtCalls, 2)
    }
}
