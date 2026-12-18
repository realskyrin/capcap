import AppKit
import QuartzCore

typealias WindowSnapshotLoader = @Sendable (WindowDetector.Inventory) -> Result<[DetectedWindow], WindowDetectionError>
typealias WindowImageLoader = @Sendable (CGWindowID, NSSize) async throws -> NSImage?

struct CaptureResult {
    let rect: CGRect       // In CG coordinates (top-left origin) for capture
    let screen: NSScreen   // The screen where selection was made
    let screenRect: NSRect // In AppKit coordinates for editor positioning
}

class OverlayWindowController {
    /// Where a preset image came from — drives the source-specific edit hint.
    enum PresetSource {
        case finder
        case clipboard
        case pin
        case merge
        case fullScreen
    }

    enum PostCaptureAction {
        case edit
        case quickPin
        case textRecognition
        case copyImageText
        case screenshotTranslation
        case record

        var cursorChipText: String {
            switch self {
            case .record:
                return L10n.dragToRecord
            case .edit:
                return L10n.dragToScreenshot
            case .quickPin:
                return L10n.dragToQuickPin
            case .textRecognition:
                return L10n.dragToTextRecognition
            case .copyImageText:
                return L10n.dragToCopyImageText
            case .screenshotTranslation:
                return L10n.dragToScreenshotTranslation
            }
        }
    }

    struct SuspendedEditDraft {
        let captureRect: CGRect
        let screenDisplayID: CGDirectDisplayID?
        let screenFrame: NSRect
        let selectionRect: NSRect
        let selectionViewRect: NSRect
        let selectionSizeLabelOverride: String?
        let selectionLocked: Bool
        let selectionInteractionEnabled: Bool
        let selectionAdjustmentBounds: NSRect?
        let preSnapshot: CGImage?
        let overrideBaseImage: NSImage?
        let windowBaseImage: NSImage?
        let isWindowCapture: Bool
        let editorState: EditWindowController.RestorableState
        let keepsEditorAcrossSpaces: Bool
    }

    private var windows: [NSWindow] = []
    private var preparedOverlayPanels: [CGDirectDisplayID: OverlayPanel] = [:]
    private var chipWindow: CursorChipWindow?
    private var magnifierLensPanel: MagnifierLensPanelWindow?
    private var magnifierLensPanelFormat: MagnifierLensPanelWindow.Format = .hex
    private var mouseMovedLocalMonitor: Any?
    private var mouseMovedGlobalMonitor: Any?
    private var magnifierLensPanelKeyDownGlobalMonitor: Any?
    private var magnifierLensPanelActive: Bool { magnifierLensPanel != nil }
    private var screenFramesByDisplayID: [CGDirectDisplayID: NSRect] = [:]
    private var escLocalMonitor: Any?
    private var escGlobalMonitor: Any?
    private var leftMouseLocalMonitor: Any?
    private var rightMouseLocalMonitor: Any?
    private var rightMouseGlobalMonitor: Any?
    private var editController: EditWindowController?
    private var activeSelectionView: SelectionView?
    private var activeScreen: NSScreen?
    private var historyEntries: [HistoryEntry] = []
    private var historyEntryIndex: Int?
    private var historyEditorDrafts: [URL: EditWindowController.RestorableState] = [:]
    private var activeEditorContext: ActiveEditorContext?
    private var currentEditHistoryDraft: CurrentEditHistoryDraft?
    private let windowDetector = WindowDetector()
    private let windowSnapshotLoader: WindowSnapshotLoader
    private let readWindowInventory: ([ScreenSnapshotTarget], CGPoint) -> WindowDetector.Inventory?
    private let windowImageLoader: WindowImageLoader
    private let snapshotProvider: ScreenSnapshotProviding
    private let focusSensitiveDisplaysProvider: (([ScreenSnapshotTarget]) -> Set<CGDirectDisplayID>)?
    private var inventory: WindowDetector.Inventory?
    private var windowInventoryAfterMenus: WindowDetector.Inventory?
    private var processEnumeration: OperationQueue?
    private var pendingBackgroundWindowIDs = Set<CGWindowID>()
    private var processesFinished: Bool {
        focusSensitiveProcessIDs.isEmpty && pendingBackgroundWindowIDs.isEmpty
    }
    private var loadingWindowIDs = Set<CGWindowID>()
    private var pendingProcessResults: [(group: WindowDetector.Inventory, targets: [DetectedWindow])] = []
    private var focusSensitiveProcessIDs = Set<pid_t>()
    private var deferredWindowInventory: WindowDetector.Inventory?
    private var backgroundWindowOperations: OperationQueue?
    private var unstableWindowIDs = Set<CGWindowID>()
    private var unstablePopupIDs = Set<CGWindowID>()
    private var changesDuringFreeze = Set<CGWindowID>()
    private var pendingPopupValidation: (targets: [DetectedWindow], ids: Set<CGWindowID>)?
    private let eventTrackingStateProvider: () -> Bool
    private let eventTrackingDismissal: () -> Void
    private let colorSamplerActiveProvider: () -> Bool
    private let modalWindowProvider: () -> NSWindow?
    private let modalWindowDismissal: (NSWindow) -> Void
    private let triggerContext: CaptureTriggerContext?
    private let onFirstFramePresented: (() -> Void)?
    private var screenSnapshots: [CGDirectDisplayID: CGImage] = [:]
    private var selectionViewsByDisplayID: [CGDirectDisplayID: SelectionView] = [:]
    private var expectedSnapshotDisplayIDs = Set<CGDirectDisplayID>()
    private var failedSnapshotDisplayIDs = Set<CGDirectDisplayID>()
    private var snapshotCancellation: ScreenSnapshotCancellation?
    private var snapshotDeadline: DispatchWorkItem?
    private var snapshotTimeout: TimeInterval = 8
    private var windowCaptureTimeout: TimeInterval = 2
    private var windowCaptureTask: Task<Void, Never>?
    private var pendingWindowCapture: PendingWindowCapture?
    private var prefetchedWindow: DetectedWindow?
    private var windowPrefetchTask: Task<NSImage?, Never>?
    private var snapshotCaptureFinished = false
    private var pendingFocusSensitiveForegroundClaim = false
    private var pendingFocusSensitiveSnapshotDisplayIDs = Set<CGDirectDisplayID>()
    private var pendingFocusSensitiveWindowEnumeration: Bool {
        pendingFocusSensitiveForegroundClaim && windowDetector.isPreparingInitialSnapshot
            && (processEnumeration == nil || !focusSensitiveProcessIDs.isEmpty)
    }
    private var overlayLevel: NSWindow.Level {
        if pendingFocusSensitiveWindowEnumeration, let inventory { return inventory.overlayLevelWhileDetecting }
        return windowDetector.overlayWindowLevel
    }
    private var windowEnumerationDeadline: DispatchWorkItem?
    private var pendingSelection: PendingSelection?
    private var confirmWhenEditorReady = false
    private let onComplete: (NSImage?) -> Void
    private let onRequestFocusReturn: (() -> Void)?
    private let onRecordingSelection: ((NSRect, NSScreen) -> Void)?
    private let onSuspend: ((SuspendedEditDraft) -> Void)?
    private let postCaptureAction: PostCaptureAction

    /// Image-edit mode: when set, `activate()` skips the user's drag-to-select
    /// step and immediately opens the editor on the supplied image, sized to
    /// fit the screen with margins.
    private let presetImage: NSImage?
    /// In image-edit mode, where `presetImage` came from. nil otherwise.
    private let presetSource: PresetSource?
    private let suspendedDraft: SuspendedEditDraft?
    private let keepsEditorAcrossSpaces: Bool
    private var presentationScheduled = false
    /// Bumped whenever a presentation starts or ends so stale asynchronous
    /// snapshot/window-list callbacks cannot mutate a newer overlay session.
    private var presentationGeneration = 0
    private var sessionEnded = false
    private var deferredPresentationBlocker: PresentationBlocker?
    private var firstFrameReported = false
    private var firstWindowHighlightReported = false
    private var firstFrameTargetDisplayID: CGDirectDisplayID?

    private enum PresentationBlocker {
        case eventTracking
        case applicationModal(NSWindow)
    }

    private struct ActiveEditorContext {
        let captureRect: CGRect
        let screen: NSScreen
        let selectionRect: NSRect
        let selectionViewRect: NSRect
        weak var hostSelectionView: SelectionView?
        let selectionViewState: SelectionViewState
        let preSnapshot: CGImage?
        let overrideBaseImage: NSImage?
        let windowBaseImage: NSImage?
        let isWindowCapture: Bool
    }

    private struct CurrentEditHistoryDraft {
        let captureRect: CGRect
        let screen: NSScreen
        let selectionRect: NSRect
        let selectionViewRect: NSRect
        weak var hostSelectionView: SelectionView?
        let selectionViewState: SelectionViewState
        let preSnapshot: CGImage?
        let overrideBaseImage: NSImage?
        let windowBaseImage: NSImage?
        let isWindowCapture: Bool
        var editorState: EditWindowController.RestorableState?
    }

    private struct SelectionViewState {
        let selectionSizeLabelOverride: String?
        let selectionLocked: Bool
        let selectionInteractionEnabled: Bool
        let selectionAdjustmentBounds: NSRect?

        init(selectionView: SelectionView) {
            selectionSizeLabelOverride = selectionView.selectionSizeLabelOverride
            selectionLocked = selectionView.selectionLocked
            selectionInteractionEnabled = selectionView.selectionInteractionEnabled
            selectionAdjustmentBounds = selectionView.selectionAdjustmentBounds
        }

        init(
            selectionSizeLabelOverride: String?,
            selectionLocked: Bool,
            selectionInteractionEnabled: Bool,
            selectionAdjustmentBounds: NSRect? = nil
        ) {
            self.selectionSizeLabelOverride = selectionSizeLabelOverride
            self.selectionLocked = selectionLocked
            self.selectionInteractionEnabled = selectionInteractionEnabled
            self.selectionAdjustmentBounds = selectionAdjustmentBounds
        }

        func apply(to selectionView: SelectionView) {
            selectionView.selectionSizeLabelOverride = selectionSizeLabelOverride
            selectionView.selectionLocked = selectionLocked
            selectionView.selectionInteractionEnabled = selectionInteractionEnabled
            selectionView.selectionAdjustmentBounds = selectionAdjustmentBounds
        }
    }

    private struct PendingSelection {
        let rect: NSRect
        let screenRect: NSRect
        let captureRect: CGRect
        let screen: NSScreen
        let selectionView: SelectionView
        let displayID: CGDirectDisplayID
        let isWindowSelection: Bool
        let windowID: CGWindowID?
        let target: DetectedWindow?
    }

    private struct PendingWindowCapture {
        let id: UUID
        let generation: Int
        let request: PendingSelection
        let preSnapshot: CGImage?
    }

    /// 松手后的选区可能还在等窗口边界或像素；这时再按复制键，等同一次确认。
    func confirmFromKeyboard() {
        if let editController {
            editController.confirmFromKeyboard()
        } else if postCaptureAction == .edit, !sessionEnded,
                  pendingSelection != nil || pendingWindowCapture != nil || activeSelectionViews.contains(where: \.hasReleasedWindowClick) {
            confirmWhenEditorReady = true
        }
    }

    @discardableResult
    func pinFromKeyboard() -> Bool {
        editController?.pinFromKeyboard() ?? false
    }

    static func prewarmPresentationSurfaces() {
        OverlayPanelPool.shared.prewarm(screens: NSScreen.screens)
    }

    static func invalidateAndPrewarmPresentationSurfaces() {
        OverlayPanelPool.shared.invalidateAndPrewarm(screens: NSScreen.screens)
    }

    func screenParametersDidChange() {
        guard presentationScheduled,
              !sessionEnded,
              editController == nil else { return }
        cancel()
    }

    init(
        postCaptureAction: PostCaptureAction = .edit,
        triggerContext: CaptureTriggerContext = CaptureTriggerContext(source: .programmatic),
        snapshotProvider: ScreenSnapshotProviding = ScreenSnapshotProvider.shared,
        windowSnapshotLoader: @escaping WindowSnapshotLoader = { WindowDetector.snapshot($0) },
        readWindowInventory: @escaping ([ScreenSnapshotTarget], CGPoint) -> WindowDetector.Inventory? = WindowDetector.Inventory.read,
        windowImageLoader: WindowImageLoader? = nil,
        snapshotTimeout: TimeInterval = 8,
        windowCaptureTimeout: TimeInterval = 2,
        focusSensitiveDisplaysProvider: (([ScreenSnapshotTarget]) -> Set<CGDirectDisplayID>)? = nil,
        eventTrackingStateProvider: @escaping () -> Bool = {
            OverlayWindowController.isRunningEventTrackingMode
        },
        eventTrackingDismissal: @escaping () -> Void = {
            OverlayWindowController.dismissActiveEventTrackingSurface()
        },
        colorSamplerActiveProvider: @escaping () -> Bool = {
            ColorPickerRunner.shared.isActive
        },
        modalWindowProvider: @escaping () -> NSWindow? = {
            OverlayWindowController.currentApplicationModalWindow()
        },
        modalWindowDismissal: @escaping (NSWindow) -> Void = { window in
            OverlayWindowController.abortApplicationModalSession(for: window)
        },
        onFirstFramePresented: (() -> Void)? = nil,
        onRecordingSelection: ((NSRect, NSScreen) -> Void)? = nil,
        onRequestFocusReturn: (() -> Void)? = nil,
        onSuspend: ((SuspendedEditDraft) -> Void)? = nil,
        onComplete: @escaping (NSImage?) -> Void
    ) {
        self.presetImage = nil
        self.presetSource = nil
        self.suspendedDraft = nil
        self.keepsEditorAcrossSpaces = false
        self.postCaptureAction = postCaptureAction
        self.triggerContext = triggerContext
        self.snapshotProvider = snapshotProvider
        self.windowSnapshotLoader = windowSnapshotLoader
        self.readWindowInventory = readWindowInventory
        self.windowImageLoader = windowImageLoader ?? WindowCaptureSource.makeLoader()
        self.snapshotTimeout = snapshotTimeout
        self.windowCaptureTimeout = windowCaptureTimeout
        self.focusSensitiveDisplaysProvider = focusSensitiveDisplaysProvider
        self.eventTrackingStateProvider = eventTrackingStateProvider
        self.eventTrackingDismissal = eventTrackingDismissal
        self.colorSamplerActiveProvider = colorSamplerActiveProvider
        self.modalWindowProvider = modalWindowProvider
        self.modalWindowDismissal = modalWindowDismissal
        self.onFirstFramePresented = onFirstFramePresented
        self.onRecordingSelection = onRecordingSelection
        self.onRequestFocusReturn = onRequestFocusReturn
        self.onSuspend = onSuspend
        self.onComplete = onComplete
    }

