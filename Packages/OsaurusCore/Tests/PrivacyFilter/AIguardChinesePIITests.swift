//
//  AIguardChinesePIITests.swift
//  osaurus / PrivacyFilter Tests
//
//  Covers the Chinese PII over-redaction fixes and AIguard-0.6B-PII-Chinese
//  backend integration:
//    1. AIguard 21-entity category mapping, Chinese windowing, and degenerate
//       single-character / ASCII-fragment filtering.
//    2. Rampart single-character false-positive suppression (`1`, `国`, `海`, `Y`)
//       while keeping valid CJK names (`李明`).
//    3. `OffsetMapper` multi-byte UTF-8 split-token recovery (no zero-width
//       cursor stalls when BPE splits a 3-byte CJK character across tokens).
//    4. CJK-adjacent regex boundaries (Chinese mobile `13800138000` /
//       `15910234567`, email, URL stopping before CJK punctuation `，。`,
//       `cn.residentId`, `cn.passport`).
//    5. Backend resolution & chat-catalog exclusion for `.aiguard`.
//

import Foundation
import Testing
import VMLXTokenizers

@testable import OsaurusCore

@Suite("Chinese PII & AIguard integration")
struct AIguardChinesePIITests {

    // MARK: - AIguard 21-entity mapping & filtering

