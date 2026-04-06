import Foundation
import NaturalLanguage
import XCTest

@testable import FluidVoice_Debug

@MainActor
final class StreamingDictationTests: XCTestCase {
    private let dictationStyleKey = "DictationStyle"

    // MARK: - DictationStyle Defaults & Persistence

    func testDictationStyleDefaultIsClassic() {
        self.withRestoredDefaults(keys: [self.dictationStyleKey]) {
            UserDefaults.standard.removeObject(forKey: self.dictationStyleKey)
            let style = SettingsStore.shared.dictationStyle
            XCTAssertEqual(style, .classic, "Expected default dictation style to be .classic")
        }
    }

    func testDictationStylePersistence() {
        self.withRestoredDefaults(keys: [self.dictationStyleKey]) {
            let defaults = UserDefaults.standard

            for style in SettingsStore.DictationStyle.allCases {
                SettingsStore.shared.dictationStyle = style
                let raw = defaults.string(forKey: self.dictationStyleKey)
                XCTAssertEqual(raw, style.rawValue, "Expected persisted raw value '\(style.rawValue)' for .\(style)")

                let reloaded = SettingsStore.shared.dictationStyle
                XCTAssertEqual(reloaded, style, "Expected round-trip to return .\(style)")
            }
        }
    }

    func testDictationStyleRawValues() {
        XCTAssertEqual(SettingsStore.DictationStyle.classic.rawValue, "classic")
        XCTAssertEqual(SettingsStore.DictationStyle.liveRaw.rawValue, "live_raw")
        XCTAssertEqual(SettingsStore.DictationStyle.liveAI.rawValue, "live_ai")
        XCTAssertEqual(SettingsStore.DictationStyle.liveSentenceAI.rawValue, "live_sentence_ai")
    }

    func testDictationStyleComputedProperties() {
        let expectations: [(SettingsStore.DictationStyle, isLive: Bool, usesAI: Bool)] = [
            (.classic, false, false),
            (.liveRaw, true, false),
            (.liveAI, true, true),
            (.liveSentenceAI, true, true),
        ]

        for (style, expectedIsLive, expectedUsesAI) in expectations {
            XCTAssertEqual(style.isLive, expectedIsLive, ".\(style).isLive should be \(expectedIsLive)")
            XCTAssertEqual(style.usesAI, expectedUsesAI, ".\(style).usesAI should be \(expectedUsesAI)")
        }
    }

    // MARK: - StreamingInsertionService

    func testStreamingInsertionServiceLifecycle() {
        let typingService = TypingService()
        let service = StreamingInsertionService(typingService: typingService)

        XCTAssertEqual(service.state, .idle, "Initial state should be .idle")
        XCTAssertEqual(service.desiredText, "", "Initial desiredText should be empty")
        XCTAssertEqual(service.appliedText, "", "Initial appliedText should be empty")
        XCTAssertEqual(service.committedPrefix, "", "Initial committedPrefix should be empty")
        XCTAssertEqual(service.splitCount, 0, "Initial splitCount should be 0")
        XCTAssertEqual(service.currentCapability, .cgEventOnly, "Initial capability should be .cgEventOnly")

        service.reset()

        XCTAssertEqual(service.state, .idle, "State should be .idle after reset()")
        XCTAssertEqual(service.desiredText, "", "desiredText should be empty after reset()")
        XCTAssertEqual(service.appliedText, "", "appliedText should be empty after reset()")
        XCTAssertEqual(service.committedPrefix, "", "committedPrefix should be empty after reset()")
        XCTAssertEqual(service.splitCount, 0, "splitCount should be 0 after reset()")
    }

    func testStreamingInsertionServiceCancelWhileIdle() async {
        let typingService = TypingService()
        let service = StreamingInsertionService(typingService: typingService)

        // cancel() on an idle service should be a no-op (no crash)
        await service.cancel()

        XCTAssertEqual(service.state, .idle, "State should remain .idle after cancel() on idle service")
    }

    func testStreamingInsertionServiceStopWhileIdle() async {
        let typingService = TypingService()
        let service = StreamingInsertionService(typingService: typingService)

        // stop() on an idle service should return empty string
        let result = await service.stop()

        XCTAssertEqual(result, "", "stop() on idle service should return empty string")
        XCTAssertEqual(service.state, .idle, "State should remain .idle after stop() on idle service")
    }

    // MARK: - Sentence Boundary Detection (NLTokenizer)