    init(
        presetImage: NSImage,
        presetSource: PresetSource,
        keepsEditorAcrossSpaces: Bool = false,
        onRequestFocusReturn: (() -> Void)? = nil,
        onSuspend: ((SuspendedEditDraft) -> Void)? = nil,
        onComplete: @escaping (NSImage?) -> Void
    ) {
        self.presetImage = presetImage
        self.presetSource = presetSource
        self.suspendedDraft = nil
        self.keepsEditorAcrossSpaces = keepsEditorAcrossSpaces
        self.postCaptureAction = .edit
        self.triggerContext = nil
        self.snapshotProvider = ScreenSnapshotProvider.shared
        self.focusSensitiveDisplaysProvider = nil
        self.windowSnapshotLoader = { WindowDetector.snapshot($0) }
        self.readWindowInventory = WindowDetector.Inventory.read
        self.windowImageLoader = { windowID, pointSize in
            try await ScreenCapturer.captureWindowAsync(
                windowID: windowID,
                pointSize: pointSize
            )
        }
        self.eventTrackingStateProvider = {
            OverlayWindowController.isRunningEventTrackingMode
        }
        self.eventTrackingDismissal = {
            OverlayWindowController.dismissActiveEventTrackingSurface()
        }
        self.colorSamplerActiveProvider = { ColorPickerRunner.shared.isActive }
        self.modalWindowProvider = {
            OverlayWindowController.currentApplicationModalWindow()
        }
        self.modalWindowDismissal = { window in
            OverlayWindowController.abortApplicationModalSession(for: window)
        }
        self.onFirstFramePresented = nil
        self.onRecordingSelection = nil
        self.onRequestFocusReturn = onRequestFocusReturn
        self.onSuspend = onSuspend
        self.onComplete = onComplete
    }

    init(
        suspendedDraft: SuspendedEditDraft,
        onRecordingSelection: ((NSRect, NSScreen) -> Void)? = nil,
        onRequestFocusReturn: (() -> Void)? = nil,
        onSuspend: ((SuspendedEditDraft) -> Void)? = nil,
        onComplete: @escaping (NSImage?) -> Void
    ) {
        self.presetImage = nil
        self.presetSource = nil
        self.suspendedDraft = suspendedDraft
        self.keepsEditorAcrossSpaces = suspendedDraft.keepsEditorAcrossSpaces
        self.postCaptureAction = .edit
        self.triggerContext = nil
        self.snapshotProvider = ScreenSnapshotProvider.shared
        self.focusSensitiveDisplaysProvider = nil
        self.windowSnapshotLoader = { WindowDetector.snapshot($0) }
        self.readWindowInventory = WindowDetector.Inventory.read
        self.windowImageLoader = { windowID, pointSize in
            try await ScreenCapturer.captureWindowAsync(
                windowID: windowID,
                pointSize: pointSize
            )
        }
        self.eventTrackingStateProvider = {
            OverlayWindowController.isRunningEventTrackingMode
        }
        self.eventTrackingDismissal = {
            OverlayWindowController.dismissActiveEventTrackingSurface()
        }
        self.colorSamplerActiveProvider = { ColorPickerRunner.shared.isActive }
        self.modalWindowProvider = {
            OverlayWindowController.currentApplicationModalWindow()
        }
        self.modalWindowDismissal = { window in
            OverlayWindowController.abortApplicationModalSession(for: window)
        }
        self.onFirstFramePresented = nil
        self.onRecordingSelection = onRecordingSelection
        self.onRequestFocusReturn = onRequestFocusReturn
        self.onSuspend = onSuspend
        self.onComplete = onComplete
    }

    func activate() {
        guard !presentationScheduled else { return }
        presentationScheduled = true
        triggerContext?.mark(.activateRequested)
        ToastWindow.dismiss()
        beginOverlaySession()
    }

    var isOverlayPresented: Bool {
        !windows.isEmpty && windows.allSatisfy(\.isVisible)
    }

    var isMagnifierLensPanelPresented: Bool {
        magnifierLensPanelActive
    }

    var currentMagnifierLensPanelFormat: MagnifierLensPanelWindow.Format {
        magnifierLensPanelFormat
    }

    var isSelectionInteractive: Bool {
        windows.compactMap { $0.contentView as? SelectionView }
            .contains(where: \.selectionInteractionEnabled)
    }

    var activeSelectionViews: [SelectionView] {
        windows.compactMap { $0.contentView as? SelectionView }
    }

    var isWaitingForSnapshot: Bool { pendingSelection != nil }
    var isWaitingForWindowCapture: Bool { pendingWindowCapture != nil }
    var appliedSnapshotCount: Int { screenSnapshots.count }
    var hasActiveEditor: Bool { editController != nil }
    var isCaptureSessionEnded: Bool { sessionEnded }

    private func beginOverlaySession() {
        presentationGeneration += 1
        let generation = presentationGeneration
        sessionEnded = false
        screenSnapshots.removeAll()
        selectionViewsByDisplayID.removeAll()
        failedSnapshotDisplayIDs.removeAll()
        snapshotCaptureFinished = false
        windowEnumerationDeadline?.cancel()
        windowEnumerationDeadline = nil
        stopProcessEnumeration()
        pendingSelection = nil
        firstFrameReported = false
        firstWindowHighlightReported = false

        let targets = ScreenSnapshotTarget.current()
        if presetImage == nil, suspendedDraft == nil {
            let pointer = CGEvent(source: nil)?.location ?? .zero
            inventory = readWindowInventory(targets, pointer)
                ?? WindowDetector.Inventory(entries: [], displays: targets, pointer: pointer)
        }
        unstableWindowIDs.removeAll()
        unstablePopupIDs.removeAll()
        changesDuringFreeze.removeAll()
        pendingPopupValidation = nil
        windowDetector.clear()
        let presentationBlocker = activePresentationBlocker()
        var initialInventory = inventory
        backgroundWindowOperations?.cancelAllOperations()
        backgroundWindowOperations = nil
        deferredWindowInventory = nil
        if shouldCaptureSnapshots, presentationBlocker == nil, focusSensitiveDisplaysProvider == nil, let inventory {
            let workspace = NSWorkspace.shared
            let regularPIDs = Set(workspace.runningApplications.filter { $0.activationPolicy == .regular }.map(\.processIdentifier))
            let split = inventory.splitForPresentation(frontmostPID: workspace.frontmostApplication?.processIdentifier,
                                                       regularAppPIDs: regularPIDs)
            initialInventory = split.first
            deferredWindowInventory = split.later
        }
        pendingFocusSensitiveSnapshotDisplayIDs = shouldCaptureSnapshots
            ? (focusSensitiveDisplaysProvider?(targets) ?? initialInventory?.sensitiveDisplays ?? [])
            : []
        pendingFocusSensitiveForegroundClaim = !pendingFocusSensitiveSnapshotDisplayIDs.isEmpty
        expectedSnapshotDisplayIDs = Set(targets.map(\.displayID))
        firstFrameTargetDisplayID = Self.displayIDUnderPointer()
            ?? targets.first?.displayID
        deferredPresentationBlocker = shouldCaptureSnapshots
            ? presentationBlocker
            : nil
        if shouldCaptureSnapshots, let presentationBlocker {
            // 本应用的跟踪菜单可能开在另一块屏；无法归属时等所有屏冻结后再退出跟踪。
            switch presentationBlocker {
            case .eventTracking: pendingFocusSensitiveSnapshotDisplayIDs.formUnion(expectedSnapshotDisplayIDs)
            case .applicationModal(let modal):
                if let id = modal.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID {
                    pendingFocusSensitiveSnapshotDisplayIDs.insert(id)
                } else {
                    pendingFocusSensitiveSnapshotDisplayIDs.formUnion(expectedSnapshotDisplayIDs)
                }
            }
            pendingFocusSensitiveForegroundClaim = true
        }
        triggerContext?.mark(.backgroundPreparationStarted)

        if shouldCaptureSnapshots {
            for screen in NSScreen.screens {
                guard let displayID = screen.deviceDescription[
                    NSDeviceDescriptionKey("NSScreenNumber")
                ] as? CGDirectDisplayID else { continue }
                if preparedOverlayPanels[displayID] == nil { preparedOverlayPanels[displayID] = OverlayPanelPool.shared.lease(for: screen) }
            }
        }
        // 只有菜单层按全桌面位置读取辅助功能边界。先保住这些宿主，再后台识别其余窗口。
        if deferredPresentationBlocker == nil, pendingFocusSensitiveForegroundClaim, let split = initialInventory?.splitMenuOwners() {
            windowInventoryAfterMenus = split.remaining
            initialInventory = split.menus
        }
        startWindowEnumeration(in: initialInventory, generation: generation)
        startSnapshotCapture(targets: targets, generation: generation)
        if let presentationBlocker {
            if !shouldCaptureSnapshots {
                dismissPresentationBlockerIfActive(presentationBlocker)
                scheduleOverlayPresentation(generation: generation)
            }
        } else {
            presentOverlay(generation: generation)
        }
    }

    private func startSnapshotCapture(
        targets: [ScreenSnapshotTarget],
        generation: Int
    ) {
        guard shouldCaptureSnapshots,
              generation == presentationGeneration,
              !sessionEnded else { return }
        triggerContext?.mark(.snapshotCaptureStarted)
        let context = triggerContext
        let deadline = DispatchWorkItem { [weak self] in
            guard let self, self.presentationGeneration == generation,
                  !self.sessionEnded, !self.snapshotCaptureFinished else { return }
            self.snapshotCancellation?()
            self.snapshotCancellation = nil
            self.handleSnapshotEvent(.finished, generation: generation)
        }
        snapshotDeadline = deadline
        DispatchQueue.main.asyncAfter(deadline: .now() + snapshotTimeout, execute: deadline)
        let excludedWindowIDs = Set((windows + Array(preparedOverlayPanels.values)).compactMap { window in
            window.windowNumber > 0 ? CGWindowID(window.windowNumber) : nil
        })
        snapshotCancellation = snapshotProvider.capture(targets: targets, excludingWindowIDs: excludedWindowIDs) { [weak self] event in
            context?.mark(.snapshotResultReady)
            MainRunLoopScheduler.perform {
                self?.handleSnapshotEvent(event, generation: generation)
            }
        }
    }

    private var shouldCaptureSnapshots: Bool {
        guard presetImage == nil, suspendedDraft == nil else { return false }
        if case .record = postCaptureAction { return false }
        return true
    }

