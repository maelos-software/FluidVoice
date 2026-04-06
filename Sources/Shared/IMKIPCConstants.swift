import Foundation

/// Shared constants for IPC between FluidVoice.app and FluidVoiceIM.app.
/// This file must be included in BOTH targets.
enum FluidVoiceIMIPC {

    // MARK: - Shared state file

    static let plistPath: String = {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let dir = "\(home)/Library/Application Support/FluidVoice"
        try? FileManager.default.createDirectory(
            atPath: dir,
            withIntermediateDirectories: true,
            attributes: nil
        )
        return "\(dir)/im-state.plist"
    }()

    // MARK: - Notifications: Main App → IM

    static let dictationStarted = Notification.Name("com.fluidvoice.im.dictationStarted")
    static let transcriptionUpdated = Notification.Name("com.fluidvoice.im.transcriptionUpdated")
    static let segmentCommit = Notification.Name("com.fluidvoice.im.segmentCommit")
    static let dictationStopped = Notification.Name("com.fluidvoice.im.dictationStopped")
    static let dictationCancelled = Notification.Name("com.fluidvoice.im.dictationCancelled")

    // MARK: - Notifications: IM → Main App

    static let imReady = Notification.Name("com.fluidvoice.im.ready")
    static let clientDeactivated = Notification.Name("com.fluidvoice.im.clientDeactivated")
    static let cancelRequested = Notification.Name("com.fluidvoice.im.cancelRequested")
    static let secureFieldDetected = Notification.Name("com.fluidvoice.im.secureFieldDetected")
    static let secureFieldCleared = Notification.Name("com.fluidvoice.im.secureFieldCleared")

    // MARK: - Plist keys

    static let keyPartialText = "partialText"
    static let keyCommitText = "commitText"
    static let keyFinalText = "finalText"
    static let keyIsDictating = "isDictating"
    static let keyTimestamp = "timestamp"

    // MARK: - Input source identification

    /// Input source ID for TIS lookup (more reliable than bundle ID for IM detection).
    static let imInputSourceID = "com.fluidvoice.inputmethod"

    /// Bundle identifier for the input method app.
    static let imBundleID = "com.fluidvoice.inputmethod"
}
