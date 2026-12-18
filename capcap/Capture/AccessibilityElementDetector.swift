import ApplicationServices
import CoreGraphics

enum SelectionDetectionMode: Equatable {
    case element
    case window

    var toggled: SelectionDetectionMode {
        self == .element ? .window : .element
    }
}

struct DetectedUIElement: Equatable, Sendable {
    let frame: CGRect
    let role: String
}

struct AccessibilityElementCandidate: Equatable, Sendable {
    let role: String
    let frame: CGRect?
}

enum AccessibilityElementDetector {
    private static let maximumAncestorDepth = 8
    private static let minimumElementSide: CGFloat = 2
    private static let windowMatchTolerance: CGFloat = 2

    private static let windowRoles: Set<String> = [
        "AXApplication",
        "AXWindow",
        "AXSheet",
    ]

    private static let containerRoles: Set<String> = [
        "AXApplication",
        "AXWindow",
        "AXSheet",
        "AXGroup",
        "AXScrollArea",
        "AXSplitGroup",
        "AXTabGroup",
        "AXList",
        "AXOutline",
        "AXTable",
        "AXToolbar",
        "AXMenuBar",
        "AXMenu",
        "AXLayoutArea",
        "AXWebArea",
    ]

    private static let controlRoles: Set<String> = [
        "AXButton",
        "AXCheckBox",
        "AXRadioButton",
        "AXPopUpButton",
        "AXMenuButton",
        "AXDisclosureTriangle",
        "AXSlider",
        "AXIncrementor",
        "AXTextField",
        "AXTextArea",
        "AXComboBox",
        "AXSearchField",
        "AXColorWell",
        "AXDateField",
        "AXTimeField",
        "AXLink",
        "AXTab",
        "AXMenuItem",
        "AXMenuBarItem",
        "AXDockItem",
        "AXSwitch",
        "AXToggle",
    ]

    private static let leafRoles: Set<String> = [
        "AXStaticText",
        "AXImage",
        "AXUnknown",
    ]

    /// Resolve an AX ancestor chain (leaf first) into a selectable screen region.
    /// The pure chain-based API keeps AX access out of unit tests.
    static func resolve(
        chain: [AccessibilityElementCandidate],
        windowFrame: CGRect
    ) -> DetectedUIElement? {
        guard isUsableRect(windowFrame) else { return nil }

        var selected: DetectedUIElement?
        for (index, candidate) in chain.enumerated() {
            let role = candidate.role
            if windowRoles.contains(role) {
                return selected
            }
            guard let rawFrame = normalizedRect(candidate.frame) else { continue }
            let clipped = rawFrame.intersection(windowFrame)
            guard isUsableRect(clipped) else {
                // The hit belongs to another window or a region outside the
                // target window. Let the caller fall back to the whole window.
                return nil
            }
            if isNearlySameRect(clipped, windowFrame) {
                return nil
            }

            selected = DetectedUIElement(frame: clipped, role: role)

            guard index + 1 < chain.count else { return selected }
            let parent = chain[index + 1]
            guard !windowRoles.contains(parent.role),
                  let parentFrame = normalizedRect(parent.frame),
                  let parentClipped = usableIntersection(parentFrame, windowFrame),
                  !isNearlySameRect(parentClipped, windowFrame),
                  parentClipped.insetBy(dx: -windowMatchTolerance, dy: -windowMatchTolerance)
                      .contains(CGPoint(x: clipped.midX, y: clipped.midY)),
                  shouldClimb(
                      from: candidate,
                      frame: clipped,
                      to: parent,
                      parentFrame: parentClipped
                  ) else {
                return selected
            }
        }
        return selected
    }