    private func startWindowEnumeration(in inventory: WindowDetector.Inventory?, generation: Int, confirmedMenus: [DetectedWindow] = []) {
        guard presetImage == nil,
              suspendedDraft == nil,
              let inventory else { return }

        if inventory.entries.isEmpty, let deferred = deferredWindowInventory,
           inventory.displays.count <= 1 || deferred.entries.count <= 1 {
            applyWindowEnumeration(confirmedMenus, generation: generation)
            return
        }
        let snapshotLoader = windowSnapshotLoader
        let context = triggerContext
        windowDetector.isPreparingInitialSnapshot = true
        if windowEnumerationDeadline == nil {
            let deadline = DispatchWorkItem { [weak self] in
                guard let self, self.presentationGeneration == generation,
                      !self.sessionEnded, self.windowDetector.isPreparingInitialSnapshot else { return }
                self.windowInventoryAfterMenus = nil
                self.pendingPopupValidation = nil
                // 只有尚未返回的独立后台文档可以回退到原外框。已发现的弹窗和未知前景外壳仍须防止误穿。
                let fallback = self.pendingBackgroundWindowIDs.intersection(self.loadingWindowIDs)
                if !fallback.isEmpty, let session = self.inventory {
                    self.windowDetector.resolve(session.entries.filter { fallback.contains($0.id) }, keeping: self.isStable)
                }
                self.stopProcessEnumeration()
                self.applyWindowEnumeration(self.windowDetector.refinedWindows, generation: generation)
            }
            windowEnumerationDeadline = deadline
            DispatchQueue.main.asyncAfter(deadline: .now() + snapshotTimeout, execute: deadline)
        }
        // 原生菜单仍须在选区前置前读取。其余应用可独立返回，保留原有模态窗口和录屏的准备顺序。
        if windowInventoryAfterMenus == nil, deferredPresentationBlocker == nil,
           shouldCaptureSnapshots, focusSensitiveDisplaysProvider == nil, let session = self.inventory {
            let batch = session.progressiveInventory(first: inventory, deferred: deferredWindowInventory)
            let groups = batch.prioritizedProcesses()
            if groups.count > 1 {
                let pending = inventory.entries + (deferredWindowInventory?.entries ?? [])
                // 提前查询的后台文档不参与抢焦点的等待，每个进程只有一个独立窗口。
                focusSensitiveProcessIDs = Set(inventory.entries.map(\.pid))
                if batch.entries.count > inventory.entries.count {
                    pendingBackgroundWindowIDs = Set(deferredWindowInventory?.entries.map(\.id) ?? [])
                    deferredWindowInventory = nil
                }
                windowDetector.beginProgressiveSnapshot(in: session, pending: pending, confirmed: confirmedMenus)
                loadingWindowIDs = Set(batch.entries.map(\.id))
                processEnumeration = WindowDetector.enumerateProcesses(groups, using: snapshotLoader, onLoaded: {
                    context?.mark(.windowEnumerationReady)
                }) { [weak self] group, result in
                    MainRunLoopScheduler.perform {
                        guard let self, generation == self.presentationGeneration, !self.sessionEnded,
                              self.processEnumeration != nil else { return }
                        self.loadingWindowIDs.subtract(group.entries.map(\.id))
                        if case .success(let targets) = result {
                            self.windowDetector.stage(group.entries, with: targets, in: session)
                            self.pendingProcessResults.append((group, targets))
                        } else if let entry = group.entries.first, self.pendingBackgroundWindowIDs.contains(entry.id) {
                            self.pendingProcessResults.append((group, [entry.target]))
                        } else {
                            // 读取失败并不表示前窗透明，保留原外框参与遮挡。
                            self.finishProcess(group)
                        }
                        self.publishReadyProcesses(generation: generation)
                    }
                }
                return
            }
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = snapshotLoader(inventory)
            context?.mark(.windowEnumerationReady)
            MainRunLoopScheduler.perform {
                guard let self, let sessionInventory = self.inventory,
                      generation == self.presentationGeneration,
                      !self.sessionEnded, self.windowDetector.isPreparingInitialSnapshot else { return }
                self.triggerContext?.mark(.windowEnumerationApplied)
                switch result {
                case .success(let windows):
                    let batch = windows.filter { !self.unstableWindowIDs.contains($0.windowID) }
                    let popupIDs = Set(batch.filter(\.isTransientCard).map(\.windowID))
                    let stable = confirmedMenus.isEmpty ? batch : sessionInventory.orderedTargets(confirmedMenus + batch)
                    if self.focusSensitiveDisplaysProvider == nil, self.pendingFocusSensitiveWindowEnumeration, !popupIDs.isEmpty {
                        self.pendingPopupValidation = (stable, popupIDs)
                        self.validatePopupsWhenFrozen(generation: generation)
                        return
                    }
                    self.applyWindowEnumeration(stable, generation: generation)
                case .failure:
                    self.applyWindowEnumeration(confirmedMenus, generation: generation)
                }
            }
        }
    }

    private func stopProcessEnumeration() {
        processEnumeration?.cancelAllOperations()
        processEnumeration = nil
        pendingBackgroundWindowIDs.removeAll()
        focusSensitiveProcessIDs.removeAll()
        loadingWindowIDs.removeAll()
        pendingProcessResults.removeAll()
    }

    private func finishProcess(_ group: WindowDetector.Inventory) {
        guard let entry = group.entries.first else { return }
        focusSensitiveProcessIDs.remove(entry.pid)
        pendingBackgroundWindowIDs.remove(entry.id)
    }

    private func publishReadyProcesses(generation: Int) {
        // 冻结后才能排除期间移动或消失的窗口。前方透明外壳未识别时，仅推迟被它遮挡的卡片复核。
        guard processEnumeration != nil, pendingFocusSensitiveSnapshotDisplayIDs.isEmpty else { return }
        let ready = pendingProcessResults
        pendingProcessResults.removeAll(keepingCapacity: true)
        var updated = false
        let unresolved = snapshotCaptureFinished ? [] : expectedSnapshotDisplayIDs
            .subtracting(screenSnapshots.keys).subtracting(failedSnapshotDisplayIDs)
        for (group, targets) in ready {
            // 副屏冻结可能晚于首帧。只暂存涉及该屏的结果，等核对窗口是否移动后再开放命中。
            guard unresolved.isEmpty || group.sensitiveDisplays.isDisjoint(with: unresolved) else {
                pendingProcessResults.append((group, targets))
                continue
            }
            let popupIDs = Set(targets.filter(\.isTransientCard).map(\.windowID))
            if popupIDs.isEmpty {
                windowDetector.resolve(group.entries, keeping: isStable)
                finishProcess(group)
                updated = true
            } else if let ordered = windowDetector.popupValidationOrder(for: popupIDs, loading: loadingWindowIDs) {
                validatePopups(targets, ids: popupIDs, ordered: ordered, generation: generation) { [weak self] in
                    guard let self, self.processEnumeration != nil else { return }
                    self.windowDetector.resolve(group.entries, keeping: self.isStable)
                    self.finishProcess(group)
                    self.refreshProcessResults(generation: generation)
                }
            } else {
                pendingProcessResults.append((group, targets))
            }
        }
        if updated || processesFinished {
            refreshProcessResults(generation: generation)
        } else {
            claimForegroundAfterFocusSensitiveSnapshotIfNeeded()
        }
    }

    private func refreshProcessResults(generation: Int) {
        if processesFinished {
            processEnumeration = nil
            triggerContext?.mark(.windowEnumerationApplied)
            applyWindowEnumeration(windowDetector.refinedWindows, generation: generation)
        } else {
            // 剩余窗口若只有副屏后台文档，允许选区接收键盘事件。
            activeSelectionViews.forEach { $0.refreshHoverAtCurrentMouseLocation() }
            claimForegroundAfterFocusSensitiveSnapshotIfNeeded()
        }
    }

    private func isStable(_ target: DetectedWindow) -> Bool {
        guard !unstableWindowIDs.contains(target.windowID) else { return false }
        // 内嵌弹窗可与宿主共用 ID。弹窗的像素核对成功，不代表移动后的宿主外框仍适用。
        return target.isTransientCard ? !unstablePopupIDs.contains(target.windowID) : !changesDuringFreeze.contains(target.windowID)
    }

    private func applyWindowEnumeration(_ detected: [DetectedWindow], generation: Int) {
        if let remaining = windowInventoryAfterMenus {
            windowInventoryAfterMenus = nil
            if !remaining.entries.isEmpty || deferredWindowInventory != nil, let inventory {
                let confirmed = detected.filter(isStable)
                windowDetector.apply(inventory.unobscuredMenus(in: confirmed))
                startWindowEnumeration(in: remaining, generation: generation, confirmedMenus: confirmed)
                claimForegroundAfterFocusSensitiveSnapshotIfNeeded()
                return
            }
        }
        let deferred = deferredWindowInventory
        let ordered = deferred.flatMap { later in inventory?.orderedTargets(detected + later.entries.map(\.target)) } ?? detected
        windowDetector.apply(ordered.filter(isStable), unrefinedWindowIDs: Set(deferred?.entries.map(\.id) ?? []),
                             preservingPendingIn: inventory)
        // 枚举晚于浮层前置时也必须更新 WindowServer 的真实层级。
        let level = overlayLevel
        windows.forEach { $0.level = level }
        chipWindow?.level = level + 1
        magnifierLensPanel?.level = level + 1
        activeSelectionViews.forEach { $0.refreshHoverAtCurrentMouseLocation() }
        windowEnumerationDeadline?.cancel()
        windowEnumerationDeadline = nil
        finishDeferredPresentationIfReady(generation: generation, force: snapshotCaptureFinished)
        claimForegroundAfterFocusSensitiveSnapshotIfNeeded()
        startDeferredWindowEnumerationIfPresented(generation: generation)
    }

    private func startDeferredWindowEnumerationIfPresented(generation: Int) {
        guard !windows.isEmpty, !windowDetector.unrefinedWindowIDs.isEmpty,
              let deferred = deferredWindowInventory, let inventory else { return }
        deferredWindowInventory = nil
        let first = windowDetector.refinedWindows
        // 后台应用无响应时，用冻结时的普通窗口外框完成已按下的点击，不让它无限等待。
        let deadline = DispatchWorkItem { [weak self] in
            guard let self, self.presentationGeneration == generation, !self.sessionEnded else { return }
            self.backgroundWindowOperations?.cancelAllOperations()
            self.backgroundWindowOperations = nil
            self.pendingPopupValidation = nil
            self.applyWindowEnumeration(inventory.orderedTargets(first + deferred.entries.map(\.target)), generation: generation)
        }
        windowEnumerationDeadline = deadline
        DispatchQueue.main.asyncAfter(deadline: .now() + snapshotTimeout, execute: deadline)
        backgroundWindowOperations = WindowDetector.refineBackgroundWindows(in: deferred, using: windowSnapshotLoader, onRegularWindowReady: { [weak self] id in
            MainRunLoopScheduler.perform {
                guard let self, self.presentationGeneration == generation, !self.sessionEnded,
                      self.windowDetector.confirmRegularWindow(id) else { return }
                self.activeSelectionViews.forEach { $0.resolveDeferredWindowClick() }
            }
        }) { [weak self] refined in
            let merged = inventory.orderedTargets(first + refined)
            MainRunLoopScheduler.perform {
                guard let self, self.presentationGeneration == generation, !self.sessionEnded,
                      self.windowEnumerationDeadline === deadline else { return }
                self.backgroundWindowOperations = nil
                let popupIDs = Set(refined.filter(\.isTransientCard).map(\.windowID))
                if popupIDs.isEmpty {
                    self.applyWindowEnumeration(merged, generation: generation)
                } else {
                    self.pendingPopupValidation = (merged, popupIDs)
                    self.validatePopupsWhenFrozen(generation: generation)
                }
            }
        }
    }

    private func validatePopupsWhenFrozen(generation: Int) {
        guard let (detected, ids) = pendingPopupValidation, pendingFocusSensitiveSnapshotDisplayIDs.isEmpty,
              let inventory else { return }
        let popups = detected.filter { $0.isTransientCard && ids.contains($0.windowID) }
        let screens = inventory.displays.filter { display in popups.contains { $0.frame.intersects(display.bounds) } }
        guard snapshotCaptureFinished || screens.allSatisfy({
            screenSnapshots[$0.displayID] != nil || failedSnapshotDisplayIDs.contains($0.displayID)
        }) else { return }
        pendingPopupValidation = nil
        // 校对像素也要计入尚未精细识别的前方普通窗口，避免拿遮挡物的像素判断弹窗是否消失。
        let pending = (windowInventoryAfterMenus?.entries ?? []) + (deferredWindowInventory?.entries ?? [])
        let ordered = pending.isEmpty ? detected : inventory.orderedTargets(detected + pending.map(\.target))
        validatePopups(detected, ids: ids, ordered: ordered, generation: generation) { [weak self] in
            self?.applyWindowEnumeration(detected, generation: generation)
        }
    }

