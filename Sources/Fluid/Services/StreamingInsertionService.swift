import AppKit
import ApplicationServices
import Combine

@MainActor
final class StreamingInsertionService: ObservableObject {

    // MARK: - State Machine
    enum State: Equatable {
        case idle
        case preparing    // capturing target element, buffering any early partial updates
        case streaming
        case finalizing
        case cancelling
    }

    enum InsertionMode {
        case raw           // insert transcription as-is
        case sentenceAI    // route through SentencePipelineService
    }

    // MARK: - Published state
    @Published private(set) var state: State = .idle
    @Published private(set) var desiredText: String = ""
    @Published private(set) var appliedText: String = ""

    // MARK: - Dependencies
    private let typingService: TypingService

    // MARK: - Sentence Pipeline (sentenceAI mode)
    private var sentencePipeline: SentencePipelineService?
    private var mode: InsertionMode = .raw
    private var silenceStart: Date?
    private var audioLevelSubscription: AnyCancellable?

    // MARK: - Internal state
    private var subscriptions = Set<AnyCancellable>()
    private var targetPID: pid_t?
    private var targetElement: AXUIElement?
    private var insertionAnchor: Int = 0          // UTF-16 offset where current segment started
    private var initialSelectionLength: Int = 0   // UTF-16 length of pre-existing selection
    private var capability: TypingService.StreamingCapability = .cgEventOnly
    private var insertionTask: Task<Void, Never>?
    private var pendingText: String?               // latest FULL text to insert (coalescing)
    private var consecutiveFailures: Int = 0
    private var lastInsertionTime: Date?
    private var insertionPaused: Bool = false
    private let minimumInsertionInterval: TimeInterval = 0.15
    private var captureTask: Task<Void, Never>?

    // MARK: - Session splitting (interference detection)
    private(set) var committedPrefix: String = ""
    private var committedSegmentCount: Int = 0
    private var needsRecapture: Bool = false
    private var lastSplitTime: Date?
    private var lastFullTranscription: String = ""
    private let cursorDriftTolerance: Int = 4
    var splitCount: Int { committedSegmentCount }
    var currentCapability: TypingService.StreamingCapability { capability }

    init(typingService: TypingService) {
        self.typingService = typingService
    }

    // MARK: - Public API

