import AppKit
import ApplicationServices
import Carbon.HIToolbox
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

    enum InsertionBackend {
        case typingService    // AX/CGEvent (existing fallback)
        case inputMethod      // IMKit IPC (primary when IM is active)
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

    // MARK: - Backend selection
    private var backend: InsertionBackend = .typingService
    private var imObservers: [NSObjectProtocol] = []
    private var imTerminationObserver: NSObjectProtocol?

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
    private(set) var wasPaused: Bool = false
    private let minimumInsertionInterval: TimeInterval = 0.15
    private var captureTask: Task<Void, Never>?
    private var throttleDrainScheduled: Bool = false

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
        audioLevelPublisher: AnyPublisher<CGFloat, Never>? = nil,
        promptOverride: String? = nil
    ) {
        guard state == .idle else {
            DebugLogger.shared.warning("start() called but state is \(state), ignoring", source: "StreamingInsertion")
            return
        }

        DebugLogger.shared.info("Starting — transitioning to .preparing, mode=\(mode)", source: "StreamingInsertion")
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

        // Detect insertion backend
        self.backend = detectInsertionBackend()
        DebugLogger.shared.info("Selected backend: \(backend)", source: "StreamingInsertion")

        // Wire sentence pipeline for sentenceAI mode
        if mode == .sentenceAI, let pipeline = sentencePipeline {
            self.sentencePipeline = pipeline
            Task { [weak self] in
                await pipeline.start(overrideSystemPrompt: promptOverride) { [weak self] enhancedFullText in
                    // onSentenceEnhanced callback — dispatch to @MainActor for insertion
                    Task { @MainActor [weak self] in
                        guard let self, self.state == .streaming else { return }
                        if self.backend == .inputMethod {
                            self.handlePipelineTextUpdateViaIM(enhancedFullText)
                        } else {
                            self.handlePipelineTextUpdate(enhancedFullText)
                        }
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

        if backend == .inputMethod {
            // IM backend: no AX capture needed — transition directly to streaming
            state = .streaming
            DebugLogger.shared.info("Transitioning to .streaming (IM backend)", source: "StreamingInsertion")

            // Notify IM that dictation has started
            postIMNotification(FluidVoiceIMIPC.dictationStarted)

            // Subscribe to partial transcription immediately (no deferred subscription)
            partialTranscription
                .removeDuplicates()
                .debounce(for: .milliseconds(100), scheduler: DispatchQueue.main)
                .sink { [weak self] newText in
                    guard let self, self.state == .streaming else { return }
                    self.handlePartialUpdate(newText)
                }
                .store(in: &self.subscriptions)

            // Observe IM → App notifications
            let clientDeactivatedObserver = DistributedNotificationCenter.default().addObserver(
                forName: FluidVoiceIMIPC.clientDeactivated,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self, self.state == .streaming else { return }
                self.splitSession(lastFullTranscription: self.lastFullTranscription)
            }
            imObservers.append(clientDeactivatedObserver)

            let secureFieldObserver = DistributedNotificationCenter.default().addObserver(
                forName: FluidVoiceIMIPC.secureFieldDetected,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self, self.state == .streaming else { return }
                self.pauseInsertion()
            }
            imObservers.append(secureFieldObserver)

            let secureFieldClearedObserver = DistributedNotificationCenter.default().addObserver(
                forName: FluidVoiceIMIPC.secureFieldCleared,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self, self.state == .streaming else { return }
                self.resumeInsertion()
            }
            imObservers.append(secureFieldClearedObserver)

            let cancelObserver = DistributedNotificationCenter.default().addObserver(
                forName: FluidVoiceIMIPC.cancelRequested,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self, self.state == .streaming else { return }
                DebugLogger.shared.info("IM cancel requested (Escape key)", source: "StreamingInsertion")
                // Post a local notification so ContentView can cancel the recording
                NotificationCenter.default.post(name: Notification.Name("com.fluidvoice.im.localCancelRequest"), object: nil)
            }
            self.imObservers.append(cancelObserver)

            // IM-06: observe IM crash — degrade gracefully, do NOT switch backend mid-session
            imTerminationObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didTerminateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                guard let self, self.state == .streaming, self.backend == .inputMethod,
                      let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.bundleIdentifier == FluidVoiceIMIPC.imBundleID else { return }
                DebugLogger.shared.warning("IM process terminated during streaming — degrading to finalize", source: "StreamingInsertion")
                // Marked text was committed by macOS when the IM crashed (deactivateServer/crash cleanup).
                // Treat desiredText as committed and finalize.
                self.appliedText = self.desiredText
                self.state = .finalizing
                self.subscriptions.removeAll()
                self.removeIMObservers()
            }
        } else {
            // TypingService backend: capture target element and probe capability on a background thread,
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

                    DebugLogger.shared.debug("Capture complete — element=\(element != nil), anchor=\(self.insertionAnchor), selection=\(self.initialSelectionLength), capability=\(cap)", source: "StreamingInsertion")
                    self.state = .streaming
                    DebugLogger.shared.info("Transitioning to .streaming", source: "StreamingInsertion")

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
                        DebugLogger.shared.debug("Draining buffered text from preparing phase", source: "StreamingInsertion")
                        self.handlePartialUpdate(pending)
                    }
                }
            }
        }
    }

    func stop() async -> String {
        guard state == .streaming || state == .preparing else {
            if state == .idle {
                DebugLogger.shared.debug("stop() called while idle, returning empty", source: "StreamingInsertion")
                return ""
            }
            DebugLogger.shared.warning("stop() called in state \(state), returning current appliedText", source: "StreamingInsertion")
            return appliedText
        }

        if state == .preparing {
            DebugLogger.shared.info("stop() during preparing — cancelling capture and resetting", source: "StreamingInsertion")
            captureTask?.cancel()
            reset()
            return ""
        }

        DebugLogger.shared.info("Transitioning to .finalizing", source: "StreamingInsertion")
        state = .finalizing
        subscriptions.removeAll()
        audioLevelSubscription?.cancel()
        audioLevelSubscription = nil
        silenceStart = nil

        if backend == .inputMethod {
            removeIMObservers()
            let finalText = desiredText
            writeIMState([FluidVoiceIMIPC.keyFinalText: finalText])
            postIMNotification(FluidVoiceIMIPC.dictationStopped)
            DebugLogger.shared.info("stop() complete (IM backend) — returning \(finalText.count) characters", source: "StreamingInsertion")
            // State stays at .finalizing — caller calls reset() after finalization (same as .typingService path)
            return finalText
        }

        // Wait for any in-flight insertion to complete
        if let task = insertionTask {
            DebugLogger.shared.debug("Awaiting in-flight insertion task", source: "StreamingInsertion")
            await task.value
        }

        // Drain any remaining pending text
        if let pending = pendingText {
            DebugLogger.shared.debug("Draining pending text during finalization", source: "StreamingInsertion")
            pendingText = nil
            handlePartialUpdate(pending)
            if let task = insertionTask {
                await task.value
            }
        }

        let result = appliedText
        DebugLogger.shared.info("stop() complete — returning \(result.count) characters", source: "StreamingInsertion")
        return result
    }

    func replaceAllInsertedText(with finalText: String) async {
        guard state == .finalizing else {
            DebugLogger.shared.warning("replaceAllInsertedText called but state is \(state), ignoring", source: "StreamingInsertion")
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
            DebugLogger.shared.debug("replaceAllInsertedText — no prior text, inserting directly", source: "StreamingInsertion")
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

        DebugLogger.shared.debug("replaceAllInsertedText — replacing \(replaceLength) UTF-16 units at anchor \(insertionAnchor)", source: "StreamingInsertion")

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
        DebugLogger.shared.debug("replaceAllInsertedText complete", source: "StreamingInsertion")
    }

    func cancel() async {
        guard state == .streaming || state == .preparing else {
            DebugLogger.shared.warning("cancel() called in state \(state), ignoring", source: "StreamingInsertion")
            return
        }

        if state == .preparing {
            DebugLogger.shared.info("cancel() during preparing — cancelling capture and resetting", source: "StreamingInsertion")
            captureTask?.cancel()
            reset()
            return
        }

        DebugLogger.shared.info("Transitioning to .cancelling", source: "StreamingInsertion")
        state = .cancelling
        subscriptions.removeAll()
        audioLevelSubscription?.cancel()
        audioLevelSubscription = nil
        silenceStart = nil

        if backend == .inputMethod {
            removeIMObservers()
            postIMNotification(FluidVoiceIMIPC.dictationCancelled)
            // Clean up sentence pipeline (if active) before resetting
            if let pipeline = sentencePipeline {
                await pipeline.reset()
            }
            DebugLogger.shared.info("cancel() complete (IM backend) — resetting", source: "StreamingInsertion")
            reset()
            return
        }

        // Wait for any in-flight insertion to complete
        if let task = insertionTask {
            DebugLogger.shared.debug("Awaiting in-flight insertion task before cancellation cleanup", source: "StreamingInsertion")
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

            DebugLogger.shared.debug("Removing \(removeLength) UTF-16 units of streamed text", source: "StreamingInsertion")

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
        DebugLogger.shared.info("cancel() complete — resetting", source: "StreamingInsertion")
        reset()
    }

    func pauseInsertion() {
        DebugLogger.shared.info("Pausing insertion", source: "StreamingInsertion")
        insertionPaused = true
        wasPaused = true
    }

    func resumeInsertion() {
        DebugLogger.shared.info("Resuming insertion", source: "StreamingInsertion")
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
            DebugLogger.shared.debug("Buffering text during preparing phase (\(newText.count) chars)", source: "StreamingInsertion")
            return
        }

        guard state == .streaming || state == .finalizing else { return }

        lastFullTranscription = newText

        if backend == .inputMethod {
            // IM backend: route through pipeline if sentenceAI, otherwise write directly
            if mode == .sentenceAI, let pipeline = sentencePipeline {
                Task { [weak self] in
                    await pipeline.feedTranscription(newText)
                    let pipelineText = await pipeline.getFullText()
                    await MainActor.run { [weak self] in
                        guard let self, self.state == .streaming || self.state == .finalizing else { return }
                        self.handlePipelineTextUpdateViaIM(pipelineText)
                    }
                }
            } else {
                let segmentText = extractSegmentText(from: newText)
                guard segmentText != desiredText else { return }
                desiredText = segmentText
                appliedText = segmentText  // trust that IM applied it
                writeIMState([FluidVoiceIMIPC.keyPartialText: segmentText])
                postIMNotification(FluidVoiceIMIPC.transcriptionUpdated)
            }
            return
        }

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

    /// IM-backend variant: writes pipeline text to plist instead of executing AX/CGEvent insertion.
    private func handlePipelineTextUpdateViaIM(_ pipelineFullText: String) {
        guard state == .streaming || state == .finalizing else { return }

        let segmentText = extractSegmentText(from: pipelineFullText)
        guard segmentText != desiredText else { return }

        desiredText = segmentText
        appliedText = segmentText  // trust that IM applied it

        guard !insertionPaused else {
            pendingText = lastFullTranscription
            return
        }

        writeIMState([FluidVoiceIMIPC.keyPartialText: segmentText])
        postIMNotification(FluidVoiceIMIPC.transcriptionUpdated)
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
        guard !throttleDrainScheduled else { return }
        throttleDrainScheduled = true
        let interval = minimumInsertionInterval
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            guard let self else { return }
            self.throttleDrainScheduled = false
            guard self.state == .streaming || self.state == .finalizing else { return }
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
                    DebugLogger.shared.debug("Recaptured target — anchor=\(currentAnchor), capability=\(newCap)", source: "StreamingInsertion")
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
                        DebugLogger.shared.warning("Interference detected — cursor drifted=\(drifted), hasSelection=\(hasSelection)", source: "StreamingInsertion")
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
                    let inserted = backspaced ? typingService.streamingInsertText(textToInsert, targetPID: targetPID) : false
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
                    DebugLogger.shared.warning("Insertion failed (consecutive: \(self.consecutiveFailures))", source: "StreamingInsertion")

                    // Downgrade capability after repeated failures
                    if self.consecutiveFailures >= 3 {
                        let failureCount = self.consecutiveFailures
                        if self.capability == .axSelectAndReplace {
                            DebugLogger.shared.warning("Downgrading capability: axSelectAndReplace → axValueRewrite", source: "StreamingInsertion")
                            let fromCap = AnalyticsStreamingCapability(from: self.capability)
                            self.capability = .axValueRewrite
                            AnalyticsService.shared.capture(
                                .streamingDictationFallback,
                                properties: [
                                    "from_capability": fromCap.rawValue,
                                    "to_capability": AnalyticsStreamingCapability(from: self.capability).rawValue,
                                    "failure_count": failureCount,
                                ]
                            )
                        } else if self.capability == .axValueRewrite {
                            DebugLogger.shared.warning("Downgrading capability: axValueRewrite → cgEventOnly", source: "StreamingInsertion")
                            let fromCap = AnalyticsStreamingCapability(from: self.capability)
                            self.capability = .cgEventOnly
                            AnalyticsService.shared.capture(
                                .streamingDictationFallback,
                                properties: [
                                    "from_capability": fromCap.rawValue,
                                    "to_capability": AnalyticsStreamingCapability(from: self.capability).rawValue,
                                    "failure_count": failureCount,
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

        DebugLogger.shared.info("Splitting session — interference detected, committing prefix (\(lastFullTranscription.count) chars)", source: "StreamingInsertion")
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

        // For IM backend: notify the IM to commit current marked text and start new segment
        if backend == .inputMethod {
            let currentSegment = extractSegmentText(from: lastFullTranscription)
            commitSegmentViaIM(currentSegment, remainingPartial: "")
            needsRecapture = false // IM doesn't need AX recapture
        }

        DebugLogger.shared.info("Split #\(committedSegmentCount) complete — will recapture on next insertion", source: "StreamingInsertion")
    }

    // MARK: - Input Method Backend

    private func detectInsertionBackend() -> InsertionBackend {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else {
            return .typingService
        }
        guard let sourceIDPtr = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else {
            return .typingService
        }
        let sourceID = Unmanaged<CFString>.fromOpaque(sourceIDPtr).takeUnretainedValue() as String
        // Check against both the mode ID and the top-level IM source ID
        if sourceID == FluidVoiceIMIPC.imInputSourceModeID || sourceID == FluidVoiceIMIPC.imInputSourceID {
            return .inputMethod
        }
        return .typingService
    }

    private func writeIMState(_ updates: [String: Any]) {
        var state: [String: Any] = [
            FluidVoiceIMIPC.keyTimestamp: Date().timeIntervalSinceReferenceDate,
        ]
        for (key, value) in updates {
            state[key] = value
        }
        (state as NSDictionary).write(toFile: FluidVoiceIMIPC.plistPath, atomically: true)
    }

    private func postIMNotification(_ name: Notification.Name) {
        DistributedNotificationCenter.default().postNotificationName(
            name,
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
    }

    private func commitSegmentViaIM(_ commitText: String, remainingPartial: String) {
        writeIMState([
            FluidVoiceIMIPC.keyCommitText: commitText,
            FluidVoiceIMIPC.keyPartialText: remainingPartial,
        ])
        postIMNotification(FluidVoiceIMIPC.segmentCommit)
    }

    private func removeIMObservers() {
        for observer in imObservers {
            DistributedNotificationCenter.default().removeObserver(observer)
        }
        imObservers.removeAll()
    }

    private func clearIMPlist() {
        try? FileManager.default.removeItem(atPath: FluidVoiceIMIPC.plistPath)
    }

    func reset() {
        DebugLogger.shared.info("Resetting all state to idle", source: "StreamingInsertion")

        captureTask?.cancel()
        captureTask = nil
        insertionTask?.cancel()
        insertionTask = nil
        subscriptions.removeAll()
        audioLevelSubscription?.cancel()
        audioLevelSubscription = nil
        removeIMObservers()
        if let obs = imTerminationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            imTerminationObserver = nil
        }
        if backend == .inputMethod {
            clearIMPlist()
        }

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
        wasPaused = false
        throttleDrainScheduled = false
        committedPrefix = ""
        committedSegmentCount = 0
        needsRecapture = false
        lastSplitTime = nil
        lastFullTranscription = ""
        mode = .raw
        backend = .typingService
        // Fire-and-forget pipeline reset (safety net — explicit stop/cancel paths await this)
        if let pipeline = sentencePipeline {
            Task { await pipeline.reset() }
        }
        sentencePipeline = nil
        silenceStart = nil
    }
}