    private func validatePopups(_ detected: [DetectedWindow], ids: Set<CGWindowID>, ordered: [DetectedWindow],
                                generation: Int, completion: @escaping () -> Void) {
        guard let inventory else { return }
        let loader = windowSnapshotLoader
        let snapshots = screenSnapshots
        let changedDuringFreeze = changesDuringFreeze.intersection(ids)
        let deadline = windowEnumerationDeadline
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            // 全屏外壳可能没有移动，里面的卡片和 AX 子弹窗仍会展开或关闭。冻结后再核对这些宿主。
            var changed = changedDuringFreeze
            var matched = [CGWindowID: Int]()
            let originalCounts = Dictionary(grouping: detected.filter(\.isTransientCard), by: \.windowID).mapValues(\.count)
            for (index, target) in ordered.enumerated() {
                guard ids.contains(target.windowID), let shape = target.silhouette, target.frame == shape.frame,
                      !ordered[..<index].contains(where: { $0.windowID != target.windowID && $0.frame.intersects(target.frame) }),
                      let crop = ScreenCapturer.frozenImage(for: target.frame, displays: inventory.displays, snapshots: snapshots),
                      let pixels = crop.cgImagePreservingBacking() else { continue }
                if let matches = shape.matchesFrozenPixels(pixels) {
                    if matches { matched[target.windowID, default: 0] += 1 }
                    else { changed.insert(target.windowID) }
                }
            }
            // 弹窗在冻结之后关闭或移动时，只要旧位置的所有主体都能对上冻结像素，就保留最初那一帧。
            let verified = ids.filter { matched[$0] != nil && matched[$0] == originalCounts[$0] }
            let unverified = ids.subtracting(verified)
            if !unverified.isEmpty {
                // 已逐个对上冻结像素的主体无需再读 AX 和独立窗口图。
                let pids = Set(inventory.entries.filter { unverified.contains($0.id) }.map(\.pid))
                let subset = WindowDetector.Inventory(entries: inventory.entries.filter { pids.contains($0.pid) },
                                                      displays: inventory.displays, pointer: inventory.pointer)
                let confirmed = (try? loader(subset).get()) ?? []
                changed.formUnion(WindowDetector.changedPopupIDs(from: detected, to: confirmed, checking: unverified))
            }
            let inconsistent = changed.subtracting(verified)
            MainRunLoopScheduler.perform {
                guard let self, self.presentationGeneration == generation, !self.sessionEnded,
                      self.windowEnumerationDeadline === deadline else { return }
                // 保留触发时的桌面，只剔除与冻结画面对不上的候选；其他窗口和手动选区可继续使用。
                self.unstablePopupIDs.formUnion(inconsistent)
                completion()
            }
        }
    }

    private func handleSnapshotEvent(_ event: ScreenSnapshotEvent, generation: Int) {
        guard generation == presentationGeneration, !sessionEnded,
              !snapshotCaptureFinished else { return }
        triggerContext?.mark(.snapshotResultApplied)

        switch event {
        case .image(let displayID, let image):
            reconcileWindowInventory(for: displayID)
            screenSnapshots[displayID] = image
            if let display = inventory?.displays.first(where: { $0.displayID == displayID }),
               focusSensitiveDisplaysProvider == nil {
                windowDetector.beginVisualDetection(on: display)
                // 从冻结时开始计时，最多为自绘弹窗保留 80ms。悬停和手动框选不等视觉检测。
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
                    guard let self, self.presentationGeneration == generation, !self.sessionEnded,
                          self.windowDetector.finishVisualDetection(on: displayID) else { return }
                    self.activeSelectionViews.forEach { $0.resolveDeferredWindowClick() }
                }
                let priority: DispatchQoS.QoSClass = displayID == firstFrameTargetDisplayID ? .userInitiated : .utility
                DispatchQueue.global(qos: priority).async { [weak self] in
                    let frames = FrozenPopupDetector.frames(in: image, display: display.bounds)
                    MainRunLoopScheduler.perform {
                        guard let self, self.presentationGeneration == generation, !self.sessionEnded else { return }
                        self.windowDetector.setVisualFrames(frames, displayID: displayID)
                        self.activeSelectionViews.forEach { $0.refreshHoverAtCurrentMouseLocation() }
                    }
                }
            }
            if magnifierLensPanel != nil {
                refreshMagnifierLensPanelContent()
            }
            if let selectionView = selectionViewsByDisplayID[displayID] {
                selectionView.setBackgroundSnapshot(
                    cgImage: image,
                    pointSize: selectionView.bounds.size
                )
            }
            focusSensitiveSnapshotResolved(displayID: displayID)
            resumePendingSelectionIfReady()
            finishDeferredPresentationIfReady(
                generation: generation
            )
        case .failure(let displayID, let error):
            triggerContext?.trace.snapshotFailed(displayID: displayID, error: error)
            failedSnapshotDisplayIDs.insert(displayID)
            if expectedSnapshotDisplayIDs.isSubset(of: failedSnapshotDisplayIDs) {
                finishSelectionCaptureFailure()
                return
            }
            resumePendingSelectionIfReady()
            focusSensitiveSnapshotResolved(displayID: displayID)
            finishDeferredPresentationIfReady(
                generation: generation
            )
        case .finished:
            // 采集超时也可能只发出结束事件；没有任何屏幕像素时，继续显示选区无法生成截图。
            guard !screenSnapshots.isEmpty else {
                finishSelectionCaptureFailure()
                return
            }
            snapshotDeadline?.cancel()
            snapshotDeadline = nil
            snapshotCaptureFinished = true
            pendingFocusSensitiveSnapshotDisplayIDs.removeAll()
            validatePopupsWhenFrozen(generation: generation)
            publishReadyProcesses(generation: generation)
            resumePendingSelectionIfReady()
            finishDeferredPresentationIfReady(
                generation: generation,
                force: true
            )
            claimForegroundAfterFocusSensitiveSnapshotIfNeeded()
        }
    }

    /// 冻结后窗口可能已经移动；旧外框不能盖在这次捕获的像素上。
    private func reconcileWindowInventory(for displayID: CGDirectDisplayID) {
        guard focusSensitiveDisplaysProvider == nil, let inventory,
              let display = inventory.displays.first(where: { $0.displayID == displayID }),
              let current = readWindowInventory(inventory.displays, inventory.pointer) else { return }
        let visible = Set((inventory.entries + current.entries).filter { $0.frame.intersects(display.bounds) }.map(\.id))
        var changed = inventory.changedIDs(comparedTo: current).intersection(visible)
        // 无关后台窗口在冻结时移走，只需移除它的旧外框，不应让前台截图重新准备。
        let deferredIDs = deferredWindowInventory.map { Set($0.entries.map(\.id)) } ?? windowDetector.unrefinedWindowIDs
        let deferredChanges = changed.intersection(deferredIDs)
        unstableWindowIDs.formUnion(deferredChanges)
        windowDetector.remove(windowIDs: deferredChanges, popupsOnly: false)
        changed.subtract(deferredChanges)
        if windowDetector.isPreparingInitialSnapshot {
            changesDuringFreeze.formUnion(changed)
        } else {
            unstableWindowIDs.formUnion(changed)
            windowDetector.remove(windowIDs: changed, popupsOnly: false)
        }
    }

    private func finishDeferredPresentationIfReady(
        generation: Int,
        force: Bool = false
    ) {
        guard let presentationBlocker = deferredPresentationBlocker,
              generation == presentationGeneration,
              !sessionEnded, !pendingFocusSensitiveWindowEnumeration,
              pendingFocusSensitiveSnapshotDisplayIDs.isEmpty else { return }
        // 关闭本应用的菜单也会改变窗口列表，必须与浮层一样等待枚举及目标屏幕像素。
        if !force,
           let firstFrameTargetDisplayID,
           screenSnapshots[firstFrameTargetDisplayID] == nil,
           !failedSnapshotDisplayIDs.contains(firstFrameTargetDisplayID) {
            return
        }

        deferredPresentationBlocker = nil
        dismissPresentationBlockerIfActive(presentationBlocker)
        scheduleOverlayPresentation(generation: generation)
    }

    private func activePresentationBlocker() -> PresentationBlocker? {
        if let modalWindow = modalWindowProvider() {
            return .applicationModal(modalWindow)
        }
        if eventTrackingStateProvider() {
            return .eventTracking
        }
        return nil
    }

    private func dismissPresentationBlockerIfActive(_ blocker: PresentationBlocker) {
        switch blocker {
        case .eventTracking:
            if eventTrackingStateProvider() {
                eventTrackingDismissal()
            }
        case .applicationModal(let modalWindow):
            if modalWindowProvider() === modalWindow {
                modalWindowDismissal(modalWindow)
            }
        }
    }

    private func scheduleOverlayPresentation(generation: Int) {
        MainRunLoopScheduler.performInDefaultMode { [weak self] in
            guard let self,
                  generation == self.presentationGeneration,
                  !self.sessionEnded else { return }
            self.presentOverlay(generation: generation)
        }
    }

    private static func currentApplicationModalWindow() -> NSWindow? {
        NSApp.modalWindow
    }

    private static func abortApplicationModalSession(for window: NSWindow) {
        guard NSApp.modalWindow === window else { return }
        NSApp.abortModal()
    }

    private func presentOverlay(generation: Int) {
        guard generation == presentationGeneration, !sessionEnded, windows.isEmpty,
              deferredPresentationBlocker == nil else { return }
        // 冻结像素和原生菜单外框就绪即可拖选；其余几何可以在不抢焦点的面板后面继续识别。
        guard pendingFocusSensitiveSnapshotDisplayIDs.isEmpty, windowInventoryAfterMenus == nil else { return }

        // Cache each screen's AppKit frame so the magnifier lens panel can map a
        // global mouse location onto the matching snapshot's pixel coords.
        screenFramesByDisplayID.removeAll(keepingCapacity: true)
        for screen in NSScreen.screens {
            if let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID {
                screenFramesByDisplayID[displayID] = screen.frame
            }
        }

        let isPickingOnDesktop = presetImage == nil && suspendedDraft == nil
        for screen in NSScreen.screens {
            let displayID = screen.deviceDescription[
                NSDeviceDescriptionKey("NSScreenNumber")
            ] as? CGDirectDisplayID
            let window = displayID.flatMap { preparedOverlayPanels.removeValue(forKey: $0) }
                ?? OverlayPanelPool.shared.lease(for: screen)
            let surfacePresentationToken = window.surfacePresentationToken
            window.level = overlayLevel
            window.isOpaque = false
            // 窗口服务器会让完全透明的像素穿透鼠标。首帧到达前，桌面和悬停框内部也要能开始拖选。
            window.backgroundColor = isPickingOnDesktop ? NSColor(white: 0, alpha: 0.01) : .clear
            window.ignoresMouseEvents = false
            window.becomesKeyOnlyIfNeeded = pendingFocusSensitiveWindowEnumeration
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            window.sharingType = OverlayPanelPool.overlaySharingType
            window.acceptsMouseMovedEvents = true
            window.animationBehavior = .none

            let selectionView = SelectionView(frame: NSRect(origin: .zero, size: screen.frame.size))
            selectionView.mayActivateAppForCursor = !pendingFocusSensitiveForegroundClaim
            selectionView.delegate = self
            selectionView.windowDetector = windowDetector
            selectionView.captureDisplays = inventory?.displays ?? []
            selectionView.aspectRatio = usesAspectRatioSelection ? Self.persistedSelectionAspectRatio : nil
            selectionView.onFirstDrawCompleted = { [weak self] in
                self?.recordFirstDraw(generation: generation)
            }
            selectionView.onFirstWindowHighlightDrawn = { [weak self] in
                guard let self, self.presentationGeneration == generation, !self.sessionEnded,
                      !self.firstWindowHighlightReported else { return }
                self.firstWindowHighlightReported = true
                self.triggerContext?.mark(.firstWindowHighlightDrawn)
            }
            selectionView.onFirstFramePresented = { [weak self] in
                guard OverlayPanelPool.shared.markSurfacePresented(
                    window,
                    for: screen,
                    presentationToken: surfacePresentationToken
                ) else { return }
                let displayID = screen.deviceDescription[
                    NSDeviceDescriptionKey("NSScreenNumber")
                ] as? CGDirectDisplayID
                self?.recordFirstFrame(
                    generation: generation,
                    displayID: displayID
                )
            }
            if let draft = suspendedDraft,
               screen == screenForSuspendedDraft(draft),
               let snapshot = draft.preSnapshot {
                // Restore the frozen desktop before presenting the overlay. The
                // editor exports from this same snapshot, not the live windows
                // that may have moved or scrolled while the draft was suspended.
                selectionView.setBackgroundSnapshot(cgImage: snapshot, pointSize: screen.frame.size)
            } else if let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
               let snapshot = screenSnapshots[displayID] {
                selectionView.setBackgroundSnapshot(cgImage: snapshot, pointSize: screen.frame.size)
            }
            window.contentView = selectionView
            window.initialFirstResponder = selectionView
            // 内容视图替换后再同步实际外框，确保第一次显示时就能接收这一屏的鼠标事件。
            window.setFrame(screen.frame, display: false)

            if let displayID = screen.deviceDescription[
                NSDeviceDescriptionKey("NSScreenNumber")
            ] as? CGDirectDisplayID {
                selectionViewsByDisplayID[displayID] = selectionView
            }

            windows.append(window)
        }

        // Show all overlay windows in one batch with animations disabled.
        triggerContext?.mark(.overlayInitialized)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for window in windows {
            window.orderFrontRegardless()
        }
        CATransaction.commit()
        // 弹窗枚举可能早于选区视图创建，首帧就初始化悬停，不要求鼠标再移动一次。
        activeSelectionViews.forEach { $0.refreshHoverAtCurrentMouseLocation() }
        triggerContext?.mark(.overlayOrderedFront)

        if shouldShowMagnifierLensPanel {
            // Lens replaces the drag-to-screenshot hint while the overlay is
            // sitting in the idle state. Chip stays nil so its text doesn't
            // double up with the lens.
            setupMagnifierLensPanel()
        } else {
            chipWindow = CursorChipWindow(text: currentCursorChipText)
            chipWindow?.level = overlayLevel + 1
            chipWindow?.show()
        }

        escLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
            if self?.editController?.handleScrollCaptureKeyEvent(event) == true { return nil }
            if event.type == .keyUp {
                return self?.editController?.handleSelectionMoveKey(event) == true ? nil : event
            }
            guard event.type == .keyDown else { return event }
            if self?.editController?.handleWindowCaptureWaitKeyDown(event) == true { return nil }
            if self?.editController?.isTextEditing == true {
                return event
            }
            if self?.toggleMagnifierLensPanelFormatFromKeyboard(for: event) == true {
                return nil
            }
            if self?.handleMagnifierLensPanelCopyShortcut(for: event, allowsPlainC: true) == true {
                return nil
            }
            if self?.editController?.confirmCropFromKeyboard(for: event) == true {
                return nil
            }
            if self?.editController?.undoFromKeyboard(for: event) == true {
                return nil
            }
            if self?.editController?.redoFromKeyboard(for: event) == true {
                return nil
            }
            if self?.editController?.handleAnnotationClipboardShortcutFromKeyboard(for: event) == true {
                return nil
            }
            if self?.editController?.nudgeSelectedAnnotationFromKeyboard(for: event) == true {
                return nil
            }
            if self?.editController?.deleteSelectedAnnotationFromKeyboard(for: event) == true {
                return nil
            }
            if self?.switchHistoryImageFromKeyboard(for: event) == true {
                return nil
            }
            if event.keyCode == 53 { // Escape
                if self?.colorSamplerActiveProvider() == true {
                    return event
                }
                self?.cancel()
                return nil
            }
            if self?.cycleSelectionAspectRatioFromKeyboard(for: event) == true {
                return nil
            }
            if HotkeyManager.eventMatchesClipboardHotkey(event) {
                self?.confirmFromKeyboard()
                return nil
            }
            if HotkeyManager.eventMatchesFileSaveHotkey(event) {
                self?.editController?.saveFromKeyboard()
                return nil
            }
            if self?.editController?.handleEditorShortcutFromKeyboard(for: event) == true {
                return nil
            }
            // 已配置的编辑快捷键优先，只有未被占用的空格才临时接管拖动。
            if self?.editController?.handleSelectionMoveKey(event) == true { return nil }
            return event
        }
        leftMouseLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            if self?.editController?.isWaitingForWindowCaptureOutput == true { return event }
            guard self?.editController?.handleCanvasConfirmDoubleClick(event) == true else {
                return event
            }
            self?.editController?.confirmFromKeyboard()
            return nil
        }
        escGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            // 全局 monitor 不能吞键；空格只由可拦截事件的会话 tap 或本地监听处理
            if !ScrollCaptureKeyState.isModeSwitchKey(event),
               self?.editController?.handleScrollCaptureKeyEvent(event) == true { return }
            guard event.type == .keyDown else { return }
            if self?.editController?.isTextEditing == true {
                return
            }
            if event.keyCode == 53 {
                guard self?.colorSamplerActiveProvider() != true else { return }
                if self?.editController?.cancelCrop() == true { return }
                self?.cancel()
            }
        }
        // The overlay is a non-activating panel, so keyboard events routed
        // to the foreground app never reach our local monitor. Mirror the
        // legacy ⌘+C handling with a global monitor so it still fires when
        // another app is focused underneath.
        magnifierLensPanelKeyDownGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            _ = self?.handleMagnifierLensPanelCopyShortcut(for: event, allowsPlainC: false)
        }
        mouseMovedLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] event in
            self?.refreshMagnifierLensPanelContent()
            return event
        }
        mouseMovedGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] _ in
            self?.refreshMagnifierLensPanelContent()
        }
        rightMouseLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: .rightMouseDown) { [weak self] event in
            if self?.editController?.isTextEditing == true {
                return event
            }
            if self?.editController?.cancelCrop() == true { return nil }
            self?.cancel()
            return nil
        }
        rightMouseGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .rightMouseDown) { [weak self] _ in
            if self?.editController?.isTextEditing == true {
                return
            }
            if self?.editController?.cancelCrop() == true { return }
            self?.cancel()
        }

        if isPickingOnDesktop {
            NSCursor.crosshair.push()
            cursorWasPushed = true
            if !pendingFocusSensitiveForegroundClaim
                || (pendingFocusSensitiveSnapshotDisplayIDs.isEmpty && !pendingFocusSensitiveWindowEnumeration) {
                claimSelectionForeground()
            }
        } else {
            // Skip cursor push so tearDown's pop doesn't strip an unrelated cursor.
            cursorPopped = true
            // The chip is a "drag to select" hint — irrelevant in image-edit mode.
            chipWindow?.dismiss()
            chipWindow = nil
            if suspendedDraft != nil {
                enterSuspendedSelection()
            } else {
                enterPresetSelection()
            }
        }
        startDeferredWindowEnumerationIfPresented(generation: generation)
    }

    private func claimForegroundAfterFocusSensitiveSnapshotIfNeeded() {
        guard pendingFocusSensitiveForegroundClaim, pendingFocusSensitiveSnapshotDisplayIDs.isEmpty,
              !sessionEnded else { return }
        if windows.isEmpty {
            presentOverlay(generation: presentationGeneration)
            return
        }
        guard !pendingFocusSensitiveWindowEnumeration else { return }
        pendingFocusSensitiveForegroundClaim = false
        guard !sessionEnded, editController == nil, pendingSelection == nil,
              cursorWasPushed, !cursorPopped else { return }
        claimSelectionForeground()
    }

    private func focusSensitiveSnapshotResolved(displayID: CGDirectDisplayID) {
        let wasSensitive = pendingFocusSensitiveSnapshotDisplayIDs.remove(displayID) != nil
        validatePopupsWhenFrozen(generation: presentationGeneration)
        publishReadyProcesses(generation: presentationGeneration)
        guard wasSensitive, pendingFocusSensitiveSnapshotDisplayIDs.isEmpty else { return }
        resumePendingSelectionIfReady()
        claimForegroundAfterFocusSensitiveSnapshotIfNeeded()
    }

    private func claimSelectionForeground() {
        pendingFocusSensitiveForegroundClaim = false
        pendingFocusSensitiveSnapshotDisplayIDs.removeAll()
        activeSelectionViews.forEach {
            $0.mayActivateAppForCursor = true
            ($0.window as? NSPanel)?.becomesKeyOnlyIfNeeded = false
        }
        claimSelectionKeyboardFocus()
        refreshSelectionCursor()
        NSCursor.crosshair.set()
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Make the nonactivating selection panel own key events before capcap is
    /// activated for cursor ownership. This prevents a previously focused text
    /// field from receiving capture shortcuts such as R.
    private func claimSelectionKeyboardFocus() {
        let targetView = firstFrameTargetDisplayID
            .flatMap { selectionViewsByDisplayID[$0] }
            ?? activeSelectionViews.first
        guard let targetView, let targetWindow = targetView.window else { return }
        targetWindow.makeKeyAndOrderFront(nil)
        targetWindow.makeFirstResponder(targetView)
    }

    /// Refresh the selection cursor after capcap claims activation.
    ///
    /// AppKit cursor APIs are ignored while another app is frontmost. Once
    /// presentOverlay activates capcap, invalidating cursor rects lets
    /// WindowServer re-evaluate the full-view crosshair rect registered by
    /// SelectionView.resetCursorRects.
    private func refreshSelectionCursor() {
        activeSelectionViews.forEach { $0.refreshCursorRects() }
    }

    private func recordFirstDraw(generation: Int) {
        guard generation == presentationGeneration, !sessionEnded else { return }
        triggerContext?.mark(.firstDrawCompleted)
    }

    private func recordFirstFrame(
        generation: Int,
        displayID: CGDirectDisplayID?
    ) {
        guard generation == presentationGeneration,
              !sessionEnded,
              !firstFrameReported,
              firstFrameTargetDisplayID == nil
                || displayID == firstFrameTargetDisplayID else { return }
        firstFrameReported = true
        triggerContext?.mark(.firstFrame)
        triggerContext?.finish(.presented)
        onFirstFramePresented?()
    }

    private static func displayIDUnderPointer() -> CGDirectDisplayID? {
        let pointer = NSEvent.mouseLocation
        let screen = CaptureScreenGeometry.screen(at: pointer)
            ?? NSScreen.main
            ?? NSScreen.screens.first
        return screen?.deviceDescription[
            NSDeviceDescriptionKey("NSScreenNumber")
        ] as? CGDirectDisplayID
    }

    private static var isRunningEventTrackingMode: Bool {
        guard let mode = CFRunLoopCopyCurrentMode(CFRunLoopGetMain()) else {
            return false
        }
        return mode.rawValue as String == RunLoop.Mode.eventTracking.rawValue
    }

    private static func dismissActiveEventTrackingSurface() {
        NSApp.sendAction(#selector(NSResponder.cancelOperation(_:)), to: nil, from: nil)

        let source = CGEventSource(stateID: .combinedSessionState)
        let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 53, keyDown: true)
        let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 53, keyDown: false)
        keyDown?.flags = []
        keyUp?.flags = []
        keyDown?.post(tap: .cghidEventTap)
        keyUp?.post(tap: .cghidEventTap)
    }

    private static var persistedSelectionAspectRatio: CGFloat? {
        guard Defaults.hasSelectionAspectRatio else { return nil }
        let ratio = Defaults.selectionAspectRatio
        guard ratio > 0, ratio.isFinite else { return nil }
        return CGFloat(ratio)
    }

    private var currentCursorChipText: String {
        if usesAspectRatioSelection {
            return Self.aspectRatioCursorChipText(
                for: postCaptureAction,
                aspectRatio: Self.persistedSelectionAspectRatio
            )
        }
        return postCaptureAction.cursorChipText
    }

    private var usesAspectRatioSelection: Bool {
        guard presetImage == nil, suspendedDraft == nil else { return false }
        switch postCaptureAction {
        case .edit, .record:
            return true
        case .quickPin, .textRecognition, .copyImageText, .screenshotTranslation:
            return false
        }
    }

    private static func aspectRatioCursorChipText(for action: PostCaptureAction, aspectRatio: CGFloat?) -> String {
        switch action {
        case .edit:
            guard let aspectRatio else { return L10n.dragToScreenshotAspectFree }
            return L10n.dragToScreenshotAspect(aspectRatioLabel(for: aspectRatio))
        case .quickPin:
            return action.cursorChipText
        case .record:
            guard let aspectRatio else { return L10n.dragToRecordAspectFree }
            return L10n.dragToRecordAspect(aspectRatioLabel(for: aspectRatio))
        case .textRecognition, .copyImageText, .screenshotTranslation:
            return action.cursorChipText
        }
    }

    private static func aspectRatioLabel(for aspectRatio: CGFloat) -> String {
        let presets: [(CGFloat, String)] = [
            (1.0, "1:1"),
            (2.35, "2.35:1"),
            (3.0, "3:1"),
            (3.0 / 2.0, "3:2"),
            (4.0 / 3.0, "4:3"),
            (9.0 / 16.0, "9:16"),
            (16.0 / 9.0, "16:9"),
        ]
        if let preset = presets.first(where: { abs($0.0 - aspectRatio) < 0.000_001 }) {
            return preset.1
        }
        return String(format: "%.2f:1", Double(aspectRatio))
    }

    private func cycleSelectionAspectRatioFromKeyboard(for event: NSEvent) -> Bool {
        guard usesAspectRatioSelection else { return false }
        guard editController == nil, event.keyCode == 15 else { return false }
        let modifierMask: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
        guard event.modifierFlags.intersection(modifierMask).isEmpty else { return false }

        let presets = Defaults.selectionAspectRatioPresets
        let currentModeIndex: Int
        if Defaults.hasSelectionAspectRatio {
            let currentRatio = CGFloat(Defaults.selectionAspectRatio)
            let presetIndex = presets.firstIndex { abs($0 - currentRatio) < 0.000_001 }
            currentModeIndex = presetIndex.map { $0 + 1 } ?? 0
        } else {
            currentModeIndex = 0
        }

        let nextModeIndex = (currentModeIndex + 1) % (presets.count + 1)
        let nextAspectRatio: CGFloat?
        if nextModeIndex == 0 {
            Defaults.clearSelectionAspectRatio()
            nextAspectRatio = nil
        } else {
            let ratio = presets[nextModeIndex - 1]
            Defaults.selectionAspectRatio = Double(ratio)
            nextAspectRatio = ratio
        }
        applySelectionAspectRatio(nextAspectRatio)
        if usesAspectRatioSelection {
            chipWindow?.updateText(Self.aspectRatioCursorChipText(for: postCaptureAction, aspectRatio: nextAspectRatio))
            magnifierLensPanel?.setAspectRatio(nextAspectRatio.map(Self.aspectRatioLabel(for:)))
        }
        return true
    }

    private func applySelectionAspectRatio(_ aspectRatio: CGFloat?) {
        for case let selectionView as SelectionView in windows.compactMap(\.contentView) {
            selectionView.aspectRatio = aspectRatio
        }
        activeSelectionView?.aspectRatio = aspectRatio
    }

    /// Image-edit mode: pick the screen under the cursor, place a centered
    /// selection sized to the supplied image, lock interaction, and hand off
    /// to the editor.
    private func enterPresetSelection() {
        guard let presetImage else { return }
        let cursorPoint = NSEvent.mouseLocation
        let targetScreen = NSScreen.screens.first(where: { $0.frame.contains(cursorPoint) })
            ?? NSScreen.screens.first
        guard let screen = targetScreen else { return }
        guard let window = windows.first(where: { $0.screen == screen }),
              let selectionView = window.contentView as? SelectionView else { return }

        let displayMetrics = Self.displayMetrics(for: presetImage.size, on: screen)
        let imageSize = displayMetrics.viewportSize
        let visibleRect = Self.visibleRectInSelectionView(for: screen)
        let centeredOrigin = NSPoint(
            x: visibleRect.midX - imageSize.width / 2,
            y: visibleRect.midY - imageSize.height / 2
        )
        let viewRect = NSRect(origin: centeredOrigin, size: imageSize)

        selectionView.updateSelectionRect(viewRect)
        selectionView.selectionSizeLabelOverride = Self.scaleLabelText(
            imageSize: presetImage.size,
            displaySize: displayMetrics.canvasSize
        )
        // Keep clicks outside the image from starting a new selection. For a
        // fixed image the existing frame remains adjustable, and its original
        // bounds cap how far crop handles can reveal content.
        selectionView.selectionLocked = true
        selectionView.selectionInteractionEnabled = true
        selectionView.selectionAdjustmentBounds = viewRect

        // Drive the same path as a real selection completion. The captureRect
        // is irrelevant because the editor uses overrideBaseImage, but we
        // pass a sensible value derived from the selection rect.
        selectionDidComplete(rect: viewRect, inView: selectionView, isWindowSelection: false, windowID: nil)

        // Pin a hint to the center of the loaded image: X exits editing.
        let anchorRect = convertToScreenRect(viewRect, view: selectionView)
        let hint: String
        switch presetSource {
        case .clipboard:
            hint = L10n.clipboardEditExitHint
        case .pin:
            hint = L10n.pinEditExitHint
        case .fullScreen:
            hint = L10n.fullScreenEditExitHint
        case .merge:
            hint = L10n.mergeEditExitHint
        case .finder, nil:
            hint = L10n.finderEditExitHint
        }
        ToastWindow.show(
            message: hint,
            centerAnchor: NSPoint(x: anchorRect.midX, y: anchorRect.midY),
            duration: 3.0
        )
    }

    private func enterSuspendedSelection() {
        guard let suspendedDraft else { return }
        let screen = screenForSuspendedDraft(suspendedDraft)
        guard let window = windows.first(where: { $0.screen == screen }),
              let selectionView = window.contentView as? SelectionView
        else { return }

        for existingWindow in windows where existingWindow != window {
            existingWindow.orderOut(nil)
        }

        selectionView.updateSelectionRect(suspendedDraft.selectionViewRect)
        selectionView.selectionSizeLabelOverride = suspendedDraft.selectionSizeLabelOverride
        selectionView.selectionLocked = suspendedDraft.selectionLocked
        selectionView.selectionInteractionEnabled = suspendedDraft.selectionInteractionEnabled
        selectionView.selectionAdjustmentBounds = suspendedDraft.selectionAdjustmentBounds

        activeSelectionView = selectionView
        activeScreen = screen

        showEditor(
            captureRect: suspendedDraft.captureRect,
            screen: screen,
            selectionRect: suspendedDraft.selectionRect,
            selectionViewRect: suspendedDraft.selectionViewRect,
            hostSelectionView: selectionView,
            preSnapshot: suspendedDraft.preSnapshot,
            overrideBaseImage: suspendedDraft.overrideBaseImage,
            windowBaseImage: suspendedDraft.windowBaseImage,
            isWindowCapture: suspendedDraft.isWindowCapture
        )
        editController?.restoreState(suspendedDraft.editorState)

        let anchorRect = convertToScreenRect(suspendedDraft.selectionViewRect, view: selectionView)
        ToastWindow.show(
            message: L10n.editSuspendedResumeToast,
            centerAnchor: NSPoint(x: anchorRect.midX, y: anchorRect.midY),
            duration: 3.0
        )
    }

    private func screenForSuspendedDraft(_ draft: SuspendedEditDraft) -> NSScreen {
        if let displayID = draft.screenDisplayID,
           let screen = NSScreen.screens.first(where: {
               ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == displayID
           }) {
            return screen
        }
        if let screen = NSScreen.screens.first(where: { $0.frame == draft.screenFrame }) {
            return screen
        }
        return screenForMouseLocation() ?? NSScreen.main ?? NSScreen.screens.first!
    }

    private func screenForMouseLocation() -> NSScreen? {
        let cursorPoint = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { $0.frame.contains(cursorPoint) })
    }

    private static func scaleLabelText(imageSize: NSSize, displaySize: NSSize) -> String? {
        guard imageSize.width > 0, imageSize.height > 0,
              displaySize.width > 0, displaySize.height > 0
        else {
            return nil
        }
        let ratio = min(displaySize.width / imageSize.width, displaySize.height / imageSize.height)
        let width = Int(round(imageSize.width))
        let height = Int(round(imageSize.height))
        guard ratio < 0.999 else {
            return "\(width) x \(height)"
        }
        let percent = max(1, Int(round(ratio * 100)))
        return "\(width) x \(height) (\(percent)%)"
    }

    private struct PresetDisplayMetrics {
        let viewportSize: NSSize
        let canvasSize: NSSize
    }

    private static func displayMetrics(for imageSize: NSSize, on screen: NSScreen) -> PresetDisplayMetrics {
        let frame = screen.visibleFrame
        let maxWidthFraction: CGFloat = 0.70
        let verticalMargin: CGFloat = 120 // leave room for toolbar above/below

        guard imageSize.width > 0, imageSize.height > 0 else {
            return PresetDisplayMetrics(viewportSize: imageSize, canvasSize: imageSize)
        }
        let maxWidth = max(1, floor(frame.width * maxWidthFraction))
        let maxViewportHeight = max(1, floor(frame.height - verticalMargin))
        let ratio = min(1.0, maxWidth / imageSize.width)
        let canvasSize = NSSize(
            width: max(1, floor(imageSize.width * ratio)),
            height: max(1, floor(imageSize.height * ratio))
        )
        let viewportSize = NSSize(
            width: canvasSize.width,
            height: min(canvasSize.height, maxViewportHeight)
        )
        return PresetDisplayMetrics(viewportSize: viewportSize, canvasSize: canvasSize)
    }

    private static func visibleRectInSelectionView(for screen: NSScreen) -> NSRect {
        let screenFrame = screen.frame
        let visible = screen.visibleFrame
        return NSRect(
            x: visible.minX - screenFrame.minX,
            y: visible.minY - screenFrame.minY,
            width: visible.width,
            height: visible.height
        )
    }

    func cancel() {
        if editController?.cancelWindowCaptureOutput() == true { return }
        guard !sessionEnded else { return }
        triggerContext?.finish(.cancelled)
        editController?.tearDown()
        editController = nil
        tearDown()
        onComplete(nil)
        onRequestFocusReturn?()
    }

    private func suspendCurrentEditFromMask() {
        guard let draft = makeSuspendedEditDraft() else { return }
        editController?.tearDown()
        editController = nil
        tearDown()
        onRequestFocusReturn?()
        onSuspend?(draft)
    }

    private func makeSuspendedEditDraft() -> SuspendedEditDraft? {
        guard let editController,
              !editController.blocksHistoryNavigation,
              let context = activeEditorContext,
              let editorState = editController.restorableState()
        else { return nil }

        let selectionViewState = context.hostSelectionView.map { SelectionViewState(selectionView: $0) }
            ?? context.selectionViewState
        let displayID = context.screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        return SuspendedEditDraft(
            captureRect: editorState.captureRect,
            screenDisplayID: displayID,
            screenFrame: context.screen.frame,
            selectionRect: editorState.selectionRect,
            selectionViewRect: editorState.selectionViewRect,
            selectionSizeLabelOverride: selectionViewState.selectionSizeLabelOverride,
            selectionLocked: selectionViewState.selectionLocked,
            selectionInteractionEnabled: selectionViewState.selectionInteractionEnabled,
            selectionAdjustmentBounds: selectionViewState.selectionAdjustmentBounds,
            preSnapshot: context.preSnapshot,
            overrideBaseImage: editorState.overrideBaseImage,
            windowBaseImage: context.windowBaseImage,
            isWindowCapture: editController.isWindowCapture,
            editorState: editorState,
            keepsEditorAcrossSpaces: keepsEditorAcrossSpaces
        )
    }

    private var cursorPopped = false
    private var cursorWasPushed = false

    private func tearDown() {
        guard !sessionEnded else { return }
        sessionEnded = true
        confirmWhenEditorReady = false
        presentationGeneration += 1
        snapshotCancellation?()
        snapshotCancellation = nil
        snapshotDeadline?.cancel()
        snapshotDeadline = nil
        windowEnumerationDeadline?.cancel()
        windowEnumerationDeadline = nil
        windowCaptureTask?.cancel()
        windowCaptureTask = nil
        windowPrefetchTask?.cancel()
        windowPrefetchTask = nil
        prefetchedWindow = nil
        pendingWindowCapture = nil
        pendingSelection = nil
        ToastWindow.dismiss()

        if cursorWasPushed, !cursorPopped {
            NSCursor.pop()
            cursorPopped = true
        }
        cursorWasPushed = false

        chipWindow?.dismiss()
        chipWindow = nil

        magnifierLensPanel?.dismiss()
        magnifierLensPanel = nil
        magnifierLensPanelFormat = .hex

        if let m = escLocalMonitor { NSEvent.removeMonitor(m); escLocalMonitor = nil }
        if let m = escGlobalMonitor { NSEvent.removeMonitor(m); escGlobalMonitor = nil }
        if let m = magnifierLensPanelKeyDownGlobalMonitor { NSEvent.removeMonitor(m); magnifierLensPanelKeyDownGlobalMonitor = nil }
        if let m = mouseMovedLocalMonitor { NSEvent.removeMonitor(m); mouseMovedLocalMonitor = nil }
        if let m = mouseMovedGlobalMonitor { NSEvent.removeMonitor(m); mouseMovedGlobalMonitor = nil }
        if let m = leftMouseLocalMonitor { NSEvent.removeMonitor(m); leftMouseLocalMonitor = nil }
        if let m = rightMouseLocalMonitor { NSEvent.removeMonitor(m); rightMouseLocalMonitor = nil }
        if let m = rightMouseGlobalMonitor { NSEvent.removeMonitor(m); rightMouseGlobalMonitor = nil }

        for window in windows {
            (window.contentView as? SelectionView)?.cancelFirstFramePresentationTracking()
            OverlayPanelPool.shared.recycle(window)
        }
        windows.removeAll()
        preparedOverlayPanels.values.forEach { OverlayPanelPool.shared.recycle($0) }
        preparedOverlayPanels.removeAll()
        screenSnapshots.removeAll()
        selectionViewsByDisplayID.removeAll()
        expectedSnapshotDisplayIDs.removeAll()
        failedSnapshotDisplayIDs.removeAll()
        snapshotCaptureFinished = false
        pendingFocusSensitiveForegroundClaim = false
        pendingFocusSensitiveSnapshotDisplayIDs.removeAll()
        deferredPresentationBlocker = nil
        firstFrameTargetDisplayID = nil
        inventory = nil
        stopProcessEnumeration()
        windowInventoryAfterMenus = nil
        deferredWindowInventory = nil
        backgroundWindowOperations?.cancelAllOperations()
        backgroundWindowOperations = nil
        pendingPopupValidation = nil
        windowDetector.clear()
        activeSelectionView = nil
        activeScreen = nil
        activeEditorContext = nil
        currentEditHistoryDraft = nil
        historyEditorDrafts.removeAll()
        historyEntries.removeAll()
        historyEntryIndex = nil
    }

    // MARK: - Coordinate Conversion

    private func convertToScreenRect(_ viewRect: NSRect, view: NSView) -> NSRect {
        guard let window = view.window else { return viewRect }
        return window.convertToScreen(view.convert(viewRect, to: nil))
    }

    private func convertToCGRect(_ screenRect: NSRect) -> CGRect {
        let primaryHeight = NSScreen.screens[0].frame.height
        return CGRect(
            x: screenRect.origin.x,
            y: primaryHeight - screenRect.origin.y - screenRect.height,
            width: screenRect.width,
            height: screenRect.height
        )
    }

    // MARK: - Magnifier lens panel

    private var shouldShowMagnifierLensPanel: Bool {
        guard presetImage == nil,
              suspendedDraft == nil else { return false }
        return postCaptureAction == .edit || postCaptureAction == .quickPin
    }

    private func setupMagnifierLensPanel() {
        guard magnifierLensPanel == nil else { return }
        let lens = MagnifierLensPanelWindow(
            aspectRatio: Self.persistedSelectionAspectRatio.map(Self.aspectRatioLabel(for:)),
            allowsAspectRatioSelection: usesAspectRatioSelection
        )
        lens.level = overlayLevel + 1
        magnifierLensPanel = lens
        magnifierLensPanelFormat = .hex
        lens.show()
        refreshMagnifierLensPanelContent()
    }

    private func refreshMagnifierLensPanelContent() {
        guard let lens = magnifierLensPanel else { return }
        let mouseLocation = NSEvent.mouseLocation
        guard let screen = CaptureScreenGeometry.screen(at: mouseLocation),
              let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
              let snapshot = screenSnapshots[displayID],
              let screenFrame = screenFramesByDisplayID[displayID] else {
            lens.update(snapshot: nil, screenFrame: .zero, mouseLocation: mouseLocation, format: magnifierLensPanelFormat)
            return
        }
        lens.update(
            snapshot: snapshot,
            screenFrame: screenFrame,
            mouseLocation: mouseLocation,
            format: magnifierLensPanelFormat
        )
    }

    private func toggleMagnifierLensPanelFormatFromKeyboard(for event: NSEvent) -> Bool {
        guard magnifierLensPanelActive else { return false }
        guard event.keyCode == 3 else { return false } // kVK_ANSI_F
        let modifierMask: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
        guard event.modifierFlags.intersection(modifierMask).isEmpty else { return false }
        if !event.isARepeat {
            toggleMagnifierLensPanelFormat()
        }
        return true
    }

    private func toggleMagnifierLensPanelFormat() {
        magnifierLensPanelFormat = (magnifierLensPanelFormat == .hex) ? .rgb : .hex
        magnifierLensPanel?.setFormat(magnifierLensPanelFormat)
    }

    /// Returns `true` when the event represents C (locally) or legacy ⌘+C.
    /// Plain C is never claimed from the global monitor because that would also
    /// type into whichever source app remains active beneath the overlay.
    private func handleMagnifierLensPanelCopyShortcut(
        for event: NSEvent,
        allowsPlainC: Bool
    ) -> Bool {
        guard magnifierLensPanelActive else { return false }
        guard event.keyCode == 8 else { return false } // kVK_ANSI_C
        let mods = event.modifierFlags.intersection([.command, .option, .control])
        let isLegacyCommandC = mods == .command
        let isPlainC = allowsPlainC
            && mods.isEmpty
            && !event.modifierFlags.contains(.shift)
        guard isPlainC || isLegacyCommandC else { return false }
        guard let lens = magnifierLensPanel, let sample = lens.currentSample else { return false }
        copyMagnifierLensPanelColor(sample)
        return true
    }

    private func copyMagnifierLensPanelColor(_ sample: MagnifierLensPanelWindow.Sample) {
        let hex = String(format: "#%02X%02X%02X", sample.r, sample.g, sample.b)
        let rgb = L10n.magnifierLensPanelRgbString(r: sample.r, g: sample.g, b: sample.b)
        let value: String
        switch magnifierLensPanelFormat {
        case .hex:
            value = hex
            ClipboardManager.copyColorToClipboard(hex: hex)
        case .rgb:
            value = rgb
            ClipboardManager.copyToClipboard(text: rgb, skipHistory: true)
        }
        if Defaults.historyCacheEnabled {
            HistoryManager.shared.addColor(hex: hex)
            Defaults.lastPickedColorHex = hex
        }
        let toastScreen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main
        ToastWindow.show(message: L10n.colorCopied(value), on: toastScreen)
    }
}