    func start(
        subscribingTo partialTranscription: Published<String>.Publisher,
        targetPID: pid_t?,
        mode: InsertionMode = .raw,
        sentencePipeline: SentencePipelineService? = nil,
        audioLevelPublisher: AnyPublisher<CGFloat, Never>? = nil
    ) {
        guard state == .idle else {
            print("[StreamingInsertion] start() called but state is \(state), ignoring")
            return
        }

        print("[StreamingInsertion] Starting — transitioning to .preparing, mode=\(mode)")
        state = .preparing
        desiredText = ""
        appliedText = ""
        committedPrefix = ""
        committedSegmentCount = 0
        lastFullTranscription = ""
        pendingText = nil
        consecutiveFailures = 0
        needsRecapture = false
        lastSplitTime = nil
        lastInsertionTime = nil
        insertionPaused = false
        self.mode = mode
        self.sentencePipeline = nil
        self.silenceStart = nil
        self.audioLevelSubscription = nil

        self.targetPID = targetPID

        // Wire sentence pipeline for sentenceAI mode
        if mode == .sentenceAI, let pipeline = sentencePipeline {
            self.sentencePipeline = pipeline
            Task { [weak self] in
                await pipeline.start { [weak self] enhancedFullText in
                    // onSentenceEnhanced callback — dispatch to @MainActor for insertion
                    Task { @MainActor [weak self] in
                        guard let self, self.state == .streaming else { return }
                        self.handlePipelineTextUpdate(enhancedFullText)
                    }
                }
            }

            // Subscribe to audio levels for silence detection
            if let audioPublisher = audioLevelPublisher {
                self.audioLevelSubscription = audioPublisher
                    .receive(on: DispatchQueue.main)
                    .sink { [weak self] level in
                        self?.handleAudioLevel(level)
                    }
            }
        }

        // Capture target element and probe capability on a background thread,
        // then subscribe to partial transcription updates on MainActor.
        let typingService = self.typingService
        self.captureTask = Task.detached { [weak self] in
            let element = typingService.getFocusedTextElement()
            let insertionPoint = element.flatMap { typingService.getInsertionPoint(for: $0) }
            let cap = element.flatMap { typingService.probeStreamingCapability(for: $0) } ?? .cgEventOnly

            await MainActor.run { [weak self] in
                guard let self, self.state == .preparing else { return }

                self.targetElement = element
                self.insertionAnchor = insertionPoint?.location ?? 0
                self.initialSelectionLength = insertionPoint?.length ?? 0
                self.capability = cap

                print("[StreamingInsertion] Capture complete — element=\(element != nil), anchor=\(self.insertionAnchor), selection=\(self.initialSelectionLength), capability=\(cap)")
                self.state = .streaming
                print("[StreamingInsertion] Transitioning to .streaming")

                // Subscribe AFTER capture completes so we have a valid target element
                partialTranscription
                    .removeDuplicates()
                    .debounce(for: .milliseconds(100), scheduler: DispatchQueue.main)
                    .sink { [weak self] newText in
                        guard let self, self.state == .streaming else { return }
                        self.handlePartialUpdate(newText)
                    }
                    .store(in: &self.subscriptions)

                self.captureTask = nil

                // Drain any text that arrived while we were preparing
                if let pending = self.pendingText {
                    self.pendingText = nil
                    print("[StreamingInsertion] Draining buffered text from preparing phase")
                    self.handlePartialUpdate(pending)
                }
            }
        }
    }

    func stop() async -> String {
        guard state == .streaming || state == .preparing else {
            if state == .idle {
                print("[StreamingInsertion] stop() called while idle, returning empty")
                return ""
            }
            print("[StreamingInsertion] stop() called in state \(state), returning current appliedText")
            return appliedText
        }

        if state == .preparing {
            print("[StreamingInsertion] stop() during preparing — cancelling capture and resetting")
            captureTask?.cancel()
            reset()
            return ""
        }

        print("[StreamingInsertion] Transitioning to .finalizing")
        state = .finalizing
        subscriptions.removeAll()
        audioLevelSubscription?.cancel()
        audioLevelSubscription = nil
        silenceStart = nil

        // Wait for any in-flight insertion to complete
        if let task = insertionTask {
            print("[StreamingInsertion] Awaiting in-flight insertion task")
            await task.value
        }

        // Drain any remaining pending text
        if let pending = pendingText {
            print("[StreamingInsertion] Draining pending text during finalization")
            pendingText = nil
            handlePartialUpdate(pending)
            if let task = insertionTask {
                await task.value
            }
        }

        let result = appliedText
        print("[StreamingInsertion] stop() complete — returning \(result.count) characters")
        return result
    }

    func replaceAllInsertedText(with finalText: String) async {
        guard state == .finalizing else {
            print("[StreamingInsertion] replaceAllInsertedText called but state is \(state), ignoring")
            return
        }

        let currentApplied = appliedText
        let typingService = self.typingService
        let targetPID = self.targetPID
        let targetElement = self.targetElement
        let insertionAnchor = self.insertionAnchor
        let capability = self.capability

        if currentApplied.isEmpty {
            // Nothing was inserted yet — just insert the final text
            print("[StreamingInsertion] replaceAllInsertedText — no prior text, inserting directly")
            await withCheckedContinuation { continuation in
                Task.detached {
                    _ = typingService.streamingInsertText(finalText, targetPID: targetPID)
                    continuation.resume()
                }
            }
            appliedText = finalText
            desiredText = finalText
            return
        }

        // Replace the previously inserted text with the final text
        let replaceLength = (currentApplied as NSString).length
        let range = CFRange(location: insertionAnchor, length: replaceLength)

        print("[StreamingInsertion] replaceAllInsertedText — replacing \(replaceLength) UTF-16 units at anchor \(insertionAnchor)")

        await withCheckedContinuation { continuation in
            Task.detached {
                if let element = targetElement,
                   (capability == .axSelectAndReplace || capability == .axValueRewrite) {
                    _ = typingService.streamingSelectAndReplace(in: element, range: range, with: finalText)
                } else {
                    let backspaced = typingService.streamingSendBackspaces(count: range.length, targetPID: targetPID)
                    if backspaced {
                        _ = typingService.streamingInsertText(finalText, targetPID: targetPID)
                    }
                }
                continuation.resume()
            }
        }

        appliedText = finalText
        desiredText = finalText
        print("[StreamingInsertion] replaceAllInsertedText complete")
    }

