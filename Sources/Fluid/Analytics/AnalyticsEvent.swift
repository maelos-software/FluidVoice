import Foundation

/// Typed analytics events to avoid typos and enforce a low-cardinality schema.
enum AnalyticsEvent: String {
    // App lifecycle
    case appFirstOpen = "app_first_open"
    case appOpen = "app_open"

    // Consent
    case analyticsConsentChanged = "analytics_consent_changed"

    // Dictation
    case transcriptionCompleted = "transcription_completed"
    case transcriptionChunkProcessed = "transcription_chunk_processed"
    case dictationPostProcessingCompleted = "dictation_post_processing_completed"
    case outputDelivered = "output_delivered"
    case postTranscriptionEdit = "post_transcription_edit"

    // Command mode
    case commandModeRunCompleted = "command_mode_run_completed"

    // Write/Rewrite
    case rewriteRunCompleted = "rewrite_run_completed"

    // Streaming dictation
    case streamingDictationStarted = "streaming_dictation_started"
    case streamingDictationCompleted = "streaming_dictation_completed"
    case streamingSentenceEnhanced = "streaming_sentence_enhanced"
    case streamingDictationFallback = "streaming_dictation_fallback"

    // Meeting transcription
    case meetingTranscriptionCompleted = "meeting_transcription_completed"

    // Prompts
    case customPromptUsed = "custom_prompt_used"

    // Errors
    case errorOccurred = "error_occurred"
}

enum AnalyticsMode: String {
    case dictation
    case command
    case rewrite
    case meeting
}

enum AnalyticsOutputMethod: String {
    case typed
    case clipboard
    case historyOnly = "history_only"
}

enum AnalyticsStreamingCapability: String {
    case axSelectReplace = "ax_select_replace"
    case axValueRewrite = "ax_value_rewrite"
    case cgEventOnly = "cg_event_only"

    init(from capability: TypingService.StreamingCapability) {
        switch capability {
        case .axSelectAndReplace: self = .axSelectReplace
        case .axValueRewrite: self = .axValueRewrite
        case .cgEventOnly: self = .cgEventOnly
        }
    }
}

enum AnalyticsErrorDomain: String {
    case asr
    case llm
    case typing
    case hotkey
    case update
    case other
}