// MARK: - SelectionViewDelegate

extension OverlayWindowController: SelectionViewDelegate {
    func selectionDidHoverWindow(_ window: DetectedWindow?) {
        guard editController == nil, pendingWindowCapture == nil, !sessionEnded else { return }
        if prefetchedWindow?.windowID == window?.windowID,
           prefetchedWindow?.frame == window?.frame { return }
        windowPrefetchTask?.cancel()
        windowPrefetchTask = nil
        prefetchedWindow = nil
        guard let window, !window.usesCompositedScreenBackdrop else { return }
        // The common display-filling case never uses independent alpha.
        if NSScreen.screens.contains(where: { screen in
            guard let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { return false }
            let bounds = CGDisplayBounds(displayID)
            return bounds.contains(window.frame)
                && !WindowEffects.shouldBorrowDirectWindowAlpha(captureRect: window.frame, displayBounds: bounds)
        }) { return }
        prefetchedWindow = window
        windowPrefetchTask = WindowCapturePreparation.capture(
            windowID: window.windowID,
            pointSize: window.frame.size,
            timeout: windowCaptureTimeout,
            loader: windowImageLoader,
            debounce: true
        )
    }

    private func takeWindowCaptureTask(windowID: CGWindowID, request: PendingSelection) -> Task<NSImage?, Never> {
        if prefetchedWindow?.windowID == windowID,
           prefetchedWindow?.frame == request.captureRect,
           let task = windowPrefetchTask {
            windowPrefetchTask = nil
            prefetchedWindow = nil
            return task
        }
        windowPrefetchTask?.cancel()
        windowPrefetchTask = nil
        prefetchedWindow = nil
        return WindowCapturePreparation.capture(
            windowID: windowID,
            pointSize: request.rect.size,
            timeout: windowCaptureTimeout,
            loader: windowImageLoader
        )
    }