    static func element(
        at cgPoint: CGPoint,
        ownerPID: pid_t,
        within windowFrame: CGRect
    ) -> DetectedUIElement? {
        guard AXIsProcessTrusted(), ownerPID > 0,
              cgPoint.x.isFinite, cgPoint.y.isFinite else { return nil }

        let appElement = AXUIElementCreateApplication(ownerPID)
        AXUIElementSetMessagingTimeout(appElement, 0.05)
        var hitElement: AXUIElement?
        guard AXUIElementCopyElementAtPosition(
            appElement,
            Float(cgPoint.x),
            Float(cgPoint.y),
            &hitElement
        ) == .success, var element = hitElement else { return nil }

        let deadline = ProcessInfo.processInfo.systemUptime + 0.18
        var chain: [AccessibilityElementCandidate] = []

        for _ in 0..<maximumAncestorDepth {
            guard ProcessInfo.processInfo.systemUptime < deadline else { break }
            AXUIElementSetMessagingTimeout(element, 0.05)

            var pid: pid_t = 0
            guard AXUIElementGetPid(element, &pid) == .success, pid == ownerPID else { break }

            let role = stringAttribute(element, attribute: "AXRole") ?? ""
            chain.append(
                AccessibilityElementCandidate(
                    role: role,
                    frame: frame(of: element)
                )
            )
            if windowRoles.contains(role) { break }

            guard let parent = parent(of: element) else { break }
            element = parent
        }

        return resolve(chain: chain, windowFrame: windowFrame)
    }

    private static func shouldClimb(
        from child: AccessibilityElementCandidate,
        frame childFrame: CGRect,
        to parent: AccessibilityElementCandidate,
        parentFrame: CGRect
    ) -> Bool {
        guard !containerRoles.contains(child.role) else { return false }
        if controlRoles.contains(parent.role), leafRoles.contains(child.role) {
            return true
        }
        if parent.role == "AXCell", leafRoles.contains(child.role) {
            return true
        }
        // Tiny hit targets (glyphs, separators) are usually fragments of a
        // larger control. Expand only when the parent stays local.
        let childArea = childFrame.width * childFrame.height
        let parentArea = parentFrame.width * parentFrame.height
        let isTiny = childFrame.width <= 4 || childFrame.height <= 4
        if isTiny, parentArea > childArea, parentArea <= childArea * 24 {
            return true
        }
        return false
    }

    private static func normalizedRect(_ rect: CGRect?) -> CGRect? {
        guard let rect, isUsableRect(rect) else { return nil }
        return rect
    }

    private static func usableIntersection(_ rect: CGRect, _ bounds: CGRect) -> CGRect? {
        let intersection = rect.intersection(bounds)
        guard isUsableRect(intersection) else { return nil }
        return intersection
    }

    private static func isUsableRect(_ rect: CGRect) -> Bool {
        rect.origin.x.isFinite
            && rect.origin.y.isFinite
            && rect.width.isFinite
            && rect.height.isFinite
            && rect.width >= minimumElementSide
            && rect.height >= minimumElementSide
            && rect.width <= 1_000_000
            && rect.height <= 1_000_000
    }

    private static func isNearlySameRect(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        abs(lhs.minX - rhs.minX) <= windowMatchTolerance
            && abs(lhs.minY - rhs.minY) <= windowMatchTolerance
            && abs(lhs.maxX - rhs.maxX) <= windowMatchTolerance
            && abs(lhs.maxY - rhs.maxY) <= windowMatchTolerance
    }

    private static func stringAttribute(_ element: AXUIElement, attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
            return nil
        }
        return value as? String
    }

    private static func frame(of element: AXUIElement) -> CGRect? {
        var positionValue: CFTypeRef?
        var sizeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element,
            kAXPositionAttribute as CFString,
            &positionValue
        ) == .success,
            AXUIElementCopyAttributeValue(
                element,
                kAXSizeAttribute as CFString,
                &sizeValue
            ) == .success,
            let positionValue,
            let sizeValue,
            CFGetTypeID(positionValue) == AXValueGetTypeID(),
            CFGetTypeID(sizeValue) == AXValueGetTypeID()
        else { return nil }

        let positionAXValue = unsafeBitCast(positionValue, to: AXValue.self)
        let sizeAXValue = unsafeBitCast(sizeValue, to: AXValue.self)
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetType(positionAXValue) == .cgPoint,
              AXValueGetType(sizeAXValue) == .cgSize,
              AXValueGetValue(positionAXValue, .cgPoint, &origin),
              AXValueGetValue(sizeAXValue, .cgSize, &size) else { return nil }

        let rect = CGRect(origin: origin, size: size)
        return isUsableRect(rect) ? rect : nil
    }

    private static func parent(of element: AXUIElement) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element,
            kAXParentAttribute as CFString,
            &value
        ) == .success,
            let value,
            CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return nil }
        return unsafeBitCast(value, to: AXUIElement.self)
    }
}
