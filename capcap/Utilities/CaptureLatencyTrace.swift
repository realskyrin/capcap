import Foundation
import OSLog

/// Preserves the screenshot trigger API used across asynchronous capture paths.
struct CaptureTriggerContext: @unchecked Sendable {
    enum Source: String, Sendable {
        case keyboardShortcut = "keyboard-shortcut"
        case doubleCommand = "double-command"
        case menu
        case countdown
        case programmatic
    }

    let trace: CaptureLatencyTrace

    init(
        source: Source,
        eventUptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        self.trace = CaptureLatencyTrace(
            sessionID: UUID(),
            source: source,
            eventUptime: eventUptime
        )
    }

    func mark(_ stage: CaptureLatencyTrace.Stage) {
        trace.mark(stage)
    }

    func finish(_ outcome: CaptureLatencyTrace.Outcome) {
        trace.finish(outcome)
    }
}

/// 系统日志用同一会话号串起快捷键、首帧、选取与输出，只记录阶段和单调时钟耗时。
final class CaptureLatencyTrace: Sendable {
    enum Stage: String, Sendable {
        case carbonEventReceived = "carbon-event-received"
        case doubleCommandDetected = "double-command-detected"
        case mainRunLoopCallback = "main-run-loop-callback"
        case handleTrigger = "handle-trigger"
        case startCapture = "start-capture"
        case overlayInitialized = "overlay-initialized"
        case activateRequested = "activate-requested"
        case backgroundPreparationStarted = "background-preparation-started"
        case windowEnumerationReady = "window-enumeration-ready"
        case windowEnumerationApplied = "window-enumeration-applied"
        case snapshotCaptureStarted = "snapshot-capture-started"
        case snapshotResultReady = "snapshot-result-ready"
        case snapshotResultApplied = "snapshot-result-applied"
        case overlayOrderedFront = "overlay-ordered-front"
        case firstDrawCompleted = "first-draw-completed"
        case firstFrame = "first-frame"
        case firstWindowHighlightDrawn = "first-window-highlight-drawn"
        case selectionStarted = "selection-started"
        case regionSelected = "region-selected"
        case windowSelected = "window-selected"
        case editorReady = "editor-ready"
        case clipboardWritten = "clipboard-written"
    }

    enum Outcome: String, Sendable {
        case presented
        case cancelled
        case superseded
        case failed
        case ignored
        case rerouted
    }

    private static let log = Logger(subsystem: "cn.skyrin.capcap", category: "CaptureLatency")
    private let sessionID: UUID
    private let source: CaptureTriggerContext.Source
    private let eventUptime: TimeInterval
    private var elapsedMS: Int { Int((ProcessInfo.processInfo.systemUptime - eventUptime) * 1_000) }

    init(sessionID: UUID, source: CaptureTriggerContext.Source, eventUptime: TimeInterval) {
        self.sessionID = sessionID
        self.source = source
        self.eventUptime = eventUptime
    }

    func mark(_ stage: Stage) {
        switch stage {
        case .startCapture, .windowEnumerationReady, .firstFrame, .firstWindowHighlightDrawn, .selectionStarted,
             .windowSelected, .regionSelected, .editorReady, .clipboardWritten:
            Self.log.notice("session=\(self.sessionID, privacy: .public) stage=\(stage.rawValue, privacy: .public) elapsedMs=\(self.elapsedMS)")
        default:
            Self.log.debug("session=\(self.sessionID, privacy: .public) stage=\(stage.rawValue, privacy: .public) elapsedMs=\(self.elapsedMS)")
        }
    }

    func finish(_ outcome: Outcome) {
        Self.log.notice("session=\(self.sessionID, privacy: .public) source=\(self.source.rawValue, privacy: .public) outcome=\(outcome.rawValue, privacy: .public) elapsedMs=\(self.elapsedMS)")
    }

    func snapshotFailed(displayID: UInt32, error: Error) {
        let error = error as NSError
        Self.log.error("session=\(self.sessionID, privacy: .public) display=\(displayID) error=\(error.domain, privacy: .public)/\(error.code) elapsedMs=\(self.elapsedMS)")
    }
}