    func cancel() async {
        guard state == .streaming || state == .preparing else {
            print("[StreamingInsertion] cancel() called in state \(state), ignoring")
            return
        }

        if state == .preparing {
            print("[StreamingInsertion] cancel() during preparing — cancelling capture and resetting")
            captureTask?.cancel()
            reset()
            return
        }

        print("[StreamingInsertion] Transitioning to .cancelling")
        state = .cancelling
        subscriptions.removeAll()
        audioLevelSubscription?.cancel()
        audioLevelSubscription = nil
        silenceStart = nil

        // Wait for any in-flight insertion to complete
        if let task = insertionTask {
            print("[StreamingInsertion] Awaiting in-flight insertion task before cancellation cleanup")
            await task.value
        }

        // Remove any text we've already inserted
        if !appliedText.isEmpty {
            let textToRemove = appliedText
            let typingService = self.typingService
            let targetPID = self.targetPID
            let targetElement = self.targetElement
            let insertionAnchor = self.insertionAnchor
            let capability = self.capability
            let removeLength = (textToRemove as NSString).length

            print("[StreamingInsertion] Removing \(removeLength) UTF-16 units of streamed text")

            await withCheckedContinuation { continuation in
                Task.detached {
                    if let element = targetElement,
                       (capability == .axSelectAndReplace || capability == .axValueRewrite) {
                        let range = CFRange(location: insertionAnchor, length: removeLength)
                        _ = typingService.streamingSelectAndReplace(in: element, range: range, with: "")
                    } else {
                        _ = typingService.streamingSendBackspaces(count: removeLength, targetPID: targetPID)
                    }
                    continuation.resume()
                }
            }
        }

        // Clean up sentence pipeline (if active) before resetting
        if let pipeline = sentencePipeline {
            await pipeline.reset()
        }
        print("[StreamingInsertion] cancel() complete — resetting")
        reset()
    }

    func pauseInsertion() {
        print("[StreamingInsertion] Pausing insertion")
        insertionPaused = true
    }

    func resumeInsertion() {
        print("[StreamingInsertion] Resuming insertion")
        insertionPaused = false

        // Drain any text that accumulated while paused — always route through handlePartialUpdate
        if let pending = pendingText {
            pendingText = nil
            handlePartialUpdate(pending)
        } else if !lastFullTranscription.isEmpty {
            handlePartialUpdate(lastFullTranscription)
        }
    }

    // MARK: - Internal

    private func handlePartialUpdate(_ newText: String) {
        guard !newText.isEmpty else { return }

        // Buffer text if we're still preparing
        if state == .preparing {
            pendingText = newText
            print("[StreamingInsertion] Buffering text during preparing phase (\(newText.count) chars)")
            return
        }

        guard state == .streaming || state == .finalizing else { return }

        lastFullTranscription = newText

        // In sentenceAI mode, route through the pipeline
        if mode == .sentenceAI, let pipeline = sentencePipeline {
            Task { [weak self] in
                // Feed the full transcription to the pipeline
                await pipeline.feedTranscription(newText)
                // Get the pipeline's reconstructed text (enhanced sentences + raw tail)
                let pipelineText = await pipeline.getFullText()
                await MainActor.run { [weak self] in
                    guard let self, self.state == .streaming || self.state == .finalizing else { return }
                    self.handlePipelineTextUpdate(pipelineText)
                }
            }
            return
        }

        // Raw mode: insert transcription as-is
        insertSegmentText(fromFullText: newText)
    }