    func selectionDidStart(reason: SelectionStartReason) {
        if reason == .newSelection {
            confirmWhenEditorReady = false
            triggerContext?.mark(.selectionStarted)
        }
        activeSelectionViews.forEach { $0.cancelDeferredWindowClick() }
        chipWindow?.dismiss()
        chipWindow = nil
        // The magnifier belongs to the initial selection gesture only. Once a
        // selection exists, resizing or moving it should preserve the frame's
        // own cursor affordances instead of restoring the startup lens.
        if reason == .newSelection,
           magnifierLensPanel == nil,
           shouldShowMagnifierLensPanel {
            setupMagnifierLensPanel()
        }
    }

    func selectionMaskDidDoubleClick(inView view: NSView) {
        suspendCurrentEditFromMask()
    }

    func selectionDidDoubleClickInsideSelection(inView view: NSView) {
        confirmFromKeyboard()
    }

    func selectionDidComplete(rect: NSRect, inView view: NSView, isWindowSelection: Bool, windowID: CGWindowID?) {
        // Selection is done — the lens has served its purpose during drag.
        magnifierLensPanel?.dismiss()
        magnifierLensPanel = nil

        guard let window = view.window, let screen = window.screen else {
            cancel()
            return
        }

        guard let selectionView = view as? SelectionView else {
            cancel()
            return
        }
        activeSelectionView = selectionView
        activeScreen = screen

        let screenRect = convertToScreenRect(rect, view: view)
        let cgRect = convertToCGRect(screenRect)

        if editController != nil {
            // Selection was adjusted — it no longer matches the clicked
            // window's bounds, so window-only effects no longer apply.
            historyEntryIndex = nil
            currentEditHistoryDraft = nil
            historyEditorDrafts.removeAll()
            editController?.isWindowCapture = false
            editController?.updateLayout(
                selectionRect: screenRect,
                selectionViewRect: rect,
                captureRect: cgRect
            )
            return
        }

        guard !sessionEnded else { return }
        triggerContext?.mark(isWindowSelection ? .windowSelected : .regionSelected)
        lockSelectionForCompletion(activeWindow: window)

        guard let displayID = screen.deviceDescription[
            NSDeviceDescriptionKey("NSScreenNumber")
        ] as? CGDirectDisplayID else {
            finishSelectionCaptureFailure()
            return
        }

        let request = PendingSelection(
            rect: rect,
            screenRect: screenRect,
            captureRect: cgRect,
            screen: screen,
            selectionView: selectionView,
            displayID: displayID,
            isWindowSelection: isWindowSelection,
            windowID: windowID,
            target: windowID.flatMap { windowDetector.target(id: $0, frame: cgRect) }
        )

        guard shouldCaptureSnapshots else {
            completeInitialSelection(request, preSnapshot: nil)
            return
        }
        selectionView.selectionInteractionEnabled = false
        pendingSelection = request
        resumePendingSelectionIfReady()
    }

