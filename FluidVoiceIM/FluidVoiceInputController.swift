import Cocoa
import Carbon.HIToolbox
import InputMethodKit

/// FluidVoice input method controller. Handles marked text for streaming
/// dictation and passes all keystrokes through transparently when not dictating.
@objc(FluidVoiceInputController)
class FluidVoiceInputController: IMKInputController {

    // MARK: - State

    private(set) var isDictating = false
    private var currentMarkedText = ""
    private var lastProcessedTimestamp: TimeInterval = 0
    private var secureInputPaused = false

    // MARK: - Watchdog (IM-06: main app crash recovery)
    private var watchdogTimer: DispatchSourceTimer?
    private let watchdogStaleThreshold: TimeInterval = 30

    // MARK: - Recognized events

    override func recognizedEvents(_ sender: Any!) -> Int {
        let events: NSEvent.EventTypeMask = [.keyDown]
        return Int(events.rawValue)
    }

    // MARK: - Keystroke handling (transparent pass-through)

    override func handle(_ event: NSEvent!, client sender: Any!) -> Bool {
        guard let event = event else { return false }

        // When not dictating, pass everything through — completely transparent
        if !isDictating { return false }

        // During dictation, intercept Escape to cancel
        if event.type == .keyDown && event.keyCode == UInt16(kVK_Escape) {
            let client = (sender as? IMKTextInput) ?? (self.client() as? IMKTextInput)
            cancelDictation(client: client)
            return true // consumed
        }

        // All other keys pass through during dictation.
        // If the user types, IMKit will call commitComposition automatically.
        return false
    }

    // MARK: - Commit composition

    override func commitComposition(_ sender: Any!) {
        if isDictating && !currentMarkedText.isEmpty {
            let client = (sender as? IMKTextInput) ?? (self.client() as? IMKTextInput)
            // Clear marked text first to sync IMKit internal state
            client?.setMarkedText(
                NSAttributedString(string: ""),
                selectionRange: NSRange(location: 0, length: 0),
                replacementRange: NSRange(location: NSNotFound, length: NSNotFound)
            )
            // Then commit the text
            client?.insertText(
                currentMarkedText,
                replacementRange: NSRange(location: NSNotFound, length: NSNotFound)
            )
            currentMarkedText = ""
            // Notify main app — triggers session split
            DistributedNotificationCenter.default().postNotificationName(
                FluidVoiceIMIPC.clientDeactivated,
                object: nil,
                userInfo: nil,
                deliverImmediately: true
            )
            NSLog("[FluidVoiceIM] commitComposition — committed marked text, notified main app")
        }
        // Do NOT call super — we've already committed. Calling super risks double-commit.
    }

    // MARK: - Server lifecycle

    override func activateServer(_ sender: Any!) {
        super.activateServer(sender)
        IMCoordinator.shared.activeController = self
        NSLog("[FluidVoiceIM] activateServer — this controller is now active")
    }

    override func deactivateServer(_ sender: Any!) {
        // Commit pending marked text when user switches apps
        if isDictating && !currentMarkedText.isEmpty {
            let client = (sender as? IMKTextInput) ?? (self.client() as? IMKTextInput)
            client?.setMarkedText(
                NSAttributedString(string: ""),
                selectionRange: NSRange(location: 0, length: 0),
                replacementRange: NSRange(location: NSNotFound, length: NSNotFound)
            )
            client?.insertText(
                currentMarkedText,
                replacementRange: NSRange(location: NSNotFound, length: NSNotFound)
            )
            currentMarkedText = ""
            // Notify main app of app-switch
            DistributedNotificationCenter.default().postNotificationName(
                FluidVoiceIMIPC.clientDeactivated,
                object: nil,
                userInfo: nil,
                deliverImmediately: true
            )
            NSLog("[FluidVoiceIM] deactivateServer — committed marked text on app switch")
        }
        if IMCoordinator.shared.activeController === self {
            IMCoordinator.shared.activeController = nil
        }
        super.deactivateServer(sender)
    }

    override func inputControllerWillClose() {
        if isDictating && !currentMarkedText.isEmpty {
            if let client = self.client() as? IMKTextInput {
                client.setMarkedText(
                    NSAttributedString(string: ""),
                    selectionRange: NSRange(location: 0, length: 0),
                    replacementRange: NSRange(location: NSNotFound, length: NSNotFound)
                )
                client.insertText(
                    currentMarkedText,
                    replacementRange: NSRange(location: NSNotFound, length: NSNotFound)
                )
            }
            DistributedNotificationCenter.default().postNotificationName(
                FluidVoiceIMIPC.clientDeactivated,
                object: nil,
                userInfo: nil,
                deliverImmediately: true
            )
            currentMarkedText = ""
        }
        if IMCoordinator.shared.activeController === self {
            IMCoordinator.shared.activeController = nil
        }
        super.inputControllerWillClose()
    }

