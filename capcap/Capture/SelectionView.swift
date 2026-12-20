import AppKit
import QuartzCore

enum SelectionStartReason: Equatable {
    case newSelection
    case existingSelectionAdjustment
}

protocol SelectionViewDelegate: AnyObject {
    func selectionDidStart(reason: SelectionStartReason)
    func selectionDidHoverWindow(_ window: DetectedWindow?)
    /// - Parameter isWindowSelection: true when the rect came from clicking a
    ///   detected window (no drag), so the editor can apply window-only
    ///   effects like rounded corners. False for free-drag / resize / preset.
    /// - Parameter windowID: the WindowServer id for clicked-window captures.
    ///   nil for free-drag / resize / preset selections.
    func selectionDidComplete(rect: NSRect, inView view: NSView, isWindowSelection: Bool, windowID: CGWindowID?)
    func selectionDidChange(rect: NSRect, inView view: NSView)
    func selectionMaskDidDoubleClick(inView view: NSView)
    func selectionDidDoubleClickInsideSelection(inView view: NSView)
}

extension SelectionViewDelegate {
    func selectionDidHoverWindow(_ window: DetectedWindow?) {}
    func selectionDidChange(rect: NSRect, inView view: NSView) {}
    func selectionMaskDidDoubleClick(inView view: NSView) {}
    func selectionDidDoubleClickInsideSelection(inView view: NSView) {}
}

class SelectionView: NSView {
    weak var delegate: SelectionViewDelegate?
    var onFirstDrawCompleted: (() -> Void)?
    var onFirstFramePresented: (() -> Void)?
    private var firstFrameDisplayLink: CADisplayLink?
    private var didReportFirstDraw = false
    private var didScheduleFirstFramePresentation = false

    // MARK: - State

    private enum State {
        case idle
        case drawing
        case selected
    }

    private enum DragAction {
        case none
        case drawNew
        case move
        case resize(HandlePosition)
    }

    enum HandlePosition: CaseIterable {
        case topLeft, topRight, bottomLeft, bottomRight
        case topCenter, bottomCenter, leftCenter, rightCenter
    }

    private var state: State = .idle
    private var dragAction: DragAction = .none
    private var selectionOrigin: NSPoint = .zero
    private var selectionRect: NSRect?
    private var dragStart: NSPoint = .zero
    private var dragOriginalRect: NSRect = .zero

    private struct HoverTarget: Equatable {
        let highlightRect: NSRect
        let captureRect: NSRect
        let detectedWindow: DetectedWindow?
        let containerWindowID: CGWindowID?

        var isElement: Bool { detectedWindow == nil }
        var isWindowSelection: Bool { detectedWindow != nil }
        var windowID: CGWindowID? { detectedWindow?.windowID ?? containerWindowID }
    }

    private struct HoverQuery {
        let generation: Int
        let cgPoint: CGPoint
        let screenFrame: NSRect
        let windowID: CGWindowID
        let windowFrame: CGRect
        let ownerPID: pid_t
        let fallback: HoverTarget?
    }

    // Whether annotation tools are active (pass mouse events through to canvas)
    var annotationToolActive = false

    enum FrameTarget {
        case resize(HandlePosition)
        case move
    }

    // 只在屏幕截图编辑期间开放边框移动，固定图片继续使用原有裁剪交互。
    var allowsFrameMove = false {
        didSet {
            if !allowsFrameMove {
                spaceMoveActive = false
                isDraggingFrame = false
            }
        }
    }
    var spaceMoveActive = false
    var isDraggingFrame = false

    /// A foreground claim would dismiss an open menu before its snapshot lands.
    var mayActivateAppForCursor = true

    // When true, clicking outside selection won't start a new selection
    var selectionLocked = false {
        didSet {
            if selectionLocked != oldValue {
                if selectionLocked {
                    clearHover()
                }
                refreshCursorRects()
            }
        }
    }

    // Scroll capture mode: update border styling while the controller manages event routing.
    var scrollCaptureActive = false

    // When false, the selection frame becomes a fixed viewport.
    var selectionInteractionEnabled = true {
        didSet {
            if selectionInteractionEnabled != oldValue {
                if !selectionInteractionEnabled {
                    cancelElementHoverProbe()
                }
                refreshCursorRects()
                needsDisplay = true
            }
        }
    }
    /// Optional bounds for moving/resizing an established selection. Image
    /// crop mode uses the original image frame so handles can reveal only
    /// pixels that actually exist, while normal screen capture continues to
    /// use the full overlay bounds.
    var selectionAdjustmentBounds: NSRect?
    var aspectRatio: CGFloat? = nil
    var selectionSizeLabelOverride: String? {
        didSet { needsDisplay = true }
    }
    var sizeLabelAvoidanceRects: [NSRect] = [] {
        didSet {
            if sizeLabelAvoidanceRects != oldValue { needsDisplay = true }
        }
    }

    // MARK: - Pre-captured Snapshot

    /// Full-screen snapshot taken before overlays appear, preserving transient menus/popups.
    var backgroundSnapshot: NSImage?

    /// Seeds the frozen desktop background from a CGImage produced by the
    /// off-main-thread pre-capture path.
    func setBackgroundSnapshot(cgImage: CGImage, pointSize: NSSize) {
        backgroundSnapshot = NSImage(cgImage: cgImage, size: pointSize)
        needsDisplay = true
    }

    func cancelFirstFramePresentationTracking() {
        firstFrameDisplayLink?.invalidate()
        firstFrameDisplayLink = nil
        onFirstDrawCompleted = nil
        onFirstFramePresented = nil
    }

    // MARK: - Window Detection

    /// Set by OverlayWindowController so the view can detect windows under the cursor.
    var windowDetector: WindowDetector?

    /// Highlight and confirm the detected UI element when enabled by Tab.
    var detectionMode: SelectionDetectionMode = .window {
        didSet {
            guard detectionMode != oldValue else { return }
            cancelElementHoverProbe()
            if state == .idle, !selectionLocked {
                refreshHoverAtCurrentMouseLocation()
            }
        }
    }