    private func lockSelectionForCompletion(activeWindow: NSWindow) {
        // 编辑和滚动截图有自己的透明区域，保底接收鼠标的背景只用于初次框选。
        activeWindow.backgroundColor = .clear
        (activeWindow as? NSPanel)?.becomesKeyOnlyIfNeeded = false
        for case let selectionView as SelectionView in windows.compactMap(\.contentView) {
            selectionView.selectionLocked = true
        }
        for existingWindow in windows where existingWindow != activeWindow {
            existingWindow.orderOut(nil)
        }
        if cursorWasPushed, !cursorPopped {
            NSCursor.pop()
            cursorPopped = true
        }
    }

    private func popupTarget(for request: PendingSelection) -> DetectedWindow? {
        guard request.isWindowSelection, let target = request.target else { return nil }
        if target.usesCompositedScreenBackdrop { return target }
        // 整个窗口在桌面上跨屏可见时用全体冻结像素，混合倍率的尺寸提示与成图一致。
        let parts = inventory?.displays.filter { $0.bounds.intersects(request.captureRect) } ?? []
        return parts.count > 1 && WindowDetector.visibleFrame(target.frame, in: parts) == target.frame ? target : nil
    }

    private func resumePendingSelectionIfReady() {
        guard pendingFocusSensitiveSnapshotDisplayIDs.isEmpty, let request = pendingSelection else { return }
        var required: Set<CGDirectDisplayID> = [request.displayID]
        if popupTarget(for: request) != nil, let inventory {
            required.formUnion(inventory.displays.filter { $0.bounds.intersects(request.captureRect) }.map(\.displayID))
        }
        guard required.isSubset(of: expectedSnapshotDisplayIDs), required.isDisjoint(with: failedSnapshotDisplayIDs) else {
            finishSelectionCaptureFailure()
            return
        }
        guard required.isSubset(of: screenSnapshots.keys), let snapshot = screenSnapshots[request.displayID] else {
            if snapshotCaptureFinished { finishSelectionCaptureFailure() }
            return
        }
        pendingSelection = nil
        request.selectionView.selectionInteractionEnabled = true
        completeInitialSelection(request, preSnapshot: snapshot)
    }

    private func completeInitialSelection(
        _ request: PendingSelection,
        preSnapshot: CGImage?
    ) {
        guard !sessionEnded else { return }
        if postCaptureAction == .record {
            presentInitialSelection(request, preSnapshot: nil, windowBaseImage: nil)
            return
        }
        if let target = popupTarget(for: request), let inventory {
            guard let crop = ScreenCapturer.frozenImage(for: request.captureRect, displays: inventory.displays,
                                                        snapshots: screenSnapshots) else {
                finishSelectionCaptureFailure()
                return
            }
            // 修边后的弹窗不能使用整个父窗口的蒙版，也不能人为补成固定圆角。
            let image = target.silhouette?.applying(to: crop, captureRect: request.captureRect) ?? crop
            presentInitialSelection(request, preSnapshot: preSnapshot, windowBaseImage: image)
            return
        }
        if let windowID = directWindowCaptureID(for: request, preSnapshot: preSnapshot) {
            startWindowCapture(
                windowID: windowID,
                request: request,
                preSnapshot: preSnapshot
            )
            return
        }
        finishInitialSelection(request, preSnapshot: preSnapshot, directWindowImage: nil)
    }

    private func directWindowCaptureID(
        for request: PendingSelection,
        preSnapshot: CGImage?
    ) -> CGWindowID? {
        guard request.isWindowSelection, let windowID = request.windowID else { return nil }
        // Display-filling windows deliberately use the frozen screen pixels
        // and synthesized corners. Their independent image cannot contribute
        // an alpha mask, so do not wait for a capture that would be discarded.
        if preSnapshot != nil,
           CGDisplayBounds(request.displayID).contains(request.captureRect),
           !WindowEffects.shouldBorrowDirectWindowAlpha(
               captureRect: request.captureRect,
               displayBounds: CGDisplayBounds(request.displayID)
           ) {
            return nil
        }
        return windowID
    }

    private func startWindowCapture(
        windowID: CGWindowID,
        request: PendingSelection,
        preSnapshot: CGImage?
    ) {
        let captureTask = takeWindowCaptureTask(windowID: windowID, request: request)
        if postCaptureAction == .edit,
           let snapshotImage = preSnapshotImage(
               captureRect: request.captureRect, screen: request.screen, preSnapshot: preSnapshot
           ) {
            let preparation = WindowCapturePreparation(
                snapshotImage: snapshotImage,
                captureRect: request.captureRect,
                displayBounds: CGDisplayBounds(request.displayID),
                captureTask: captureTask
            )
            request.selectionView.selectionInteractionEnabled = true
            showEditor(
                captureRect: request.captureRect,
                screen: request.screen,
                selectionRect: request.screenRect,
                selectionViewRect: request.rect,
                hostSelectionView: request.selectionView,
                preSnapshot: preSnapshot,
                overrideBaseImage: presetImage,
                windowBaseImage: snapshotImage,
                isWindowCapture: true,
                windowPreparation: preparation
            )
            return
        }

        // The snapshot cannot supply off-screen pixels. Show an honest busy
        // state until the complete source exists, then create a usable editor.
        request.selectionView.selectionInteractionEnabled = false
        ToastWindow.show(message: L10n.windowCapturePreparing, on: request.screen, duration: 60)
        let generation = presentationGeneration
        let captureID = UUID()
        pendingWindowCapture = PendingWindowCapture(
            id: captureID, generation: generation, request: request, preSnapshot: preSnapshot
        )
        let snapshotImage = preSnapshotImage(
            captureRect: request.captureRect, screen: request.screen, preSnapshot: preSnapshot
        )
        let captureRect = request.captureRect
        let displayBounds = CGDisplayBounds(request.displayID)
        windowCaptureTask = Task.detached(priority: .userInitiated) { [weak self] in
            let directImage = await withTaskCancellationHandler {
                await captureTask.value
            } onCancel: {
                captureTask.cancel()
            }
            guard !Task.isCancelled else { return }
            let usableImage = directImage.flatMap {
                ScreenCapturer.isEffectivelyTransparent($0) ? nil : $0
            }
            let image = snapshotImage.map {
                WindowEffects.compositedWindowImage(
                    snapshotImage: $0, directWindowImage: usableImage,
                    captureRect: captureRect, displayBounds: displayBounds
                )
            } ?? usableImage
            guard !Task.isCancelled else { return }
            MainRunLoopScheduler.perform {
                self?.finishWindowCapture(image, captureID: captureID, generation: generation)
            }
        }
    }

    private func finishWindowCapture(
        _ image: NSImage?,
        captureID: UUID,
        generation: Int
    ) {
        guard generation == presentationGeneration,
              !sessionEnded,
              let pendingWindowCapture,
              pendingWindowCapture.id == captureID,
              pendingWindowCapture.generation == generation else { return }
        windowCaptureTask = nil
        self.pendingWindowCapture = nil
        ToastWindow.dismiss()
        let request = pendingWindowCapture.request
        request.selectionView.selectionInteractionEnabled = true
        guard let image else {
            finishSelectionCaptureFailure()
            return
        }
        presentInitialSelection(request, preSnapshot: pendingWindowCapture.preSnapshot, windowBaseImage: image)
    }

    private func finishInitialSelection(
        _ request: PendingSelection,
        preSnapshot: CGImage?,
        directWindowImage: NSImage?
    ) {
        let windowBaseImage = imageForWindowSelection(
            isWindowSelection: request.isWindowSelection,
            captureRect: request.captureRect,
            screen: request.screen,
            preSnapshot: preSnapshot,
            directWindowImage: directWindowImage
        )
        presentInitialSelection(request, preSnapshot: preSnapshot, windowBaseImage: windowBaseImage)
    }

    private func presentInitialSelection(
        _ request: PendingSelection,
        preSnapshot: CGImage?,
        windowBaseImage: NSImage?
    ) {
        let shouldApplyWindowEffects = request.isWindowSelection && windowBaseImage != nil

        switch postCaptureAction {
        case .edit:
            showEditor(
                captureRect: request.captureRect,
                screen: request.screen,
                selectionRect: request.screenRect,
                selectionViewRect: request.rect,
                hostSelectionView: request.selectionView,
                preSnapshot: preSnapshot,
                overrideBaseImage: presetImage,
                windowBaseImage: windowBaseImage,
                isWindowCapture: shouldApplyWindowEffects
            )
        case .quickPin, .textRecognition, .copyImageText, .screenshotTranslation:
            completeImmediateAction(request, preSnapshot: preSnapshot, windowBaseImage: windowBaseImage)
        case .record:
            tearDown()
            onComplete(nil)
            onRecordingSelection?(request.screenRect, request.screen)
        }
    }