    /// Called when the sentence pipeline produces updated text (from feedTranscription or onSentenceEnhanced).
    private func handlePipelineTextUpdate(_ pipelineFullText: String) {
        guard state == .streaming || state == .finalizing else { return }

        // Extract the segment text by removing the committed prefix
        let segmentText = extractSegmentText(from: pipelineFullText)

        guard segmentText != desiredText else { return }

        desiredText = segmentText

        guard !insertionPaused else {
            // Store the raw transcription (not pipeline text) so drain goes through the pipeline again
            pendingText = lastFullTranscription
            return
        }

        // Coalesce: if an insertion is already in flight, store raw transcription for re-processing
        if insertionTask != nil {
            pendingText = lastFullTranscription
            return
        }

        // Throttle: enforce minimum interval between insertions
        if let lastTime = lastInsertionTime,
           Date().timeIntervalSince(lastTime) < minimumInsertionInterval {
            pendingText = lastFullTranscription
            scheduleThrottledDrain()
            return
        }

        executeInsertion(segmentText)
    }

    /// Extract segment text from full text by removing the committed prefix.
    private func extractSegmentText(from fullText: String) -> String {
        if committedPrefix.isEmpty {
            return fullText
        } else if fullText.hasPrefix(committedPrefix) {
            return String(fullText.dropFirst(committedPrefix.count))
        } else {
            let commonLen = zip(committedPrefix, fullText).prefix(while: { $0 == $1 }).count
            return String(fullText.dropFirst(commonLen))
        }
    }

    /// Raw-mode insertion path: extract segment from full transcription text and insert.
    private func insertSegmentText(fromFullText newText: String) {
        let segmentText = extractSegmentText(from: newText)

        guard segmentText != desiredText else { return }

        desiredText = segmentText

        guard !insertionPaused else {
            pendingText = newText
            return
        }

        // Coalesce: if an insertion is already in flight, store the full text for later
        if insertionTask != nil {
            pendingText = newText
            return
        }

        // Throttle: enforce minimum interval between insertions
        if let lastTime = lastInsertionTime,
           Date().timeIntervalSince(lastTime) < minimumInsertionInterval {
            pendingText = newText
            scheduleThrottledDrain()
            return
        }

        executeInsertion(segmentText)
    }