    /// The target currently highlighted under the cursor (view coordinates).
    /// The highlight rect is clipped to the overlay bounds; the capture rect may
    /// extend beyond them for partially visible windows.
    private var hoverTarget: HoverTarget?
    private var hoverProbeWorkItem: DispatchWorkItem?
    private var hoverProbeGeneration = 0
    private var hoverQueryInFlight = false
    private var pendingHoverQuery: HoverQuery?
    private let hoverQueryQueue = DispatchQueue(
        label: "capcap.ui-element-hover",
        qos: .userInitiated
    )

    /// Pending target selection — confirmed on mouseUp if no significant drag occurs.
    private var pendingTarget: HoverTarget?
    private let targetClickThreshold: CGFloat = 4

    // MARK: - Constants

    static let selectionColor = NSColor(red: 0, green: 212.0/255.0, blue: 106.0/255.0, alpha: 1.0)
    static let selectionHandleSize: CGFloat = 8
    private let accentColor = SelectionView.selectionColor
    private let handleHitSize: CGFloat = 12
    private let borderWidth: CGFloat = 2.0
    private let dimmingOverlayAlpha: CGFloat = 0.45

    // MARK: - Public

    var currentSelectionRect: NSRect? { selectionRect }

    func refreshHoverAtCurrentMouseLocation() {
        guard state == .idle, !selectionLocked else { return }
        guard let window, let screen = window.screen else {
            clearHover()
            return
        }
        let screenPoint = NSEvent.mouseLocation
        let windowPoint = window.convertPoint(fromScreen: screenPoint)
        let viewPoint = convert(windowPoint, from: nil)
        updateHover(screenPoint: screenPoint, viewPoint: viewPoint, screen: screen)
    }

    func updateSelectionRect(_ rect: NSRect) {
        selectionRect = rect
        state = .selected
        needsDisplay = true
        refreshCursorRects()
    }

    /// 如果贴边后没有实际位移，就保留窗口截图的圆角和阴影。
    @discardableResult
    func moveByExternalDrag(deltaFromOriginal delta: CGSize, originalRect: NSRect) -> Bool {
        var newRect = originalRect.offsetBy(dx: delta.width, dy: delta.height)
        newRect = clampedForMove(newRect)
        guard newRect != selectionRect else { return false }
        selectionRect = newRect
        state = .selected
        delegate?.selectionDidChange(rect: newRect, inView: self)
        needsDisplay = true
        return true
    }

    /// Mirror of `mouseUp`'s `.move` finalize: notify the delegate that the
    /// selection rect's final position is committed.
    func finalizeExternalDrag() {
        if let rect = selectionRect {
            delegate?.selectionDidComplete(rect: rect, inView: self, isWindowSelection: false, windowID: nil)
        }
    }

    /// Resize the selection rect using a handle drag driven by an overlay
    /// (e.g. `SelectionChromeOverlay`) rather than the SelectionView's own
    /// mouse handling. Mirrors `mouseDragged`'s `.resize` branch.
    func resizeByExternalDrag(handle: HandlePosition, originalRect: NSRect, currentPoint: NSPoint) {
        let newRect = SelectionView.resizedRect(
            from: originalRect,
            handle: handle,
            currentPoint: currentPoint,
            aspectRatio: aspectRatio,
            bounds: selectionAdjustmentBounds ?? bounds
        )
        selectionRect = newRect
        state = .selected
        delegate?.selectionDidChange(rect: newRect, inView: self)
        needsDisplay = true
    }

    /// Mirror of `mouseUp`'s `.resize` finalize.
    func finalizeExternalResize() {
        if let rect = selectionRect {
            delegate?.selectionDidComplete(rect: rect, inView: self, isWindowSelection: false, windowID: nil)
        }
    }

    // MARK: - Cursors

    /// Registers the initial crosshair and the selected frame's directional
    /// resize cursors. Explicit mouse-event updates below mirror these rects
    /// so drag events cannot fall back to the initial crosshair.
    /// OverlayWindowController activates capcap before invalidating cursor
    /// rects, because AppKit cursor ownership is scoped to the frontmost app.
    override func resetCursorRects() {
        super.resetCursorRects()
        if state == .idle, !selectionLocked {
            addCursorRect(bounds, cursor: .crosshair)
        } else if state == .selected,
                  selectionInteractionEnabled,
                  let rect = selectionRect {
            let positions = SelectionView.handlePositions(for: rect)
            for (index, handle) in HandlePosition.allCases.enumerated() {
                let position = positions[index]
                let cursorRect = NSRect(
                    x: position.x - handleHitSize / 2,
                    y: position.y - handleHitSize / 2,
                    width: handleHitSize,
                    height: handleHitSize
                ).intersection(bounds)
                if !cursorRect.isNull {
                    addCursorRect(
                        cursorRect,
                        cursor: SelectionView.cursorForHandle(handle)
                    )
                }
            }
        }
    }

    /// Tells WindowServer to re-evaluate cursor rects for this view.
    /// Call after state changes that affect which cursor should appear.
    func refreshCursorRects() {
        window?.invalidateCursorRects(for: self)
    }

    /// 让画布、遮罩和边框用同一套命中规则，缩放点始终优先于移动手势。
    func frameTarget(at point: NSPoint) -> FrameTarget? {
        guard state == .selected, selectionInteractionEnabled, let rect = selectionRect else { return nil }
        if let handle = hitTestHandle(point: point, rect: rect) {
            return .resize(handle)
        }
        guard allowsFrameMove else { return nil }
        // 虚线绘制在选区外侧 1 点，向两侧各放宽 4 点，连同虚线间隙都可拖动。
        let onBorder = rect.insetBy(dx: -5, dy: -5).contains(point)
            && !rect.insetBy(dx: 3, dy: 3).contains(point)
        return onBorder || (spaceMoveActive && rect.contains(point)) ? .move : nil
    }

    @discardableResult
    func setFrameCursorIfNeeded(at point: NSPoint, from sourceView: NSView) -> Bool {
        if isDraggingFrame {
            NSCursor.closedHand.set()
            return true
        }
        switch frameTarget(at: convert(point, from: sourceView)) {
        case .resize(let handle): Self.setCursorForHandle(handle)
        case .move: NSCursor.openHand.set()
        case nil: return false
        }
        return true
    }