    // MARK: - Coordinator callbacks

    func dictationDidStart() {
        isDictating = true
        currentMarkedText = ""
        lastProcessedTimestamp = 0
        secureInputPaused = false

        // IM-06 edge case 3: check secure input at dictation start
        if IsSecureEventInputEnabled() {
            secureInputPaused = true
            DistributedNotificationCenter.default().postNotificationName(
                FluidVoiceIMIPC.secureFieldDetected,
                object: nil,
                userInfo: nil,
                deliverImmediately: true
            )
            NSLog("[FluidVoiceIM] Secure input detected at dictation start — pausing immediately")
        }

        startWatchdog()
        NSLog("[FluidVoiceIM] Dictation started")
    }

    func transcriptionDidUpdate() {
        guard isDictating else { return }

        // Check for secure input — clear visible marked text, pause display, notify main app
        if IsSecureEventInputEnabled() {
            if !secureInputPaused {
                secureInputPaused = true
                // Clear any visible marked text from the client
                if !currentMarkedText.isEmpty, let client = self.client() as? IMKTextInput {
                    client.setMarkedText(
                        NSAttributedString(string: ""),
                        selectionRange: NSRange(location: 0, length: 0),
                        replacementRange: NSRange(location: NSNotFound, length: NSNotFound)
                    )
                }
                DistributedNotificationCenter.default().postNotificationName(
                    FluidVoiceIMIPC.secureFieldDetected,
                    object: nil,
                    userInfo: nil,
                    deliverImmediately: true
                )
                NSLog("[FluidVoiceIM] Secure input detected — cleared marked text, pausing")
            }
            return
        }
        // Resume from secure input pause
        if secureInputPaused {
            secureInputPaused = false
            DistributedNotificationCenter.default().postNotificationName(
                FluidVoiceIMIPC.secureFieldCleared,
                object: nil,
                userInfo: nil,
                deliverImmediately: true
            )
            NSLog("[FluidVoiceIM] Secure input cleared — resuming")
        }

        guard let client = self.client() as? IMKTextInput else {
            // No active client — notify main app
            DistributedNotificationCenter.default().postNotificationName(
                FluidVoiceIMIPC.clientDeactivated,
                object: nil,
                userInfo: nil,
                deliverImmediately: true
            )
            return
        }

        guard let state = NSDictionary(contentsOfFile: FluidVoiceIMIPC.plistPath),
              let text = state[FluidVoiceIMIPC.keyPartialText] as? String,
              let timestamp = state[FluidVoiceIMIPC.keyTimestamp] as? TimeInterval,
              timestamp > lastProcessedTimestamp else {
            return // stale or missing
        }

        lastProcessedTimestamp = timestamp

        // Update marked text with underline styling
        client.setMarkedText(
            styledMarkedText(text),
            selectionRange: NSRange(location: text.utf16.count, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: NSNotFound)
        )
        currentMarkedText = text
    }

    func segmentDidCommit() {
        guard isDictating else { return }
        guard let client = self.client() as? IMKTextInput else { return }
        guard let state = NSDictionary(contentsOfFile: FluidVoiceIMIPC.plistPath),
              let commitText = state[FluidVoiceIMIPC.keyCommitText] as? String,
              !commitText.isEmpty else {
            return
        }

        // Update staleness timestamp
        if let timestamp = state[FluidVoiceIMIPC.keyTimestamp] as? TimeInterval {
            lastProcessedTimestamp = timestamp
        }

        // Clear existing marked text before committing
        client.setMarkedText(
            NSAttributedString(string: ""),
            selectionRange: NSRange(location: 0, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: NSNotFound)
        )

        // Commit the finished segment
        client.insertText(
            commitText,
            replacementRange: NSRange(location: NSNotFound, length: NSNotFound)
        )

        // Set marked text for the uncommitted tail (next segment)
        if let partialText = state[FluidVoiceIMIPC.keyPartialText] as? String,
           !partialText.isEmpty {
            client.setMarkedText(
                styledMarkedText(partialText),
                selectionRange: NSRange(location: partialText.utf16.count, length: 0),
                replacementRange: NSRange(location: NSNotFound, length: NSNotFound)
            )
            currentMarkedText = partialText
        } else {
            client.setMarkedText(
                NSAttributedString(string: ""),
                selectionRange: NSRange(location: 0, length: 0),
                replacementRange: NSRange(location: NSNotFound, length: NSNotFound)
            )
            currentMarkedText = ""
        }

        NSLog("[FluidVoiceIM] Segment committed (\(commitText.count) chars)")
    }