    /// Schedule a delayed drain so throttled text is never dropped.
    private func scheduleThrottledDrain() {
        let interval = minimumInsertionInterval
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            guard let self, self.state == .streaming || self.state == .finalizing else { return }
            if let pending = self.pendingText {
                self.pendingText = nil
                self.handlePartialUpdate(pending)
            }
        }
    }

    // MARK: - Silence Detection

    private func handleAudioLevel(_ level: CGFloat) {
        guard mode == .sentenceAI, let pipeline = sentencePipeline else { return }

        let silenceThreshold: CGFloat = 0.01

        if level < silenceThreshold {
            // Audio is silent — track when silence started
            if silenceStart == nil {
                silenceStart = Date()
            } else if let start = silenceStart {
                let duration = Date().timeIntervalSince(start)
                Task {
                    await pipeline.feedSilenceDuration(duration)
                }
            }
        } else {
            // Audio is active — clear silence tracking
            silenceStart = nil
        }
    }

    private func executeInsertion(_ textToInsert: String) {
        let previousApplied = appliedText

        // Capture ALL needed values as locals BEFORE creating the detached task
        let typingService = self.typingService
        let targetPID = self.targetPID
        let targetElement = self.targetElement
        let insertionAnchor = self.insertionAnchor
        let initialSelectionLength = self.initialSelectionLength
        let capability = self.capability
        let needsRecapture = self.needsRecapture
        let expectedCursorPos = insertionAnchor + (previousApplied as NSString).length
        let cursorDriftTolerance = self.cursorDriftTolerance
        let lastSplitTime = self.lastSplitTime
        let lastFullTranscription = self.lastFullTranscription

        insertionTask = Task.detached { [weak self] in
            // Step A: Recapture if needed after split/app-switch
            var currentAnchor = insertionAnchor
            var currentElement = targetElement
            var currentCapability = capability

            if needsRecapture {
                let newElement = typingService.getFocusedTextElement()
                let newPoint = newElement.flatMap { typingService.getInsertionPoint(for: $0) }
                let newCap = newElement.flatMap { typingService.probeStreamingCapability(for: $0) } ?? .cgEventOnly
                currentElement = newElement
                currentCapability = newCap
                if let newPoint { currentAnchor = newPoint.location }

                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.targetElement = newElement
                    self.insertionAnchor = currentAnchor
                    self.capability = newCap
                    self.needsRecapture = false
                    print("[StreamingInsertion] Recaptured target — anchor=\(currentAnchor), capability=\(newCap)")
                }
            }

            // Step A.5: Check if target app is still focused
            if let pid = targetPID {
                let frontApp = await MainActor.run { NSWorkspace.shared.frontmostApplication }
                if frontApp?.processIdentifier != pid {
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        self.insertionTask = nil
                        self.pauseInsertion()
                    }
                    return  // skip this insertion, text is stored as pending
                } else {
                    let paused = await MainActor.run { [weak self] in self?.insertionPaused ?? false }
                    if paused {
                        // App regained focus — clear pause, recapture, and drain pending text
                        await MainActor.run { [weak self] in
                            guard let self else { return }
                            if self.insertionPaused {
                                self.insertionPaused = false
                                self.needsRecapture = true
                                self.insertionTask = nil
                                // Drain pending text to trigger insertion with recaptured element
                                if let pending = self.pendingText {
                                    self.pendingText = nil
                                    self.handlePartialUpdate(pending)
                                } else if !self.lastFullTranscription.isEmpty {
                                    self.handlePartialUpdate(self.lastFullTranscription)
                                }
                            }
                        }
                        return  // let the drain handle the next insertion
                    }
                }
            }

            // Step B: Interference detection — check if cursor has drifted
            let withinCooldown = lastSplitTime.map { Date().timeIntervalSince($0) < 0.5 } ?? false
            if !previousApplied.isEmpty,
               currentCapability != .cgEventOnly,
               !needsRecapture,
               !withinCooldown,
               let element = currentElement,
               let currentRange = typingService.getInsertionPoint(for: element) {
                let actualCursorPos = currentRange.location
                let drifted = actualCursorPos >= 0 && abs(actualCursorPos - expectedCursorPos) > cursorDriftTolerance
                let hasSelection = currentRange.length > 0

                if drifted || hasSelection {
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        print("[StreamingInsertion] Interference detected — cursor drifted=\(drifted), hasSelection=\(hasSelection)")
                        self.splitSession(lastFullTranscription: lastFullTranscription)
                        self.insertionTask = nil
                        if let pending = self.pendingText ?? Optional(lastFullTranscription) {
                            self.pendingText = nil
                            self.handlePartialUpdate(pending)
                        }
                    }
                    return
                }
            }

            // Step C: Perform the actual insertion
            let success: Bool
            if previousApplied.isEmpty && initialSelectionLength == 0 {
                // First insertion with no pre-existing selection — simple insert
                success = typingService.streamingInsertText(textToInsert, targetPID: targetPID)
            } else {
                // Replace previously applied text (or initial selection) with new text
                let replaceLength = previousApplied.isEmpty
                    ? initialSelectionLength
                    : (previousApplied as NSString).length
                let range = CFRange(location: currentAnchor, length: replaceLength)

                if let element = currentElement,
                   (currentCapability == .axSelectAndReplace || currentCapability == .axValueRewrite) {
                    success = typingService.streamingSelectAndReplace(in: element, range: range, with: textToInsert)
                } else {
                    // Fallback: backspace then retype
                    let backspaced = typingService.streamingSendBackspaces(count: range.length, targetPID: targetPID)
                    let inserted = typingService.streamingInsertText(textToInsert, targetPID: targetPID)
                    success = backspaced && inserted
                }
            }

            // Step D: Update state on MainActor
            await MainActor.run { [weak self] in
                guard let self else { return }

                if success {
                    self.appliedText = textToInsert
                    self.consecutiveFailures = 0
                } else {
                    self.consecutiveFailures += 1
                    print("[StreamingInsertion] Insertion failed (consecutive: \(self.consecutiveFailures))")

                    // Downgrade capability after repeated failures
                    if self.consecutiveFailures >= 3 {
                        if self.capability == .axSelectAndReplace {
                            print("[StreamingInsertion] Downgrading capability: axSelectAndReplace → axValueRewrite")
                            let fromCap = AnalyticsStreamingCapability(from: self.capability)
                            self.capability = .axValueRewrite
                            AnalyticsService.shared.capture(
                                .streamingDictationFallback,
                                properties: [
                                    "from_capability": fromCap.rawValue,
                                    "to_capability": AnalyticsStreamingCapability(from: self.capability).rawValue,
                                ]
                            )
                        } else if self.capability == .axValueRewrite {
                            print("[StreamingInsertion] Downgrading capability: axValueRewrite → cgEventOnly")
                            let fromCap = AnalyticsStreamingCapability(from: self.capability)
                            self.capability = .cgEventOnly
                            AnalyticsService.shared.capture(
                                .streamingDictationFallback,
                                properties: [
                                    "from_capability": fromCap.rawValue,
                                    "to_capability": AnalyticsStreamingCapability(from: self.capability).rawValue,
                                ]
                            )
                        }
                        self.consecutiveFailures = 0
                    }
                }

                self.lastInsertionTime = Date()
                self.insertionTask = nil

                // Drain any coalesced pending text
                if let pending = self.pendingText {
                    self.pendingText = nil
                    self.handlePartialUpdate(pending)
                }
            }
        }
    }

    private func splitSession(lastFullTranscription: String) {
        guard state == .streaming else { return }

        print("[StreamingInsertion] Splitting session — interference detected, committing prefix (\(lastFullTranscription.count) chars)")
        committedPrefix = lastFullTranscription
        committedSegmentCount += 1

        // Clear segment state for the new segment
        appliedText = ""
        desiredText = ""
        initialSelectionLength = 0
        consecutiveFailures = 0
        needsRecapture = true
        lastSplitTime = Date()

        // Reset sentence pipeline for the new segment
        if let pipeline = sentencePipeline {
            Task {
                await pipeline.resetForNewSegment()
            }
        }

        print("[StreamingInsertion] Split #\(committedSegmentCount) complete — will recapture on next insertion")
    }

    func reset() {
        print("[StreamingInsertion] Resetting all state to idle")

        captureTask?.cancel()
        captureTask = nil
        insertionTask?.cancel()
        insertionTask = nil
        subscriptions.removeAll()
        audioLevelSubscription?.cancel()
        audioLevelSubscription = nil

        state = .idle
        desiredText = ""
        appliedText = ""
        targetPID = nil
        targetElement = nil
        insertionAnchor = 0
        initialSelectionLength = 0
        capability = .cgEventOnly
        pendingText = nil
        consecutiveFailures = 0
        lastInsertionTime = nil
        insertionPaused = false
        committedPrefix = ""
        committedSegmentCount = 0
        needsRecapture = false
        lastSplitTime = nil
        lastFullTranscription = ""
        mode = .raw
        // Fire-and-forget pipeline reset (safety net — explicit stop/cancel paths await this)
        if let pipeline = sentencePipeline {
            Task { await pipeline.reset() }
        }
        sentencePipeline = nil
        silenceStart = nil
    }
}