    // MARK: - Mouse Events

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        updateCursor(at: point)
        if shouldConfirmFromSelectionDoubleClick(event: event, point: point) {
            dragAction = .none
            delegate?.selectionDidDoubleClickInsideSelection(inView: self)
            return
        }
        if shouldSuspendFromMaskDoubleClick(event: event, point: point) {
            dragAction = .none
            delegate?.selectionMaskDidDoubleClick(inView: self)
            return
        }

        guard selectionInteractionEnabled else {
            dragAction = .none
            return
        }

        // On a highlighted target: defer confirmation until mouseUp.
        // If the user drags past the threshold, fall through to free-form drawing.
        if state == .idle, let target = hoverTarget {
            pendingTarget = target
            hoverTarget = nil
            cancelElementHoverProbe()
            selectionOrigin = point
            dragStart = point
            selectionRect = NSRect(origin: point, size: .zero)
            state = .drawing
            dragAction = .drawNew
            delegate?.selectionDidStart(reason: .newSelection)
            needsDisplay = true
            return
        }

        if let rect = selectionRect, state == .selected {
            // Check control points first
            if let handle = hitTestHandle(point: point, rect: rect) {
                dragAction = .resize(handle)
                dragStart = point
                dragOriginalRect = rect
                SelectionView.setCursorForHandle(handle)
                delegate?.selectionDidStart(reason: .existingSelectionAdjustment)
                return
            }
            // Check inside selection for move
            if rect.contains(point) {
                if annotationToolActive {
                    // Let canvas handle it
                    return
                }
                dragAction = .move
                dragStart = point
                dragOriginalRect = rect
                NSCursor.arrow.set()
                delegate?.selectionDidStart(reason: .existingSelectionAdjustment)
                return
            }
            // Click outside selection — if locked (editor active), ignore
            if selectionLocked {
                dragAction = .none
                return
            }
        }