    func dictationDidStop() {
        cancelWatchdog()
        guard isDictating else { return }
        guard let client = self.client() as? IMKTextInput else {
            isDictating = false
            return
        }
        guard let state = NSDictionary(contentsOfFile: FluidVoiceIMIPC.plistPath),
              let finalText = state[FluidVoiceIMIPC.keyFinalText] as? String,
              !finalText.isEmpty else {
            // No final text — just clear marked text
            client.setMarkedText(
                NSAttributedString(string: ""),
                selectionRange: NSRange(location: 0, length: 0),
                replacementRange: NSRange(location: NSNotFound, length: NSNotFound)
            )
            isDictating = false
            currentMarkedText = ""
            return
        }

        if IsSecureEventInputEnabled() {
            // Do NOT commit text into a secure field — just clear marked text
            client.setMarkedText(
                NSAttributedString(string: ""),
                selectionRange: NSRange(location: 0, length: 0),
                replacementRange: NSRange(location: NSNotFound, length: NSNotFound)
            )
            isDictating = false
            currentMarkedText = ""
            cancelWatchdog()
            NSLog("[FluidVoiceIM] dictationDidStop — secure field, cleared without committing")
            return
        }

        // Clear marked text before committing final text
        client.setMarkedText(
            NSAttributedString(string: ""),
            selectionRange: NSRange(location: 0, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: NSNotFound)
        )
        // Commit the final text
        client.insertText(
            finalText,
            replacementRange: NSRange(location: NSNotFound, length: NSNotFound)
        )
        isDictating = false
        currentMarkedText = ""
        NSLog("[FluidVoiceIM] Dictation stopped — committed final text (\(finalText.count) chars)")
    }

    func dictationDidCancel() {
        cancelWatchdog()
        guard isDictating else { return }
        let client = self.client() as? IMKTextInput
        // Clear marked text without committing
        client?.setMarkedText(
            NSAttributedString(string: ""),
            selectionRange: NSRange(location: 0, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: NSNotFound)
        )
        isDictating = false
        currentMarkedText = ""
        NSLog("[FluidVoiceIM] Dictation cancelled — cleared marked text")
    }

    // MARK: - Watchdog (IM-06: main app crash recovery)

    private func startWatchdog() {
        cancelWatchdog()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 10, repeating: 10)
        timer.setEventHandler { [weak self] in
            guard let self, self.isDictating else { return }
            // Check plist timestamp staleness
            let now = Date().timeIntervalSinceReferenceDate
            if let state = NSDictionary(contentsOfFile: FluidVoiceIMIPC.plistPath),
               let ts = state[FluidVoiceIMIPC.keyTimestamp] as? TimeInterval,
               now - ts < self.watchdogStaleThreshold {
                return // plist is fresh — main app is alive
            }
            // Stale or missing — main app likely crashed. Commit and reset.
            NSLog("[FluidVoiceIM] Watchdog: plist stale (>30s) — committing marked text")
            if !self.currentMarkedText.isEmpty, let client = self.client() as? IMKTextInput {
                client.setMarkedText(
                    NSAttributedString(string: ""),
                    selectionRange: NSRange(location: 0, length: 0),
                    replacementRange: NSRange(location: NSNotFound, length: NSNotFound)
                )
                client.insertText(
                    self.currentMarkedText,
                    replacementRange: NSRange(location: NSNotFound, length: NSNotFound)
                )
            }
            self.currentMarkedText = ""
            self.isDictating = false
            self.cancelWatchdog()
        }
        timer.resume()
        watchdogTimer = timer
    }

    private func cancelWatchdog() {
        watchdogTimer?.cancel()
        watchdogTimer = nil
    }

    // MARK: - Private helpers

    private func cancelDictation(client: IMKTextInput?) {
        // Clear marked text
        client?.setMarkedText(
            NSAttributedString(string: ""),
            selectionRange: NSRange(location: 0, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: NSNotFound)
        )
        currentMarkedText = ""
        isDictating = false
        // Post cancel request to main app (distinct from Main→IM dictationCancelled)
        DistributedNotificationCenter.default().postNotificationName(
            FluidVoiceIMIPC.cancelRequested,
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
        NSLog("[FluidVoiceIM] User pressed Escape — cancel requested")
    }

    private func styledMarkedText(_ text: String) -> NSAttributedString {
        let attrs: [NSAttributedString.Key: Any] = [
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .underlineColor: NSColor.tertiaryLabelColor,
        ]
        return NSAttributedString(string: text, attributes: attrs)
    }
}