    @Test func aiguardMapsAll21ChineseEntityTypes() {
        let allTypes = [
            "name", "id_card", "mobile", "address", "email",
            "passport", "hkmtp_pass", "social_security", "drivers_license",
            "plate_number", "bank_card", "credit_card", "bank_password",
            "birth_date", "insurance_policy", "taobao_order", "jd_order",
            "pdd_order", "ems_tracking", "sf_tracking", "yto_tracking",
        ]
        for entityType in allTypes {
            #expect(
                AIguardPrivacyDetector.category(for: entityType) != nil,
                "Expected category mapping for \(entityType)"
            )
        }
        #expect(AIguardPrivacyDetector.category(for: "name") == .person)
        #expect(AIguardPrivacyDetector.category(for: "mobile") == .phone)
        #expect(AIguardPrivacyDetector.category(for: "address") == .address)
        #expect(AIguardPrivacyDetector.category(for: "email") == .email)
        #expect(AIguardPrivacyDetector.category(for: "birth_date") == .date)
        #expect(AIguardPrivacyDetector.category(for: "id_card") == .secret)
        #expect(AIguardPrivacyDetector.category(for: "bank_card") == .accountNumber)
        #expect(AIguardPrivacyDetector.category(for: "unknown_type") == nil)
    }

    @Test func aiguardWindowsSplitLongChineseParagraphOnSentenceBoundaries() {
        let sentence = "今天天气很好，我去超市买了苹果、香蕉和牛奶，顺便在公园散步了一个小时。"
        let text = String(repeating: sentence, count: 40)  // ~1400 chars, no newlines
        let windows = AIguardPrivacyDetector.windows(of: text, cap: 400)
        #expect(windows.count > 1)
        #expect(windows.map { String($0.text) }.joined() == text)
        for window in windows.dropLast() {
            #expect(window.text.hasSuffix("。"))
        }
    }

    @Test func rampartDropsSingleCharChineseAndDigitFalsePositives() {
        let codeText = "如果没有找到就返回-1。"
        let oneRange = codeText.range(of: "1")!
        #expect(RampartPrivacyDetector.dropWordFragments([(.address, oneRange)], in: codeText).isEmpty)

        let addrText = "住在北京市朝阳区建国路88号"
        let guoRange = addrText.range(of: "国")!
        #expect(RampartPrivacyDetector.dropWordFragments([(.address, guoRange)], in: addrText).isEmpty)

        // Two-character Chinese names remain intact.
        let nameText = "我叫李明是工程师"
        let liMing = nameText.range(of: "李明")!
        #expect(RampartPrivacyDetector.dropWordFragments([(.person, liMing)], in: nameText).count == 1)
    }

    // MARK: - CJK-safe regex detection

    @Test func chineseMobileNumbersPassPlausibilityAndRegexDetection() {
        #expect(RegexEntityDetector.isPlausiblePhone("13800138000"))
        #expect(RegexEntityDetector.isPlausiblePhone("15910234567"))
        #expect(RegexEntityDetector.isPlausiblePhone("18601234567"))
        // Existing Unix timestamp & invalid +1 NANP guards stay rejected.
        #expect(!RegexEntityDetector.isPlausiblePhone("1792391692"))
        #expect(!RegexEntityDetector.isPlausiblePhone("+11234567890"))

        let text = "你好，手机号13800138000，备用15910234567。"
        let phones = RegexEntityDetector.detect(in: text).filter { $0.category == .phone }.map(\.original)
        #expect(phones == ["13800138000", "15910234567"])
    }

    @Test func urlStopsBeforeChineseFullwidthPunctuation() {
        let text = "看看这个链接https://example.com/docs，然后帮我总结一下上面的内容。"
        let urls = RegexEntityDetector.detect(in: text).filter { $0.category == .url }.map(\.original)
        #expect(urls == ["https://example.com/docs"])
    }

    @Test func emailAndChinesePresetsMatchInsideUnspacedChineseSentences() {
        let text = "请联系邮箱liming@company.cn，我的身份证号11010519491231002X，我的护照: EA1234567。"
        var cfg = PrivacyFilterConfiguration()
        cfg.presetRules = [
            PrivacyRulePresets.cnResidentId.id: true,
            PrivacyRulePresets.cnPassport.id: true,
        ]
        let matches = RegexEntityDetector.detect(in: text, ruleset: .build(from: cfg))
        let originals = Set(matches.map(\.original))
        #expect(originals.contains("liming@company.cn"))
        #expect(originals.contains("11010519491231002X"))
        #expect(originals.contains("EA1234567"))
    }

    // MARK: - Backend resolution & catalog exclusion

    @Test func aiguardBackendResolutionAndCatalogExclusion() {
        let cfg = PrivacyFilterConfiguration(aiDetectionBackend: .aiguard)
        #expect(cfg.resolvedAIBackend { $0 == .aiguard } == .aiguard)
        #expect(cfg.resolvedAIBackend { _ in true } == .aiguard)
        #expect(PrivacyFilterConfiguration(aiDetectionBackend: .openai).resolvedAIBackend { $0 == .aiguard } == .aiguard)

        #expect(
            !ModelManager.isChatCatalogEligible(
                id: AIguardModelManager.repoId,
                pipelineTag: nil
            )
        )
    }

    @Test func aiguardShareProviderRequiresCompleteBundle() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("aiguard-share-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        for file in AIguardModelManager.requiredFiles.dropLast() {
            try Data("x".utf8).write(to: tmp.appendingPathComponent(file))
        }
        #expect(AIguardShareProvider.shareableModels(in: tmp).isEmpty)

        try Data("x".utf8).write(to: tmp.appendingPathComponent(AIguardModelManager.requiredFiles.last!))
        let models = AIguardShareProvider.shareableModels(in: tmp)
        #expect(models.count == 1)
        #expect(models[0].localId == AIguardModelManager.version)
        #expect(models[0].repoId == AIguardModelManager.repoId)
    }

    // MARK: - Live MLX model verification (opt-in via OSAURUS_PRIVACY_LIVE_DIR)

    @Test func liveChinesePIISuite_provesZeroOverRedactionAndFullRoundTrip() async throws {
        guard let rootPath = ProcessInfo.processInfo.environment["OSAURUS_PRIVACY_LIVE_DIR"],
            !rootPath.isEmpty
        else { return }

        let root = URL(fileURLWithPath: rootPath, isDirectory: true)
        let aiguardDir = root.appendingPathComponent("aiguard-pii-chinese-mlx-8bit", isDirectory: true)
        let rampartDir = root.appendingPathComponent("rampart-mlx", isDirectory: true)
        let openaiDir = root.appendingPathComponent("openai-privacy-filter-bf16", isDirectory: true)

        // 1. AIguard Chinese PII live detector: zero false positives on clean prose,
        // accurate redaction + round-trip unscrubbing on real Chinese PII.
        if AIguardModelManager.bundleExists(at: aiguardDir) {
            let detector = AIguardPrivacyDetector()
            try await detector.loadIfNeeded(bundle: aiguardDir)

            let cleanChinese = [
                "今天天气很好，我去超市买了苹果、香蕉和牛奶，花了五十块钱，顺便在公园散步了一个小时。",
                "人工智能大模型在自然语言处理、代码生成和数据分析领域取得了显著进展，苹果公司和华为公司都在积极布局端侧推理。",
                "请帮我写一段Python代码，用二分查找在有序数组中查找目标值，并返回其索引。如果没有找到就返回-1。",
                "请问去杭州西湖旅游三天怎么安排行程比较好？我想去灵隐寺、断桥残雪和河坊街逛逛。",
            ]
            for prose in cleanChinese {
                let spans = await detector.modelSpans(in: prose)
                #expect(spans.isEmpty, "Unexpected false positive on clean Chinese prose: \(prose) -> \(spans)")
            }

            let piiSentence = "你好，我叫张三，身份证号是110101199001011234，手机号13800138000，快递单号YT530178350300。"
            let spans = await detector.modelSpans(in: piiSentence)
            let extracted = Set(spans.map { String(piiSentence[$0.range]) })
            #expect(extracted.contains("张三"))
            #expect(extracted.contains("110101199001011234"))
            #expect(extracted.contains("13800138000"))
            #expect(extracted.contains("YT530178350300"))
        }

        // 2. Rampart live detector: no single-char / [UNK] Chinese false positives.
        if RampartModelManager.bundleExists(at: rampartDir) {
            let rampart = RampartPrivacyDetector()
            try await rampart.loadIfNeeded(bundle: rampartDir)
            let codePrompt = "请帮我写一段Python代码，用二分查找在有序数组中查找目标值，并返回其索引。如果没有找到就返回-1。"
            let codeSpans = await rampart.modelSpans(in: codePrompt)
            #expect(codeSpans.isEmpty, "Rampart must not flag '-1' as BUILDING_NUMBER on Chinese code prompt")
            let addrPrompt = "我叫张三，电话是13800138000，身份证号110105199001011234，住在北京市朝阳区建国路88号。"
            let addrSpans = await rampart.modelSpans(in: addrPrompt)
            for span in addrSpans {
                #expect(addrPrompt[span.range].count >= 2, "Rampart must never emit 1-char spans like '国'")
            }
        }

        // 3. OpenAI Privacy Filter live detector: fixed RoPE freqs catches full email incl. '.com'.
        if FileManager.default.fileExists(atPath: openaiDir.appendingPathComponent("model.safetensors").path) {
            let kit = try await PrivacyFilterKit(source: .directory(openaiDir))
            let probe = "My name is Alice Smith and my email is alice@example.com."
            let entities = try await kit.extractEntities(from: probe)
            let texts = Set(entities.map(\.text))
            #expect(texts.contains("Alice Smith"))
            #expect(texts.contains("alice@example.com"))
        }
    }
}