    func testSentenceBoundaryDetection() {
        // Verify NLTokenizer(.sentence) behavior that the sentence pipeline relies on.
        let tokenizer = NLTokenizer(unit: .sentence)

        // Case 1: Two clear sentences
        let text1 = "Hello world. This is a test."
        tokenizer.string = text1
        var segments1: [String] = []
        tokenizer.enumerateTokens(in: text1.startIndex ..< text1.endIndex) { range, _ in
            segments1.append(String(text1[range]))
            return true
        }
        XCTAssertGreaterThanOrEqual(segments1.count, 2, "Expected at least 2 sentence segments for '\(text1)'")
        XCTAssertTrue(
            segments1[0].hasPrefix("Hello world"),
            "First segment should start with 'Hello world', got: '\(segments1[0])'"
        )

        // Case 2: Abbreviation handling
        let text2 = "Dr. Smith went home. He was tired."
        tokenizer.string = text2
        var segments2: [String] = []
        tokenizer.enumerateTokens(in: text2.startIndex ..< text2.endIndex) { range, _ in
            segments2.append(String(text2[range]))
            return true
        }
        // NLTokenizer should handle "Dr." as an abbreviation, not a sentence boundary
        XCTAssertGreaterThanOrEqual(segments2.count, 1, "Expected at least 1 segment for abbreviation text")
        // The first segment should include "Dr. Smith" (not split at "Dr.")
        let firstSegment2 = segments2[0]
        XCTAssertTrue(
            firstSegment2.contains("Smith"),
            "First segment should contain 'Smith' (abbreviation not split), got: '\(firstSegment2)'"
        )

        // Case 3: No terminal punctuation — single segment
        let text3 = "Hello world"
        tokenizer.string = text3
        var segments3: [String] = []
        tokenizer.enumerateTokens(in: text3.startIndex ..< text3.endIndex) { range, _ in
            segments3.append(String(text3[range]))
            return true
        }
        XCTAssertEqual(segments3.count, 1, "Expected 1 segment for text without terminal punctuation")
        XCTAssertEqual(
            segments3[0].trimmingCharacters(in: .whitespacesAndNewlines),
            "Hello world",
            "Single segment should be the full text"
        )

        // Case 4: Multiple punctuation types
        let text4 = "What? Really! Yes."
        tokenizer.string = text4
        var segments4: [String] = []
        tokenizer.enumerateTokens(in: text4.startIndex ..< text4.endIndex) { range, _ in
            segments4.append(String(text4[range]))
            return true
        }
        XCTAssertGreaterThanOrEqual(segments4.count, 3, "Expected at least 3 segments for '\(text4)'")
        XCTAssertTrue(
            segments4[0].hasPrefix("What?"),
            "First segment should start with 'What?', got: '\(segments4[0])'"
        )
        XCTAssertTrue(
            segments4[1].contains("Really!"),
            "Second segment should contain 'Really!', got: '\(segments4[1])'"
        )
    }

    // MARK: - SentencePipelineService

    func testSentencePipelineLifecycle() async {
        let pipeline = SentencePipelineService()

        // Initial state: getFullText() returns empty
        let initialText = await pipeline.getFullText()
        XCTAssertEqual(initialText, "", "getFullText() should return empty initially")

        // feedTranscription before start() is a no-op (isActive == false)
        await pipeline.feedTranscription("test")
        let afterFeedBeforeStart = await pipeline.getFullText()
        XCTAssertEqual(afterFeedBeforeStart, "", "feedTranscription before start() should be a no-op")

        // Start the pipeline
        await pipeline.start { @Sendable _ in }

        // Feed transcription after start
        let testText = "Hello world. This is a test."
        await pipeline.feedTranscription(testText)
        let afterFeed = await pipeline.getFullText()
        XCTAssertFalse(afterFeed.isEmpty, "getFullText() should return non-empty after feedTranscription")
        // The full text should contain the fed text (possibly segmented into pending segments)
        XCTAssertTrue(
            afterFeed.contains("Hello") && afterFeed.contains("test"),
            "getFullText() should contain the fed text, got: '\(afterFeed)'"
        )

        // Reset clears state
        await pipeline.reset()
        let afterReset = await pipeline.getFullText()
        XCTAssertEqual(afterReset, "", "getFullText() should return empty after reset()")
    }

    func testSentencePipelineStabilityTracking() async {
        let config = SentencePipelineService.Config(stabilityRequiredUpdates: 3)
        let pipeline = SentencePipelineService(config: config)

        await pipeline.start { @Sendable _ in }

        // feedTranscription deduplicates identical text (guard fullText != lastFullText),
        // so we simulate progressive ASR updates where the first sentence stays stable
        // while the tail grows — mirroring real streaming transcription behavior.
        await pipeline.feedTranscription("Hello world. Second")
        await pipeline.feedTranscription("Hello world. Second sentence")
        await pipeline.feedTranscription("Hello world. Second sentence.")

        // After 3 feeds where "Hello world. " remains stable as the first segment,
        // the pipeline should commit it. getFullText() still contains all text.
        let fullText = await pipeline.getFullText()
        XCTAssertTrue(
            fullText.contains("Hello world"),
            "Full text should contain 'Hello world' after stability tracking, got: '\(fullText)'"
        )
        XCTAssertTrue(
            fullText.contains("Second"),
            "Full text should contain 'Second' after stability tracking, got: '\(fullText)'"
        )

        await pipeline.reset()
    }

    // MARK: - Helpers

    private func withRestoredDefaults(keys: [String], run: () -> Void) {
        let defaults = UserDefaults.standard
        var snapshot: [String: Any] = [:]
        for key in keys {
            if let value = defaults.object(forKey: key) {
                snapshot[key] = value
            }
        }

        defer {
            for key in keys {
                if let previous = snapshot[key] {
                    defaults.set(previous, forKey: key)
                } else {
                    defaults.removeObject(forKey: key)
                }
            }
        }

        run()
    }
}