    private func completeImmediateAction(
        _ request: PendingSelection,
        preSnapshot: CGImage?,
        windowBaseImage: NSImage?
    ) {
        let baseImage = imageForImmediateAction(
            captureRect: request.captureRect,
            screen: request.screen,
            preSnapshot: preSnapshot,
            windowBaseImage: windowBaseImage
        )
        tearDown()
        onComplete(nil)
        guard let baseImage else {
            ToastWindow.show(message: L10n.fullScreenScreenshotFailed)
            return
        }

        switch postCaptureAction {
        case .quickPin:
            PinLauncher.pin(image: baseImage, at: request.screenRect.origin)
        case .textRecognition:
            OCRTranslatePanel.presentTextRecognition(
                image: baseImage,
                anchorRect: request.screenRect,
                screen: request.screen
            )
        case .copyImageText:
            copyRecognizedTextToClipboard(
                from: baseImage,
                screen: request.screen,
                anchorRect: request.screenRect
            )
        case .screenshotTranslation:
            OCRTranslatePanel.presentScreenshotTranslation(
                image: baseImage,
                anchorRect: request.screenRect,
                screen: request.screen
            )
        case .edit, .record:
            break
        }
    }

    private func finishSelectionCaptureFailure() {
        guard !sessionEnded else { return }
        triggerContext?.finish(.failed)
        tearDown()
        onComplete(nil)
        onRequestFocusReturn?()
        ToastWindow.show(message: L10n.fullScreenScreenshotFailed)
    }

    private func showEditor(
        captureRect: CGRect,
        screen: NSScreen,
        selectionRect: NSRect,
        selectionViewRect: NSRect,
        hostSelectionView: SelectionView,
        preSnapshot: CGImage?,
        overrideBaseImage: NSImage?,
        windowBaseImage: NSImage?,
        isWindowCapture: Bool,
        windowPreparation: WindowCapturePreparation? = nil
    ) {
        activeEditorContext = ActiveEditorContext(
            captureRect: captureRect,
            screen: screen,
            selectionRect: selectionRect,
            selectionViewRect: selectionViewRect,
            hostSelectionView: hostSelectionView,
            selectionViewState: SelectionViewState(selectionView: hostSelectionView),
            preSnapshot: preSnapshot,
            overrideBaseImage: overrideBaseImage,
            windowBaseImage: windowBaseImage,
            isWindowCapture: isWindowCapture
        )
        editController = EditWindowController(
            captureRect: captureRect,
            screen: screen,
            selectionRect: selectionRect,
            selectionViewRect: selectionViewRect,
            hostSelectionView: hostSelectionView,
            preSnapshot: preSnapshot,
            overrideBaseImage: overrideBaseImage,
            windowBaseImage: windowBaseImage,
            isWindowCapture: isWindowCapture,
            onRecordingSelection: onRecordingSelection,
            onRequestFocusReturn: onRequestFocusReturn,
            keepsHostWindowAcrossSpaces: keepsEditorAcrossSpaces
        ) { [weak self] finalImage in
            self?.tearDown()
            self?.onComplete(finalImage)
        }
        editController?.show()
        if let windowPreparation { editController?.attachWindowCapturePreparation(windowPreparation) }
        triggerContext?.mark(.editorReady)
        if confirmWhenEditorReady {
            confirmWhenEditorReady = false
            editController?.confirmFromKeyboard()
        }
    }

    private func switchHistoryImageFromKeyboard(for event: NSEvent) -> Bool {
        guard postCaptureAction == .edit,
              let editController,
              !editController.blocksHistoryNavigation
        else {
            return false
        }
        if HotkeyManager.eventMatchesPreviousHistoryImageHotkey(event) {
            return switchHistoryImage(offset: 1)
        }
        if HotkeyManager.eventMatchesNextHistoryImageHotkey(event) {
            return switchHistoryImage(offset: -1)
        }
        return false
    }

    private func switchHistoryImage(offset: Int) -> Bool {
        refreshHistoryEntriesIfNeeded()
        guard !historyEntries.isEmpty else { return false }

        if historyEntryIndex == nil {
            guard offset > 0 else { return true }
            captureCurrentEditHistoryDraftIfNeeded()
        } else if historyEntryIndex == currentEditDraftIndex {
            currentEditHistoryDraft?.editorState = editController?.restorableState()
        } else {
            captureCurrentHistoryEditorDraftIfNeeded()
        }

        var nextIndex: Int
        if let currentIndex = historyEntryIndex {
            nextIndex = currentIndex + offset
        } else {
            guard offset > 0 else { return true }
            nextIndex = 0
        }
        let minimumIndex = currentEditHistoryDraft == nil ? 0 : -1
        guard nextIndex >= minimumIndex, nextIndex < historyEntries.count else { return true }

        if nextIndex == currentEditDraftIndex {
            return restoreCurrentEditHistoryDraft(at: nextIndex)
        }

        var image: NSImage?
        while nextIndex >= 0, nextIndex < historyEntries.count {
            image = HistoryManager.shared.image(for: historyEntries[nextIndex])
            if image != nil {
                break
            }
            nextIndex += offset
        }
        if nextIndex == currentEditDraftIndex {
            return restoreCurrentEditHistoryDraft(at: nextIndex)
        }
        guard let image else {
            return true
        }
        guard let screen = activeScreen ?? NSScreen.screens.first,
              let window = windows.first(where: { $0.screen == screen }),
              let selectionView = window.contentView as? SelectionView
        else { return false }

        editController?.tearDown()
        editController = nil

        let displayMetrics = Self.displayMetrics(for: image.size, on: screen)
        let visibleRect = Self.visibleRectInSelectionView(for: screen)
        let viewRect = NSRect(
            x: visibleRect.midX - displayMetrics.viewportSize.width / 2,
            y: visibleRect.midY - displayMetrics.viewportSize.height / 2,
            width: displayMetrics.viewportSize.width,
            height: displayMetrics.viewportSize.height
        )
        let screenRect = convertToScreenRect(viewRect, view: selectionView)
        let cgRect = convertToCGRect(screenRect)

        selectionView.updateSelectionRect(viewRect)
        selectionView.selectionSizeLabelOverride = Self.scaleLabelText(
            imageSize: image.size,
            displaySize: displayMetrics.canvasSize
        )
        selectionView.selectionLocked = true
        selectionView.selectionInteractionEnabled = true
        selectionView.selectionAdjustmentBounds = viewRect

        activeSelectionView = selectionView
        activeScreen = screen
        historyEntryIndex = nextIndex
        let historyDraft = historyEditorDrafts[historyEntries[nextIndex].fileURL]

        showEditor(
            captureRect: cgRect,
            screen: screen,
            selectionRect: screenRect,
            selectionViewRect: viewRect,
            hostSelectionView: selectionView,
            preSnapshot: nil,
            overrideBaseImage: image,
            windowBaseImage: nil,
            isWindowCapture: false
        )
        if let historyDraft {
            editController?.restoreState(historyDraft)
        }
        return true
    }

    private var currentEditDraftIndex: Int? {
        currentEditHistoryDraft == nil ? nil : -1
    }

    private func captureCurrentEditHistoryDraftIfNeeded() {
        guard currentEditHistoryDraft == nil,
              let editController,
              let context = activeEditorContext,
              let activeSelectionView = context.hostSelectionView
        else { return }

        currentEditHistoryDraft = CurrentEditHistoryDraft(
            captureRect: context.captureRect,
            screen: context.screen,
            selectionRect: context.selectionRect,
            selectionViewRect: context.selectionViewRect,
            hostSelectionView: activeSelectionView,
            selectionViewState: SelectionViewState(selectionView: activeSelectionView),
            preSnapshot: context.preSnapshot,
            overrideBaseImage: context.overrideBaseImage,
            windowBaseImage: context.windowBaseImage,
            isWindowCapture: editController.isWindowCapture,
            editorState: editController.restorableState()
        )
    }

    private func captureCurrentHistoryEditorDraftIfNeeded() {
        guard let historyEntryIndex,
              historyEntryIndex >= 0,
              historyEntryIndex < historyEntries.count,
              let editorState = editController?.restorableState()
        else { return }

        historyEditorDrafts[historyEntries[historyEntryIndex].fileURL] = editorState
    }

    private func restoreCurrentEditHistoryDraft(at index: Int) -> Bool {
        guard let draft = currentEditHistoryDraft,
              let selectionView = draft.hostSelectionView
        else { return true }

        editController?.tearDown()
        editController = nil

        selectionView.updateSelectionRect(draft.selectionViewRect)
        draft.selectionViewState.apply(to: selectionView)

        activeSelectionView = selectionView
        activeScreen = draft.screen
        historyEntryIndex = index

        showEditor(
            captureRect: draft.captureRect,
            screen: draft.screen,
            selectionRect: draft.selectionRect,
            selectionViewRect: draft.selectionViewRect,
            hostSelectionView: selectionView,
            preSnapshot: draft.preSnapshot,
            overrideBaseImage: draft.overrideBaseImage,
            windowBaseImage: draft.windowBaseImage,
            isWindowCapture: draft.isWindowCapture
        )
        if let editorState = draft.editorState {
            editController?.restoreState(editorState)
        }
        return true
    }

    private func refreshHistoryEntriesIfNeeded() {
        guard historyEntries.isEmpty else { return }
        historyEntries = HistoryManager.shared.imageEntries()
    }

    func selectionDidChange(rect: NSRect, inView view: NSView) {
        guard let _ = view.window else { return }
        // A resize/move drag changes the rect away from the clicked window.
        historyEntryIndex = nil
        currentEditHistoryDraft = nil
        historyEditorDrafts.removeAll()
        editController?.isWindowCapture = false
        let screenRect = convertToScreenRect(rect, view: view)
        let cgRect = convertToCGRect(screenRect)
        if let context = activeEditorContext {
            activeEditorContext = ActiveEditorContext(
                captureRect: cgRect,
                screen: context.screen,
                selectionRect: screenRect,
                selectionViewRect: rect,
                hostSelectionView: context.hostSelectionView,
                selectionViewState: SelectionViewState(
                    selectionSizeLabelOverride: nil,
                    selectionLocked: false,
                    selectionInteractionEnabled: true,
                    selectionAdjustmentBounds: context.selectionViewState.selectionAdjustmentBounds
                ),
                preSnapshot: context.preSnapshot,
                overrideBaseImage: context.overrideBaseImage,
                windowBaseImage: nil,
                isWindowCapture: false
            )
        }
        editController?.updateLayout(
            selectionRect: screenRect,
            selectionViewRect: rect,
            captureRect: cgRect
        )
    }

    private func imageForImmediateAction(
        captureRect: CGRect,
        screen: NSScreen,
        preSnapshot: CGImage?,
        windowBaseImage: NSImage?
    ) -> NSImage? {
        if let windowBaseImage {
            return windowBaseImage
        }
        if let preSnapshot {
            return ScreenCapturer.crop(from: preSnapshot, captureRect: captureRect, screen: screen)
        }
        return nil
    }

    private func copyRecognizedTextToClipboard(from image: NSImage, screen: NSScreen, anchorRect: NSRect) {
        let centerAnchor = NSPoint(x: anchorRect.midX, y: anchorRect.midY)
        ToastWindow.show(
            message: L10n.copyImageTextCopying,
            on: screen,
            centerAnchor: centerAnchor,
            duration: 60
        )

        Task { @MainActor in
            let text: String
            do {
                text = try await OCRService.recognizeResult(image: image).text
            } catch {
                guard !Task.isCancelled else { return }
                ToastWindow.show(message: error.localizedDescription, on: screen,
                                 centerAnchor: centerAnchor, duration: 2.5)
                return
            }
            guard !Task.isCancelled else { return }
            if text.isEmpty {
                ToastWindow.show(
                    message: L10n.copyImageTextNoText,
                    on: screen,
                    centerAnchor: centerAnchor,
                    duration: 1.5
                )
            } else {
                ClipboardManager.copyToClipboard(text: text)
                ToastWindow.show(
                    message: L10n.copyImageTextCopied,
                    on: screen,
                    centerAnchor: centerAnchor,
                    duration: 1.5
                )
            }
        }
    }

    private func imageForWindowSelection(
        isWindowSelection: Bool,
        captureRect: CGRect,
        screen: NSScreen,
        preSnapshot: CGImage?,
        directWindowImage: NSImage?
    ) -> NSImage? {
        guard isWindowSelection else { return nil }
        let usableDirectImage = directWindowImage.flatMap { image in
            ScreenCapturer.isEffectivelyTransparent(image) ? nil : image
        }

        if let snapshotWindowImage = preSnapshotImage(
            captureRect: captureRect,
            screen: screen,
            preSnapshot: preSnapshot
        ) {
            guard let displayID = screen.deviceDescription[
                NSDeviceDescriptionKey("NSScreenNumber")
            ] as? CGDirectDisplayID else {
                return WindowEffects.roundedCorners(snapshotWindowImage)
            }
            return WindowEffects.compositedWindowImage(
                snapshotImage: snapshotWindowImage,
                directWindowImage: usableDirectImage,
                captureRect: captureRect,
                displayBounds: CGDisplayBounds(displayID)
            )
        }

        return usableDirectImage
    }

    private func preSnapshotImage(
        captureRect: CGRect,
        screen: NSScreen,
        preSnapshot: CGImage?
    ) -> NSImage? {
        guard let preSnapshot,
              let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        else {
            return nil
        }

        // A pre-overlay screen snapshot can only supply pixels that were
        // visible on this display. For partially off-screen windows, keep the
        // direct window capture path so the full window content and size survive.
        guard CGDisplayBounds(displayID).contains(captureRect) else {
            return nil
        }

        return ScreenCapturer.crop(from: preSnapshot, captureRect: captureRect, screen: screen)
    }
}