        // Start drawing new selection
        selectionOrigin = point
        selectionRect = NSRect(origin: point, size: .zero)
        state = .drawing
        dragAction = .drawNew
        delegate?.selectionDidStart(reason: .newSelection)
        needsDisplay = true
    }

    private func shouldSuspendFromMaskDoubleClick(event: NSEvent, point: NSPoint) -> Bool {
        guard event.clickCount >= 2,
              state == .selected,
              selectionLocked,
              let rect = selectionRect
        else { return false }
        return !rect.contains(point)
    }

    private func shouldConfirmFromSelectionDoubleClick(event: NSEvent, point: NSPoint) -> Bool {
        guard event.clickCount >= 2,
              state == .selected,
              selectionLocked,
              selectionInteractionEnabled,
              let rect = selectionRect
        else { return false }
        return rect.contains(point)
    }

    override func mouseDragged(with event: NSEvent) {
        guard selectionInteractionEnabled else { return }
        let point = convert(event.locationInWindow, from: nil)

        switch dragAction {
        case .drawNew:
            NSCursor.crosshair.set()
            // If still within click threshold, keep the pending target alive
            if pendingTarget != nil {
                let dx = abs(point.x - dragStart.x)
                let dy = abs(point.y - dragStart.y)
                if dx < targetClickThreshold && dy < targetClickThreshold {
                    return  // no visual update yet — wait for more movement or mouseUp
                }
                // Drag exceeded threshold → discard target snap, proceed with free draw
                pendingTarget = nil
            }
            selectionRect = SelectionView.dragRect(
                from: selectionOrigin,
                to: point,
                aspectRatio: aspectRatio,
                bounds: bounds
            )
            needsDisplay = true

        case .move:
            NSCursor.arrow.set()
            guard let _ = selectionRect else { return }
            let dx = point.x - dragStart.x
            let dy = point.y - dragStart.y
            var newRect = dragOriginalRect.offsetBy(dx: dx, dy: dy)
            newRect = clampedForMove(newRect)
            selectionRect = newRect
            delegate?.selectionDidChange(rect: newRect, inView: self)
            needsDisplay = true

        case .resize(let handle):
            SelectionView.setCursorForHandle(handle)
            let newRect = SelectionView.resizedRect(
                from: dragOriginalRect,
                handle: handle,
                currentPoint: point,
                aspectRatio: aspectRatio,
                bounds: selectionAdjustmentBounds ?? bounds
            )
            selectionRect = newRect
            delegate?.selectionDidChange(rect: newRect, inView: self)
            needsDisplay = true

        case .none:
            break
        }
    }

    private func clampedForMove(_ rect: NSRect) -> NSRect {
        let adjustmentBounds = selectionAdjustmentBounds ?? bounds
        var result = rect
        result.origin.x = max(
            adjustmentBounds.minX,
            min(adjustmentBounds.maxX - result.width, result.origin.x)
        )
        result.origin.y = max(
            adjustmentBounds.minY,
            min(adjustmentBounds.maxY - result.height, result.origin.y)
        )
        return result
    }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard selectionInteractionEnabled else {
            dragAction = .none
            NSCursor.arrow.set()
            return
        }
        defer {
            dragAction = .none
            refreshCursorRects()
            updateCursor(at: point)
        }

        switch dragAction {
        case .drawNew:
            // Click without drag → confirm the pending target selection
            if let target = pendingTarget {
                pendingTarget = nil
                selectionRect = target.captureRect
                state = .selected
                delegate?.selectionDidComplete(
                    rect: target.captureRect,
                    inView: self,
                    isWindowSelection: target.isWindowSelection,
                    windowID: target.windowID
                )
                needsDisplay = true
                return
            }
            guard let rect = selectionRect, rect.width >= 5, rect.height >= 5 else {
                selectionRect = nil
                state = .idle
                needsDisplay = true
                return
            }
            state = .selected
            delegate?.selectionDidComplete(rect: rect, inView: self, isWindowSelection: false, windowID: nil)
            needsDisplay = true

        case .move, .resize:
            if let rect = selectionRect {
                delegate?.selectionDidComplete(rect: rect, inView: self, isWindowSelection: false, windowID: nil)
            }
            needsDisplay = true

        case .none:
            break
        }
    }

    /// Confirm the highlighted element/window from a right-click without
    /// requiring a left-button mouseUp.
    @discardableResult
    func confirmHoveredTargetIfAvailable() -> Bool {
        guard selectionInteractionEnabled, state == .idle, !selectionLocked,
              let target = hoverTarget else { return false }
        hoverTarget = nil
        cancelElementHoverProbe()
        delegate?.selectionDidStart(reason: .newSelection)
        selectionRect = target.captureRect
        state = .selected
        delegate?.selectionDidComplete(
            rect: target.captureRect,
            inView: self,
            isWindowSelection: target.isWindowSelection,
            windowID: target.windowID
        )
        needsDisplay = true
        return true
    }

    override func mouseMoved(with event: NSEvent) {
        guard selectionInteractionEnabled else { return }
        let point = convert(event.locationInWindow, from: nil)

        // In idle state, detect windows or UI elements under cursor for hover highlight
        if state == .idle && !selectionLocked {
            // capcap may lose activation over time, which causes WindowServer
            // to ignore the crosshair cursor rect registered in resetCursorRects.
            // Re-activate on every mouse-move so the cursor stays crosshair.
            if mayActivateAppForCursor && !NSApp.isActive {
                NSApp.activate(ignoringOtherApps: true)
            }
            NSCursor.crosshair.set()
            guard let window, let screen = window.screen else {
                clearHover()
                return
            }
            let windowPoint = convert(point, to: nil)
            let screenPoint = window.convertPoint(toScreen: windowPoint)
            updateHover(screenPoint: screenPoint, viewPoint: point, screen: screen)
            // 放大镜随鼠标移动，同一窗口内也要重新计算尺寸提示的避让位置
            if hoverTarget != nil { needsDisplay = true }
        } else {
            updateCursor(at: point)
        }
    }

    override func mouseEntered(with event: NSEvent) {
        guard selectionInteractionEnabled else { return }
        updateCursor(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        guard state == .idle, !selectionLocked else { return }
        clearHover()
    }

    private func updateCursor(at point: NSPoint) {
        guard selectionInteractionEnabled else {
            NSCursor.arrow.set()
            return
        }

        if setFrameCursorIfNeeded(at: point, from: self) {
            return
        }
        if state == .idle, !selectionLocked {
            NSCursor.crosshair.set()
        } else if state == .drawing {
            NSCursor.crosshair.set()
        } else {
            NSCursor.arrow.set()
        }
    }

    // MARK: - Hover Detection

    private func updateHover(screenPoint: NSPoint, viewPoint: NSPoint, screen: NSScreen) {
        guard let detector = windowDetector else {
            clearHover()
            return
        }
        guard viewPoint.x >= bounds.minX, viewPoint.x <= bounds.maxX,
              viewPoint.y >= bounds.minY, viewPoint.y <= bounds.maxY else {
            clearHover()
            return
        }

        let cgPoint = Self.cgPoint(fromScreenPoint: screenPoint)
        let detectedWindow = detector.windowAt(cgPoint: cgPoint)
        let fallback = detectedWindow.flatMap {
            makeWindowHoverTarget($0, screen: screen)
        }

        switch detectionMode {
        case .window:
            cancelElementHoverProbe()
            applyHoverTarget(fallback)
        case .element:
            // Keep the current element highlight while moving within the same
            // window so it does not flicker back to the window on every move.
            if let current = hoverTarget, current.isElement,
               let detectedWindow,
               current.containerWindowID == detectedWindow.windowID {
                // Keep current target until the element probe resolves.
            } else {
                applyHoverTarget(fallback)
            }
            guard let detectedWindow else {
                cancelElementHoverProbe()
                return
            }
            scheduleElementHoverProbe(
                cgPoint: cgPoint,
                screen: screen,
                detectedWindow: detectedWindow,
                fallback: fallback
            )
        }
    }

    private func makeWindowHoverTarget(
        _ detected: DetectedWindow,
        screen: NSScreen
    ) -> HoverTarget? {
        let viewRect = Self.viewRect(fromCGFrame: detected.frame, screen: screen)
        let clamped = viewRect.intersection(bounds)
        guard !clamped.isNull, clamped.width > 1, clamped.height > 1 else { return nil }
        return HoverTarget(
            highlightRect: clamped,
            captureRect: viewRect,
            detectedWindow: detected,
            containerWindowID: detected.windowID
        )
    }

    private func makeElementHoverTarget(
        _ element: DetectedUIElement,
        screenFrame: NSRect,
        containerWindowID: CGWindowID
    ) -> HoverTarget? {
        let viewRect = Self.viewRect(fromCGFrame: element.frame, screenFrame: screenFrame)
        let clamped = viewRect.intersection(bounds)
        guard !clamped.isNull, clamped.width > 1, clamped.height > 1 else { return nil }
        return HoverTarget(
            highlightRect: clamped,
            captureRect: clamped,
            detectedWindow: nil,
            containerWindowID: containerWindowID
        )
    }

    private func applyHoverTarget(_ target: HoverTarget?) {
        guard hoverTarget != target else { return }
        let previousWindow = hoverTarget?.detectedWindow
        hoverTarget = target
        let currentWindow = target?.detectedWindow
        if previousWindow != currentWindow {
            delegate?.selectionDidHoverWindow(currentWindow)
        }
        needsDisplay = true
    }

    private func clearHover() {
        cancelElementHoverProbe()
        applyHoverTarget(nil)
    }

    private func scheduleElementHoverProbe(
        cgPoint: CGPoint,
        screen: NSScreen,
        detectedWindow: DetectedWindow,
        fallback: HoverTarget?
    ) {
        hoverProbeWorkItem?.cancel()
        pendingHoverQuery = nil
        hoverProbeGeneration += 1
        let generation = hoverProbeGeneration
        let query = HoverQuery(
            generation: generation,
            cgPoint: cgPoint,
            screenFrame: screen.frame,
            windowID: detectedWindow.windowID,
            windowFrame: detectedWindow.frame,
            ownerPID: detectedWindow.ownerPID,
            fallback: fallback
        )

        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.hoverProbeGeneration == generation else { return }
            self.hoverProbeWorkItem = nil
            self.enqueueElementHoverQuery(query)
        }
        hoverProbeWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04, execute: workItem)
    }

    private func enqueueElementHoverQuery(_ query: HoverQuery) {
        guard state == .idle, !selectionLocked, detectionMode == .element else { return }
        if hoverQueryInFlight {
            pendingHoverQuery = query
            return
        }
        startElementHoverQuery(query)
    }

    private func startElementHoverQuery(_ query: HoverQuery) {
        hoverQueryInFlight = true
        hoverQueryQueue.async { [weak self] in
            let element = AccessibilityElementDetector.element(
                at: query.cgPoint,
                ownerPID: query.ownerPID,
                within: query.windowFrame
            )
            DispatchQueue.main.async {
                self?.finishElementHoverQuery(element, query: query)
            }
        }
    }

    private func finishElementHoverQuery(
        _ element: DetectedUIElement?,
        query: HoverQuery
    ) {
        hoverQueryInFlight = false
        if let pending = pendingHoverQuery {
            pendingHoverQuery = nil
            if pending.generation == hoverProbeGeneration {
                startElementHoverQuery(pending)
            }
        }
        guard query.generation == hoverProbeGeneration,
              state == .idle, !selectionLocked, detectionMode == .element,
              window?.screen != nil else { return }
        if let element,
           let target = makeElementHoverTarget(
               element,
               screenFrame: query.screenFrame,
               containerWindowID: query.windowID
           ) {
            applyHoverTarget(target)
        } else {
            applyHoverTarget(query.fallback)
        }
    }

    private func cancelElementHoverProbe() {
        hoverProbeWorkItem?.cancel()
        hoverProbeWorkItem = nil
        hoverProbeGeneration += 1
        pendingHoverQuery = nil
    }

    private static func cgPoint(fromScreenPoint screenPoint: NSPoint) -> CGPoint {
        let primaryHeight = NSScreen.screens[0].frame.height
        return CGPoint(x: screenPoint.x, y: primaryHeight - screenPoint.y)
    }

    private static func viewRect(fromCGFrame frame: CGRect, screen: NSScreen) -> NSRect {
        viewRect(fromCGFrame: frame, screenFrame: screen.frame)
    }

    private static func viewRect(fromCGFrame frame: CGRect, screenFrame: NSRect) -> NSRect {
        let primaryHeight = NSScreen.screens[0].frame.height
        let appKitY = primaryHeight - frame.origin.y - frame.height
        return NSRect(
            x: frame.origin.x - screenFrame.origin.x,
            y: appKitY - screenFrame.origin.y,
            width: frame.width,
            height: frame.height
        )
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        defer {
            reportFirstDrawIfNeeded()
            scheduleFirstFramePresentationIfNeeded()
        }

        // Draw pre-captured screen snapshot as background so transient
        // menus/popups remain visible even after they dismiss.
        // Skip during scroll capture so live scrolling content shows through.
        if let snapshot = backgroundSnapshot, !scrollCaptureActive {
            snapshot.draw(in: bounds)
        }

        // Hover highlight for window detection (idle state, before any click)
        if state == .idle, let hoverRect = hoverTarget?.highlightRect {
            // Dark overlay with cutout (even-odd fill preserves snapshot underneath)
            let path = CGMutablePath()
            path.addRect(bounds)
            path.addRect(hoverRect)
            context.setFillColor(NSColor.black.withAlphaComponent(dimmingOverlayAlpha).cgColor)
            context.addPath(path)
            context.fillPath(using: .evenOdd)
            // Solid accent border
            context.setStrokeColor(accentColor.cgColor)
            context.setLineWidth(borderWidth + 1)
            context.stroke(hoverRect.insetBy(dx: -1.5, dy: -1.5))
            // Size label
            drawSizeLabel(context: context, rect: hoverRect)
            return
        }

        // In idle state with no selection, just show the snapshot (already drawn above)
        guard let rect = selectionRect, (state == .drawing || state == .selected),
              rect.width > 0 || rect.height > 0 else {
            return
        }

        // Dark overlay with cutout (even-odd fill preserves snapshot underneath).
        // During scroll capture, enlarge the cutout by 0.5pt so anti-aliasing
        // at the cutout edge falls outside the captured rect instead of
        // darkening its first pixel — otherwise every frame's bottom edge
        // leaves a gray line at each stitch seam.
        let path = CGMutablePath()
        path.addRect(bounds)
        let cutoutRect = scrollCaptureActive ? rect.insetBy(dx: -0.5, dy: -0.5) : rect
        path.addRect(cutoutRect)
        context.setFillColor(NSColor.black.withAlphaComponent(dimmingOverlayAlpha).cgColor)
        context.addPath(path)
        context.fillPath(using: .evenOdd)

        // Draw border — solid red during scroll capture, green dashed otherwise
        if scrollCaptureActive {
            // ScreenCaptureKit sees the overlay panel, so any stroke pixels
            // inside `rect` bleed into every captured frame and produce thin
            // red lines at the left/right edges and at each stitch seam.
            // Inset enough that the stroke (and its anti-aliased fringe) sits
            // entirely outside the captured rect.
            let strokeWidth: CGFloat = borderWidth + 1
            let outerInset = -(strokeWidth / 2 + 1)
            context.setStrokeColor(NSColor.systemRed.cgColor)
            context.setLineWidth(strokeWidth)
            context.stroke(rect.insetBy(dx: outerInset, dy: outerInset))
        } else {
            Self.drawSelectionBorder(context: context, rect: rect.insetBy(dx: -1, dy: -1))
        }

        if state == .selected && selectionInteractionEnabled {
            // Draw 8 control handles
            drawHandles(context: context, rect: rect)
        }
        // 拖选时复用同一尺寸提示，保留鼠标移动已经触发的逐帧重绘
        if state == .drawing || (state == .selected && selectionInteractionEnabled) {
            drawSizeLabel(context: context, rect: rect,
                          text: state == .selected ? selectionSizeLabelOverride : nil)
        } else if state == .selected, let selectionSizeLabelOverride {
            drawSizeLabel(context: context, rect: rect, text: selectionSizeLabelOverride)
        }
    }

    private func reportFirstDrawIfNeeded() {
        guard !didReportFirstDraw else { return }
        didReportFirstDraw = true
        onFirstDrawCompleted?()
        onFirstDrawCompleted = nil
    }

    private func scheduleFirstFramePresentationIfNeeded() {
        guard !didScheduleFirstFramePresentation else { return }
        didScheduleFirstFramePresentation = true

        // draw(_:) only proves AppKit prepared the backing store. Waiting for
        // the next display refresh also captures the render-to-display gap.
        let displayLink = displayLink(
            target: self,
            selector: #selector(firstFrameDisplayLinkDidFire(_:))
        )
        firstFrameDisplayLink = displayLink
        displayLink.add(to: .main, forMode: .common)
    }

    @objc private func firstFrameDisplayLinkDidFire(_ displayLink: CADisplayLink) {
        displayLink.invalidate()
        firstFrameDisplayLink = nil
        onFirstFramePresented?()
        onFirstFramePresented = nil
    }

    private func drawHandles(context: CGContext, rect: NSRect) {
        Self.drawSelectionHandles(context: context, rects: Self.handlePositions(for: rect).map {
            NSRect(x: $0.x - Self.selectionHandleSize / 2, y: $0.y - Self.selectionHandleSize / 2,
                   width: Self.selectionHandleSize, height: Self.selectionHandleSize)
        })
    }

    /// 截图与图片裁剪共用同一边框样式，裁剪仅切换为实线
    static func drawSelectionBorder(context: CGContext, rect: NSRect, dashed: Bool = true) {
        context.saveGState()
        defer { context.restoreGState() }
        context.setStrokeColor(selectionColor.cgColor)
        context.setLineWidth(2)
        context.setLineDash(phase: 0, lengths: dashed ? [6, 4] : [])
        context.stroke(rect)
    }

    static func drawSelectionHandles(context: CGContext, rects: [NSRect]) {
        context.saveGState()
        defer { context.restoreGState() }
        context.setFillColor(selectionColor.cgColor)
        for rect in rects {
            context.fillEllipse(in: rect)
        }
    }

    func drawSizeLabel(context: CGContext, rect: NSRect, text: String? = nil) {
        let text = text ?? "\(Int(rect.width)) x \(Int(rect.height))"
        let attrs: [NSAttributedString.Key: Any] = [
            .foregroundColor: NSColor.white,
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        ]
        let size = text.size(withAttributes: attrs)
        var obstacles = sizeLabelAvoidanceRects
        if let window {
            // 浮窗使用屏幕坐标，转换到当前显示器的选区坐标后再参与避让
            obstacles += NSApp.windows.filter {
                $0.isVisible && ($0 is CursorChipWindow || $0 is MagnifierLensPanelWindow || $0 is ToolTipWindow)
            }.map { convert(window.convertFromScreen($0.frame), from: nil) }
        }
        guard let labelRect = Self.sizeLabelRect(
            for: rect, size: NSSize(width: ceil(size.width) + 8, height: ceil(size.height) + 4),
            in: bounds, avoiding: obstacles
        ) else { return }

        // Draw background
        context.setFillColor(NSColor.black.withAlphaComponent(0.6).cgColor)
        let bgPath = CGPath(roundedRect: labelRect, cornerWidth: 3, cornerHeight: 3, transform: nil)
        context.addPath(bgPath)
        context.fillPath()

        // Draw text
        let textOrigin = NSPoint(x: labelRect.origin.x + 4, y: labelRect.origin.y + 2)
        text.draw(at: textOrigin, withAttributes: attrs)
    }

    static func sizeLabelRect(
        for rect: NSRect, size: NSSize, in bounds: NSRect, avoiding obstacles: [NSRect] = []
    ) -> NSRect? {
        let gap: CGFloat = 8
        let safe = bounds.insetBy(dx: 4, dy: 4)
        guard size.width > 0, size.height > 0,
              size.width <= safe.width, size.height <= safe.height else { return nil }
        let blocked = obstacles.map { $0.insetBy(dx: -4, dy: -4) }
        let left = rect.minX
        let right = rect.maxX - size.width
        let above = rect.maxY + gap
        let below = rect.minY - size.height - gap
        var origins = [
            NSPoint(x: left, y: above), NSPoint(x: right, y: above),
            NSPoint(x: left, y: below), NSPoint(x: right, y: below),
            NSPoint(x: rect.minX - size.width - gap, y: rect.maxY - size.height),
            NSPoint(x: rect.maxX + gap, y: rect.maxY - size.height)
        ]
        let xs = [left, right, safe.minX, safe.maxX - size.width]
            + blocked.flatMap { [$0.minX - size.width - gap, $0.maxX + gap] }
        let ys = [above, below, safe.maxY - size.height, safe.minY]
            + blocked.flatMap { [$0.minY - size.height - gap, $0.maxY + gap] }
        origins += ys.flatMap { y in xs.map { NSPoint(x: $0, y: y) } }

        var best: NSRect?
        var leastObstruction = CGFloat.infinity
        var leastSelectionOverlap = CGFloat.infinity
        for origin in origins {
            let candidate = NSRect(x: max(safe.minX, min(origin.x, safe.maxX - size.width)),
                                   y: max(safe.minY, min(origin.y, safe.maxY - size.height)),
                                   width: size.width, height: size.height)
            let obstruction = blocked.reduce(CGFloat.zero) { area, obstacle in
                let overlap = candidate.intersection(obstacle)
                return area + (overlap.isNull ? 0 : overlap.width * overlap.height)
            }
            let overlap = candidate.intersection(rect)
            let selectionOverlap = overlap.isNull ? 0 : overlap.width * overlap.height
            // 优先避开操作区；仅在满屏等没有外侧空间的情况下覆盖最少的选区内容
            if obstruction < leastObstruction
                || (obstruction == leastObstruction && selectionOverlap < leastSelectionOverlap) {
                best = candidate
                leastObstruction = obstruction
                leastSelectionOverlap = selectionOverlap
            }
            if obstruction == 0 && selectionOverlap == 0 { break }
        }
        return best
    }

    // MARK: - Handle Positions

    static func handlePositions(for rect: NSRect) -> [NSPoint] {
        let minX = rect.minX, midX = rect.midX, maxX = rect.maxX
        let minY = rect.minY, midY = rect.midY, maxY = rect.maxY
        return [
            NSPoint(x: minX, y: maxY),  // topLeft
            NSPoint(x: maxX, y: maxY),  // topRight
            NSPoint(x: minX, y: minY),  // bottomLeft
            NSPoint(x: maxX, y: minY),  // bottomRight
            NSPoint(x: midX, y: maxY),  // topCenter
            NSPoint(x: midX, y: minY),  // bottomCenter
            NSPoint(x: minX, y: midY),  // leftCenter
            NSPoint(x: maxX, y: midY),  // rightCenter
        ]
    }

    static func hitTestHandle(point: NSPoint, rect: NSRect, hitSize: CGFloat) -> HandlePosition? {
        let positions = handlePositions(for: rect)
        let handles = HandlePosition.allCases
        for (i, pos) in positions.enumerated() {
            let hitRect = NSRect(
                x: pos.x - hitSize / 2,
                y: pos.y - hitSize / 2,
                width: hitSize,
                height: hitSize
            )
            if hitRect.contains(point) {
                return handles[i]
            }
        }
        return nil
    }

    private func hitTestHandle(point: NSPoint, rect: NSRect) -> HandlePosition? {
        SelectionView.hitTestHandle(point: point, rect: rect, hitSize: handleHitSize)
    }

    // MARK: - Resize Logic

    private static func dragRect(from origin: NSPoint, to point: NSPoint, aspectRatio: CGFloat?, bounds: NSRect) -> NSRect {
        guard let ratio = normalizedAspectRatio(aspectRatio) else {
            let x = min(origin.x, point.x)
            let y = min(origin.y, point.y)
            let width = abs(point.x - origin.x)
            let height = abs(point.y - origin.y)
            return NSRect(x: x, y: y, width: width, height: height)
        }

        let dx = point.x - origin.x
        let dy = point.y - origin.y
        let unconstrainedWidth = abs(dx)
        let unconstrainedHeight = abs(dy)
        let constrainedWidth = max(unconstrainedWidth, unconstrainedHeight * ratio)
        let constrainedHeight = constrainedWidth / ratio
        let maxWidth = dx < 0 ? origin.x - bounds.minX : bounds.maxX - origin.x
        let maxHeight = dy < 0 ? origin.y - bounds.minY : bounds.maxY - origin.y
        let size = fittedAspectSize(
            CGSize(width: constrainedWidth, height: constrainedHeight),
            aspectRatio: ratio,
            maximumWidth: maxWidth,
            maximumHeight: maxHeight
        )
        let signedWidth = dx < 0 ? -size.width : size.width
        let signedHeight = dy < 0 ? -size.height : size.height
        let maxX = origin.x + signedWidth
        let maxY = origin.y + signedHeight

        return NSRect(
            x: min(origin.x, maxX),
            y: min(origin.y, maxY),
            width: abs(signedWidth),
            height: abs(signedHeight)
        )
    }

    static func resizedRect(
        from original: NSRect,
        handle: HandlePosition,
        currentPoint: NSPoint,
        aspectRatio: CGFloat? = nil,
        bounds: NSRect
    ) -> NSRect {
        let minimumSize: CGFloat = 5
        let boundedPoint = NSPoint(
            x: max(bounds.minX, min(bounds.maxX, currentPoint.x)),
            y: max(bounds.minY, min(bounds.maxY, currentPoint.y))
        )
        var minX = original.minX
        var minY = original.minY
        var maxX = original.maxX
        var maxY = original.maxY

        switch handle {
        case .topLeft:
            minX = min(boundedPoint.x, maxX - minimumSize)
            maxY = max(boundedPoint.y, minY + minimumSize)
        case .topRight:
            maxX = max(boundedPoint.x, minX + minimumSize)
            maxY = max(boundedPoint.y, minY + minimumSize)
        case .bottomLeft:
            minX = min(boundedPoint.x, maxX - minimumSize)
            minY = min(boundedPoint.y, maxY - minimumSize)
        case .bottomRight:
            maxX = max(boundedPoint.x, minX + minimumSize)
            minY = min(boundedPoint.y, maxY - minimumSize)
        case .topCenter:
            maxY = max(boundedPoint.y, minY + minimumSize)
        case .bottomCenter:
            minY = min(boundedPoint.y, maxY - minimumSize)
        case .leftCenter:
            minX = min(boundedPoint.x, maxX - minimumSize)
        case .rightCenter:
            maxX = max(boundedPoint.x, minX + minimumSize)
        }

        let unconstrained = NSRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        guard let ratio = normalizedAspectRatio(aspectRatio) else { return unconstrained }
        return aspectLockedRect(
            from: unconstrained,
            original: original,
            handle: handle,
            aspectRatio: ratio,
            minimumSize: minimumSize,
            bounds: bounds
        )
    }

    private static func normalizedAspectRatio(_ aspectRatio: CGFloat?) -> CGFloat? {
        guard let aspectRatio, aspectRatio > 0, aspectRatio.isFinite else { return nil }
        return aspectRatio
    }

    private static func aspectLockedRect(
        from unconstrained: NSRect,
        original: NSRect,
        handle: HandlePosition,
        aspectRatio: CGFloat,
        minimumSize: CGFloat,
        bounds: NSRect
    ) -> NSRect {
        switch handle {
        case .topLeft:
            let size = fittedAspectSize(
                aspectSize(
                    fittingWidth: unconstrained.width,
                    height: unconstrained.height,
                    aspectRatio: aspectRatio,
                    minimumSize: minimumSize
                ),
                aspectRatio: aspectRatio,
                maximumWidth: original.maxX - bounds.minX,
                maximumHeight: bounds.maxY - original.minY
            )
            return NSRect(x: original.maxX - size.width, y: original.minY, width: size.width, height: size.height)
        case .topRight:
            let size = fittedAspectSize(
                aspectSize(
                    fittingWidth: unconstrained.width,
                    height: unconstrained.height,
                    aspectRatio: aspectRatio,
                    minimumSize: minimumSize
                ),
                aspectRatio: aspectRatio,
                maximumWidth: bounds.maxX - original.minX,
                maximumHeight: bounds.maxY - original.minY
            )
            return NSRect(x: original.minX, y: original.minY, width: size.width, height: size.height)
        case .bottomLeft:
            let size = fittedAspectSize(
                aspectSize(
                    fittingWidth: unconstrained.width,
                    height: unconstrained.height,
                    aspectRatio: aspectRatio,
                    minimumSize: minimumSize
                ),
                aspectRatio: aspectRatio,
                maximumWidth: original.maxX - bounds.minX,
                maximumHeight: original.maxY - bounds.minY
            )
            return NSRect(x: original.maxX - size.width, y: original.maxY - size.height, width: size.width, height: size.height)
        case .bottomRight:
            let size = fittedAspectSize(
                aspectSize(
                    fittingWidth: unconstrained.width,
                    height: unconstrained.height,
                    aspectRatio: aspectRatio,
                    minimumSize: minimumSize
                ),
                aspectRatio: aspectRatio,
                maximumWidth: bounds.maxX - original.minX,
                maximumHeight: original.maxY - bounds.minY
            )
            return NSRect(x: original.minX, y: original.maxY - size.height, width: size.width, height: size.height)
        case .topCenter:
            let size = fittedAspectSize(
                aspectSize(
                    fromHeight: unconstrained.height,
                    aspectRatio: aspectRatio,
                    minimumSize: minimumSize
                ),
                aspectRatio: aspectRatio,
                maximumWidth: symmetricMaximumLength(around: original.midX, lowerBound: bounds.minX, upperBound: bounds.maxX),
                maximumHeight: bounds.maxY - original.minY
            )
            return NSRect(x: original.midX - size.width / 2, y: original.minY, width: size.width, height: size.height)
        case .bottomCenter:
            let size = fittedAspectSize(
                aspectSize(
                    fromHeight: unconstrained.height,
                    aspectRatio: aspectRatio,
                    minimumSize: minimumSize
                ),
                aspectRatio: aspectRatio,
                maximumWidth: symmetricMaximumLength(around: original.midX, lowerBound: bounds.minX, upperBound: bounds.maxX),
                maximumHeight: original.maxY - bounds.minY
            )
            return NSRect(x: original.midX - size.width / 2, y: original.maxY - size.height, width: size.width, height: size.height)
        case .leftCenter:
            let size = fittedAspectSize(
                aspectSize(
                    fromWidth: unconstrained.width,
                    aspectRatio: aspectRatio,
                    minimumSize: minimumSize
                ),
                aspectRatio: aspectRatio,
                maximumWidth: original.maxX - bounds.minX,
                maximumHeight: symmetricMaximumLength(around: original.midY, lowerBound: bounds.minY, upperBound: bounds.maxY)
            )
            return NSRect(x: original.maxX - size.width, y: original.midY - size.height / 2, width: size.width, height: size.height)
        case .rightCenter:
            let size = fittedAspectSize(
                aspectSize(
                    fromWidth: unconstrained.width,
                    aspectRatio: aspectRatio,
                    minimumSize: minimumSize
                ),
                aspectRatio: aspectRatio,
                maximumWidth: bounds.maxX - original.minX,
                maximumHeight: symmetricMaximumLength(around: original.midY, lowerBound: bounds.minY, upperBound: bounds.maxY)
            )
            return NSRect(x: original.minX, y: original.midY - size.height / 2, width: size.width, height: size.height)
        }
    }

    private static func fittedAspectSize(
        _ size: CGSize,
        aspectRatio: CGFloat,
        maximumWidth: CGFloat,
        maximumHeight: CGFloat
    ) -> CGSize {
        let width = min(size.width, max(0, maximumWidth), max(0, maximumHeight) * aspectRatio)
        return CGSize(width: width, height: width / aspectRatio)
    }

    private static func symmetricMaximumLength(around center: CGFloat, lowerBound: CGFloat, upperBound: CGFloat) -> CGFloat {
        2 * max(0, min(center - lowerBound, upperBound - center))
    }

    private static func aspectSize(
        fittingWidth width: CGFloat,
        height: CGFloat,
        aspectRatio: CGFloat,
        minimumSize: CGFloat
    ) -> CGSize {
        var constrainedWidth = max(width, height * aspectRatio, minimumSize)
        var constrainedHeight = constrainedWidth / aspectRatio
        if constrainedHeight < minimumSize {
            constrainedHeight = minimumSize
            constrainedWidth = constrainedHeight * aspectRatio
        }
        return CGSize(width: constrainedWidth, height: constrainedHeight)
    }

    private static func aspectSize(
        fromHeight height: CGFloat,
        aspectRatio: CGFloat,
        minimumSize: CGFloat
    ) -> CGSize {
        var constrainedHeight = max(height, minimumSize)
        var constrainedWidth = constrainedHeight * aspectRatio
        if constrainedWidth < minimumSize {
            constrainedWidth = minimumSize
            constrainedHeight = constrainedWidth / aspectRatio
        }
        return CGSize(width: constrainedWidth, height: constrainedHeight)
    }

    private static func aspectSize(
        fromWidth width: CGFloat,
        aspectRatio: CGFloat,
        minimumSize: CGFloat
    ) -> CGSize {
        var constrainedWidth = max(width, minimumSize)
        var constrainedHeight = constrainedWidth / aspectRatio
        if constrainedHeight < minimumSize {
            constrainedHeight = minimumSize
            constrainedWidth = constrainedHeight * aspectRatio
        }
        return CGSize(width: constrainedWidth, height: constrainedHeight)
    }

    // MARK: - Cursor

    static func cursorForHandle(_ handle: HandlePosition) -> NSCursor {
        switch handle {
        case .topLeft:
            return ResizeHandleCursor.frameResizeCursor(for: .topLeft)
        case .topRight:
            return ResizeHandleCursor.frameResizeCursor(for: .topRight)
        case .bottomLeft:
            return ResizeHandleCursor.frameResizeCursor(for: .bottomLeft)
        case .bottomRight:
            return ResizeHandleCursor.frameResizeCursor(for: .bottomRight)
        case .topCenter:
            return ResizeHandleCursor.frameResizeCursor(for: .top)
        case .bottomCenter:
            return ResizeHandleCursor.frameResizeCursor(for: .bottom)
        case .leftCenter:
            return ResizeHandleCursor.frameResizeCursor(for: .left)
        case .rightCenter:
            return ResizeHandleCursor.frameResizeCursor(for: .right)
        }
    }

    static func setCursorForHandle(_ handle: HandlePosition) {
        cursorForHandle(handle).set()
    }

    // MARK: - Configuration

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas {
            removeTrackingArea(area)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .activeAlways, .mouseEnteredAndExited],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
    }
}
