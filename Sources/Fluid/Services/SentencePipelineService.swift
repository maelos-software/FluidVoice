import Foundation
import NaturalLanguage

// MARK: - SentencePipelineService

/// Detects sentence boundaries in streaming transcription, dispatches completed sentences
/// to an LLM for enhancement, and reports enhanced text for insertion.
///
/// Designed to be driven by `StreamingInsertionService` in the `.liveSentenceAI` dictation style.
actor SentencePipelineService {

    // MARK: - Configuration

    struct Config {
        var silenceThresholdSeconds: Double = 0.8
        var minSentenceLengthChars: Int = 10
        var maxConcurrentLLMCalls: Int = 2
        var stabilityRequiredUpdates: Int = 3
    }

    // MARK: - Types

    enum SentenceState: Sendable {
        case stable
        case pendingEnhancement
        case enhancing
        case enhanced
    }

    struct Sentence: Identifiable, Sendable {
        let id: UUID = UUID()
        var rawText: String
        var enhancedText: String?
        var state: SentenceState
        var utf16Offset: Int
        var utf16Length: Int
    }

    // MARK: - State

    private var committedSentences: [Sentence] = []
    private var pendingSegments: [(text: String, stabilityCount: Int)] = []
    private var lastFullText: String = ""
    private var config: Config
    private var isActive: Bool = false
    private var activeLLMTasks: Int = 0
    private var llmTasks: [UUID: Task<Void, Never>] = [:]
    /// Callback with full reconstructed text whenever a sentence is enhanced.
    /// The caller (StreamingInsertionService) should dispatch to `@MainActor` inside the callback.
    private var onSentenceEnhanced: (@Sendable (String) -> Void)?
    /// Optional system prompt override (e.g., from prompt mode). When set, overrides the default dictation prompt.
    private var overrideSystemPrompt: String?

    // MARK: - Init

    init(config: Config = Config()) {
        self.config = config
    }

    // MARK: - Lifecycle

    /// Begin a sentence pipeline session.
    /// - Parameter onSentenceEnhanced: Called with the full reconstructed text whenever a sentence finishes enhancement.
    func start(overrideSystemPrompt: String? = nil, onSentenceEnhanced: @escaping @Sendable (String) -> Void) {
        self.isActive = true
        self.committedSentences = []
        self.pendingSegments = []
        self.lastFullText = ""
        self.activeLLMTasks = 0
        self.cancelAllLLMTasks()
        self.overrideSystemPrompt = overrideSystemPrompt
        self.onSentenceEnhanced = onSentenceEnhanced
        DebugLogger.shared.debug("SentencePipeline: started", source: "SentencePipeline")
    }

    /// Stop the pipeline and await all in-flight LLM tasks.
    /// - Returns: The final full text (enhanced where available, raw otherwise).
    func stop() async -> String {
        self.isActive = false
        // Await until no more LLM tasks are in flight (tasks may spawn successors)
        while !self.llmTasks.isEmpty {
            let tasks = Array(self.llmTasks.values)
            for task in tasks {
                await task.value
            }
        }
        let result = self.getFullText()
        DebugLogger.shared.debug("SentencePipeline: stopped, final text length=\(result.count)", source: "SentencePipeline")
        return result
    }

    /// Cancel all LLM tasks and clear sentence/segment state, but keep `isActive = true`.
    func resetForNewSegment() {
        self.cancelAllLLMTasks()
        self.committedSentences = []
        self.pendingSegments = []
        self.lastFullText = ""
        self.activeLLMTasks = 0
        DebugLogger.shared.debug("SentencePipeline: reset for new segment", source: "SentencePipeline")
    }

    /// Full reset — sets `isActive = false` and clears all state.
    func reset() {
        self.isActive = false
        self.cancelAllLLMTasks()
        self.committedSentences = []
        self.pendingSegments = []
        self.lastFullText = ""
        self.activeLLMTasks = 0
        self.onSentenceEnhanced = nil
        DebugLogger.shared.debug("SentencePipeline: full reset", source: "SentencePipeline")
    }

    // MARK: - Feed Transcription

    /// Called with each streaming transcription update (the FULL text so far).
    func feedTranscription(_ fullText: String) {
        guard self.isActive else { return }
        guard fullText != self.lastFullText else { return }
        self.lastFullText = fullText

        // Compute the committed prefix
        let committedPrefix = self.committedSentences.map(\.rawText).joined()

        // Extract uncommitted text
        let uncommittedText: String
        if fullText.hasPrefix(committedPrefix) {
            uncommittedText = String(fullText.dropFirst(committedPrefix.count))
        } else {
            // ASR retroactive correction: fullText diverged from committed prefix.
            // Find the longest common character prefix and re-process affected sentences.
            self.handleRetroactiveCorrection(fullText: fullText, committedPrefix: committedPrefix)
            let newCommittedPrefix = self.committedSentences.map(\.rawText).joined()
            if fullText.hasPrefix(newCommittedPrefix) {
                uncommittedText = String(fullText.dropFirst(newCommittedPrefix.count))
            } else {
                // Fallback: treat entire text as uncommitted
                uncommittedText = fullText
            }
        }

        // Segment the uncommitted text using NLTokenizer
        let segments = self.segmentIntoSentences(uncommittedText)

        // Track stability: compare with previous pendingSegments
        var newPendingSegments: [(text: String, stabilityCount: Int)] = []
        for (index, segment) in segments.enumerated() {
            if index < self.pendingSegments.count, self.pendingSegments[index].text == segment {
                // Matching segment — increment stability count
                newPendingSegments.append((text: segment, stabilityCount: self.pendingSegments[index].stabilityCount + 1))
            } else {
                // Changed or new segment — reset stability
                newPendingSegments.append((text: segment, stabilityCount: 1))
            }
        }
        self.pendingSegments = newPendingSegments

        // Commit stable segments (from the front)
        self.commitStableSegments()
    }

    // MARK: - Silence Detection

    /// If silence exceeds the threshold and pending text is long enough, force-commit it as a sentence.
    func feedSilenceDuration(_ seconds: Double) {
        guard self.isActive else { return }
        guard seconds >= self.config.silenceThresholdSeconds else { return }

        let pendingText = self.pendingSegments.map(\.text).joined()
        let pendingTrimmed = pendingText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard pendingTrimmed.count >= self.config.minSentenceLengthChars else { return }

        DebugLogger.shared.debug(
            "SentencePipeline: silence \(String(format: "%.1f", seconds))s — force-committing \(self.pendingSegments.count) pending segment(s) (\(pendingTrimmed.count) chars)",
            source: "SentencePipeline"
        )

        for segment in self.pendingSegments {
            let utf16Offset = self.computeCurrentUTF16Offset()
            let sentence = Sentence(
                rawText: segment.text,
                enhancedText: nil,
                state: .pendingEnhancement,
                utf16Offset: utf16Offset,
                utf16Length: segment.text.utf16.count
            )
            self.committedSentences.append(sentence)
        }
        self.pendingSegments = []
        self.processNextPendingSentence()
    }

    // MARK: - Full Text Reconstruction

    /// Concatenate committed sentences (enhanced where available) + pending segments.
    func getFullText() -> String {
        let committedText = self.committedSentences.map { $0.enhancedText ?? $0.rawText }.joined()
        let pendingText = self.pendingSegments.map(\.text).joined()
        return committedText + pendingText
    }

    // MARK: - Private: Sentence Segmentation

    private func segmentIntoSentences(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }

        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text
        var segments: [String] = []
        tokenizer.enumerateTokens(in: text.startIndex ..< text.endIndex) { range, _ in
            segments.append(String(text[range]))
            return true
        }
        return segments
    }

    // MARK: - Private: Stability & Commit

    private func commitStableSegments() {
        // Commit segments from the front that have reached stability threshold.
        // The last segment is never committed by stability alone (it may still be growing).
        while self.pendingSegments.count > 1,
              self.pendingSegments[0].stabilityCount >= self.config.stabilityRequiredUpdates
        {
            let segment = self.pendingSegments.removeFirst()
            let utf16Offset = self.computeCurrentUTF16Offset()
            let sentence = Sentence(
                rawText: segment.text,
                enhancedText: nil,
                state: .pendingEnhancement,
                utf16Offset: utf16Offset,
                utf16Length: segment.text.utf16.count
            )
            self.committedSentences.append(sentence)
            DebugLogger.shared.debug(
                "SentencePipeline: committed sentence (\(segment.text.prefix(40))…), stability=\(segment.stabilityCount)",
                source: "SentencePipeline"
            )
            self.processNextPendingSentence()
        }
    }

    // MARK: - Private: Retroactive Correction

    private func handleRetroactiveCorrection(fullText: String, committedPrefix: String) {
        // Find the longest common character prefix
        let commonLength = zip(fullText, committedPrefix).prefix(while: { $0 == $1 }).count

        DebugLogger.shared.debug(
            "SentencePipeline: ASR correction detected, common prefix length=\(commonLength)",
            source: "SentencePipeline"
        )

        // Identify affected committed sentences: those whose text extends beyond the common prefix
        var accumulatedLength = 0
        var firstAffectedIndex: Int?
        for (index, sentence) in self.committedSentences.enumerated() {
            let sentenceEnd = accumulatedLength + sentence.rawText.count
            if sentenceEnd > commonLength {
                firstAffectedIndex = index
                break
            }
            accumulatedLength += sentence.rawText.count
        }

        guard let affectedStart = firstAffectedIndex else { return }

        // Cancel LLM tasks for affected sentences and mark them for re-enhancement
        for index in affectedStart ..< self.committedSentences.count {
            let sentenceID = self.committedSentences[index].id
            if let task = self.llmTasks.removeValue(forKey: sentenceID) {
                task.cancel()
                if self.committedSentences[index].state == .enhancing {
                    self.activeLLMTasks = max(0, self.activeLLMTasks - 1)
                }
            }
        }

        // Remove affected sentences — they'll be re-segmented from the new fullText
        self.committedSentences.removeSubrange(affectedStart...)

        // Clear pending segments so they get re-computed from the new uncommitted text
        self.pendingSegments = []
    }

    // MARK: - Private: LLM Enhancement

    private func processNextPendingSentence() {
        guard self.isActive else { return }
        guard self.activeLLMTasks < self.config.maxConcurrentLLMCalls else { return }

        // Find first committed sentence with .pendingEnhancement
        guard let index = self.committedSentences.firstIndex(where: { $0.state == .pendingEnhancement }) else {
            return
        }

        self.committedSentences[index].state = .enhancing
        self.activeLLMTasks += 1

        let sentenceID = self.committedSentences[index].id
        let rawText = self.committedSentences[index].rawText

        let task = Task<Void, Never> {
            await self.enhanceSentence(id: sentenceID, rawText: rawText)
        }
        self.llmTasks[sentenceID] = task
    }

    private func enhanceSentence(id: UUID, rawText: String) async {
        let enhancedText: String
        let llmStartTime = Date()

        do {
            enhancedText = try await self.callLLM(rawText: rawText)
        } catch {
            DebugLogger.shared.error(
                "SentencePipeline: LLM enhancement failed for sentence \(id.uuidString.prefix(8)): \(error.localizedDescription)",
                source: "SentencePipeline"
            )
            // Fallback: use raw text on failure
            enhancedText = rawText
        }

        let llmLatencyMs = Date().timeIntervalSince(llmStartTime) * 1000

        // Apply result
        guard let index = self.committedSentences.firstIndex(where: { $0.id == id }) else {
            // Sentence was removed (e.g., retroactive correction)
            self.activeLLMTasks = max(0, self.activeLLMTasks - 1)
            self.llmTasks.removeValue(forKey: id)
            self.processNextPendingSentence()
            return
        }

        self.committedSentences[index].enhancedText = enhancedText
        self.committedSentences[index].state = .enhanced
        self.activeLLMTasks = max(0, self.activeLLMTasks - 1)
        self.llmTasks.removeValue(forKey: id)

        DebugLogger.shared.debug(
            "SentencePipeline: enhanced sentence \(id.uuidString.prefix(8)): \"\(rawText.prefix(30))…\" → \"\(enhancedText.prefix(30))…\"",
            source: "SentencePipeline"
        )

        // Analytics: per-sentence enhancement event (dispatch to MainActor for AnalyticsService)
        let sentenceWordCount = AnalyticsBuckets.wordCount(in: rawText)
        let wordBucket = AnalyticsBuckets.bucketWords(sentenceWordCount)
        let latencyBucket = AnalyticsBuckets.bucketMs(llmLatencyMs)
        Task { @MainActor in
            AnalyticsService.shared.capture(
                .streamingSentenceEnhanced,
                properties: [
                    "sentence_word_count_bucket": wordBucket,
                    "llm_latency_bucket": latencyBucket,
                ]
            )
        }

        // Notify caller with full reconstructed text
        let fullText = self.getFullText()
        self.onSentenceEnhanced?(fullText)

        // Process next queued sentence
        self.processNextPendingSentence()
    }

    /// Build and execute an LLM call using the same patterns as ContentView/RewriteModeService.
    private func callLLM(rawText: String) async throws -> String {
        // Read current settings from MainActor-isolated SettingsStore
        let promptOverride = self.overrideSystemPrompt
        let (systemPrompt, model, baseURL, apiKey, extraParams, isReasoningModel) = await self.resolveLLMConfig(overrideSystemPrompt: promptOverride)

        guard !model.isEmpty else {
            throw LLMError.invalidURL
        }

        let messages: [[String: Any]] = [
            ["role": "system", "content": systemPrompt],
            ["role": "user", "content": rawText],
        ]

        var config = LLMClient.Config(
            messages: messages,
            model: model,
            baseURL: baseURL,
            apiKey: apiKey,
            streaming: false,
            tools: [],
            temperature: isReasoningModel ? nil : 0.2,
            extraParameters: extraParams
        )
        config.timeoutSeconds = 15
        config.maxRetries = 1 // Sentence pipeline needs low latency; don't retry aggressively

        let client = await MainActor.run { LLMClient.shared }
        let response = try await client.call(config)

        let content = response.content.trimmingCharacters(in: .whitespacesAndNewlines)
        return content.isEmpty ? rawText : content
    }

    /// Resolve LLM configuration from current settings.
    private nonisolated func resolveLLMConfig(overrideSystemPrompt: String? = nil) async -> (
        systemPrompt: String,
        model: String,
        baseURL: String,
        apiKey: String,
        extraParams: [String: Any],
        isReasoningModel: Bool
    ) {
        await MainActor.run {
            let settings = SettingsStore.shared
            let providerID = settings.selectedProviderID
            let savedProviders = settings.savedProviders
            let selectedModelByProvider = settings.selectedModelByProvider

            // Resolve provider key, base URL, and model — same logic as ContentView.processTextWithAI
            let derivedProviderKey: String
            let derivedBaseURL: String
            let derivedModel: String

            if let saved = savedProviders.first(where: { $0.id == providerID }) {
                derivedProviderKey = "custom:\(saved.id)"
                derivedBaseURL = saved.baseURL
                derivedModel = selectedModelByProvider[derivedProviderKey] ?? saved.models.first ?? ""
            } else if ModelRepository.shared.isBuiltIn(providerID) {
                derivedProviderKey = providerID
                derivedBaseURL = ModelRepository.shared.defaultBaseURL(for: providerID)
                derivedModel = selectedModelByProvider[providerID]
                    ?? ModelRepository.shared.defaultModels(for: providerID).first ?? ""
            } else {
                derivedProviderKey = providerID
                derivedBaseURL = ModelRepository.shared.defaultBaseURL(for: "openai")
                derivedModel = selectedModelByProvider[providerID] ?? ""
            }

            let apiKey = settings.getAPIKey(for: derivedProviderKey)
                ?? settings.providerAPIKeys[derivedProviderKey] ?? ""

            // System prompt: use override if provided (prompt mode), otherwise default dictation prompt
            let systemPrompt = overrideSystemPrompt ?? settings.effectiveDictationSystemPrompt(for: .primary)

            // Reasoning model detection and extra parameters
            let isReasoning = settings.isReasoningModel(derivedModel)
            let reasoningProviderKey = ModelRepository.shared.providerKey(for: providerID)
            let reasoningConfig = settings.getReasoningConfig(forModel: derivedModel, provider: reasoningProviderKey)

            var extraParams: [String: Any] = [:]
            if let rConfig = reasoningConfig, rConfig.isEnabled {
                if rConfig.parameterName == "enable_thinking" {
                    extraParams[rConfig.parameterName] = rConfig.parameterValue == "true"
                } else {
                    extraParams[rConfig.parameterName] = rConfig.parameterValue
                }
            }

            return (systemPrompt, derivedModel, derivedBaseURL, apiKey, extraParams, isReasoning)
        }
    }

    // MARK: - Private: Helpers

    private func computeCurrentUTF16Offset() -> Int {
        self.committedSentences.reduce(0) { $0 + $1.utf16Length }
    }

    private func cancelAllLLMTasks() {
        for (_, task) in self.llmTasks {
            task.cancel()
        }
        self.llmTasks.removeAll()
        self.activeLLMTasks = 0
    }
}
