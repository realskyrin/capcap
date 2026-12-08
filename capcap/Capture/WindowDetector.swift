import AppKit
import ApplicationServices
import CoreGraphics

struct DetectedWindow: Sendable {
    // Spotlight 的应用程序面板等系统弹窗位于主菜单下方一层，并非普通浮动窗口
    static let systemPanelLayer = Int(CGWindowLevelForKey(.mainMenuWindow)) - 1

    private static let selectableLayers: Set<Int> = [
        Int(CGWindowLevelForKey(.normalWindow)),
        Int(CGWindowLevelForKey(.floatingWindow)),
        Int(CGWindowLevelForKey(.modalPanelWindow)),
        Int(CGWindowLevelForKey(.utilityWindow)),
        Int(CGWindowLevelForKey(.popUpMenuWindow)),
        systemPanelLayer
    ]

    let name: String
    let windowID: CGWindowID
    let layer: Int
    let frame: CGRect   // CG coordinates (global, top-left origin)
    var requiresCompositedScreenBackdrop = false
    var isTransientCard = false

    var usesCompositedScreenBackdrop: Bool {
        layer >= 20 || requiresCompositedScreenBackdrop
    }

    var isSelectableCaptureTarget: Bool {
        // 保留应用窗口、系统面板和弹出菜单，避免菜单栏、插入光标等表层抢占悬停选择
        Self.selectableLayers.contains(layer) || isTransientCard
    }
}

enum WindowDetectionError: LocalizedError, Sendable {
    case invalidPrimaryScreenArea(CGFloat)
    case windowListUnavailable
    case invalidWindowListPayload

    var errorDescription: String? {
        switch self {
        case .invalidPrimaryScreenArea(let area):
            return "Invalid primary screen area for window detection: \(area)"
        case .windowListUnavailable:
            return "Core Graphics did not return a window list"
        case .invalidWindowListPayload:
            return "Core Graphics returned an unexpected window list payload"
        }
    }
}

class WindowDetector {
    private var windows: [DetectedWindow] = []

    /// The app that owns keyboard focus when a capture starts.
    struct FocusOwner: Equatable {
        let pid: pid_t
        let isRegularApp: Bool
    }

    private static let popUpMenuLayer = Int(CGWindowLevelForKey(.popUpMenuWindow))
    private static let normalLayer = Int(CGWindowLevelForKey(.normalWindow))
    private static let screenSaverLayer = Int(CGWindowLevelForKey(.screenSaverWindow))
    private static let panelLayers: Set<Int> = [
        Int(CGWindowLevelForKey(.floatingWindow)),
        Int(CGWindowLevelForKey(.modalPanelWindow)),
        Int(CGWindowLevelForKey(.utilityWindow))
    ]

    /// Check before claiming keyboard focus or activating capcap: open menus
    /// and launcher-style panels (Raycast, Spotlight, menu bar popovers) hide
    /// as soon as their app loses focus, before ScreenCaptureKit can freeze
    /// their pixels.
    static func displaysWithFocusSensitiveWindows(in targets: [ScreenSnapshotTarget]) -> Set<CGDirectDisplayID> {
        guard let windows = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]] else { return [] }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let focusOwner = NSWorkspace.shared.frontmostApplication.flatMap { app -> FocusOwner? in
            guard app.processIdentifier != ownPID else { return nil }
            return FocusOwner(
                pid: app.processIdentifier,
                isRegularApp: app.activationPolicy == .regular
            )
        }
        let sensitiveRects: [CGRect] = windows.compactMap { info in
            guard let layer = info[kCGWindowLayer as String] as? Int,
                  let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t,
                  (info[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds),
                  rect.width > 1, rect.height > 1,
                  isFocusSensitive(layer: layer, ownerPID: ownerPID, focusOwner: focusOwner)
            else { return nil }
            return rect
        }
        return Set(targets.filter { target in
            sensitiveRects.contains { $0.intersects(target.bounds) }
        }.map(\.displayID))
    }

    /// 菜单和系统面板可能不属于前台进程，但都会在切换焦点时消失
    /// 前台应用的浮动面板，以及无程序坞图标应用的窗口，也需要先冻结再切换焦点
    static func isFocusSensitive(
        layer: Int,
        ownerPID: pid_t,
        focusOwner: FocusOwner?
    ) -> Bool {
        // 系统面板可能由 Siri 等辅助进程承载，不能用最前台应用的 PID 判断其焦点状态
        if layer == popUpMenuLayer || layer == DetectedWindow.systemPanelLayer { return true }
        // 高层连接卡片可能不取得前台焦点，仍须在浮层前置前冻结画面和解析边界。
        if layer > screenSaverLayer, ownerPID != ProcessInfo.processInfo.processIdentifier { return true }
        guard let focusOwner, ownerPID == focusOwner.pid else { return false }
        if panelLayers.contains(layer) { return true }
        return layer == normalLayer && !focusOwner.isRegularApp
    }

    /// Build an immutable window snapshot without touching AppKit screen state
    /// or this detector's mutable state. Safe to call from a background queue.
    static func snapshot(
        primaryScreenArea: CGFloat
    ) -> Result<[DetectedWindow], WindowDetectionError> {
        guard primaryScreenArea.isFinite, primaryScreenArea > 0 else {
            return .failure(.invalidPrimaryScreenArea(primaryScreenArea))
        }

        guard let rawInfoList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) else {
            return .failure(.windowListUnavailable)
        }
        guard let infoList = rawInfoList as? [[String: Any]] else {
            return .failure(.invalidWindowListPayload)
        }

        let ownPID = ProcessInfo.processInfo.processIdentifier
        let canReadAccessibilityBounds = AXIsProcessTrusted()

        let detectedWindows: [DetectedWindow] = infoList.compactMap { info -> DetectedWindow? in
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                  let boundsNS = info[kCGWindowBounds as String] as? NSDictionary,
                  let layer = info[kCGWindowLayer as String] as? Int,
                  layer >= 0
            else { return nil }

            // Keep this app's own menus/popups detectable so capcap can capture
            // its visible transient UI. Only screen-saver-level chrome (toasts,
            // tooltips, countdown and progress panels) is excluded.
            // The capture overlay itself is created after refresh(), so it is
            // never in this snapshot.
            if pid == ownPID && layer >= Int(CGWindowLevelForKey(.screenSaverWindow)) {
                return nil
            }

            // Skip fully transparent windows (invisible system overlays)
            if let alpha = info[kCGWindowAlpha as String] as? Double, alpha <= 0 {
                return nil
            }

            var rect = CGRect.zero
            guard CGRectMakeWithDictionaryRepresentation(boundsNS as CFDictionary, &rect) else { return nil }
            guard rect.width > 1, rect.height > 1 else { return nil }
            let windowFrame = rect
            let windowID = info[kCGWindowNumber as String] as? CGWindowID ?? 0
            if pid != ownPID, layer > Self.screenSaverLayer {
                // 耳机卡片由高层全屏透明窗口承载，AX 只提供外壳，不能把整屏壳当选区。
                guard canReadAccessibilityBounds,
                      rect.width * rect.height > primaryScreenArea * 0.8,
                      let content = accessibilityBounds(in: rect, ownerPID: pid),
                      content.role == kAXWindowRole as String,
                      content.subrole == kAXSystemDialogSubrole as String,
                      abs(content.frame.minX - rect.minX) <= 1,
                      abs(content.frame.minY - rect.minY) <= 1,
                      abs(content.frame.maxX - rect.maxX) <= 1,
                      abs(content.frame.maxY - rect.maxY) <= 1,
                      let image = ScreenCapturer.capture(windowID: windowID, pointSize: rect.size, timeout: 0.8),
                      let cardFrame = WindowEffects.transientContentRect(in: image, windowFrame: rect) else { return nil }
                return DetectedWindow(
                    name: info[kCGWindowOwnerName as String] as? String ?? "", windowID: windowID,
                    layer: layer, frame: cardFrame, requiresCompositedScreenBackdrop: true, isTransientCard: true
                )
            }
            if canReadAccessibilityBounds, layer == popUpMenuLayer {
                rect = captureFrame(layer: layer, windowFrame: windowFrame,
                                    menuFrame: menuFrame(in: windowFrame, ownerPID: pid))
            } else if canReadAccessibilityBounds,
                      layer == normalLayer || panelLayers.contains(layer),
                      let content = accessibilityBounds(in: windowFrame, ownerPID: pid),
                      matchingWindowID(at: CGPoint(x: content.frame.midX, y: content.frame.midY),
                                       ownerPID: pid, in: infoList) == windowID {
                rect = captureFrame(layer: layer, windowFrame: windowFrame, contentFrame: content.frame,
                                    role: content.role, subrole: content.subrole)
            }

            // For windows above normal app levels (dock, menu bar, popups, etc.),
            // skip near-full-screen ones — these are typically invisible system
            // overlays (e.g. input method backgrounds) that block real windows.
            if layer >= 20 {
                if rect.width * rect.height > primaryScreenArea * 0.8 {
                    return nil
                }
            }

            let name = info[kCGWindowOwnerName as String] as? String ?? ""
            // 修边后独立窗口截图仍是原尺寸，必须裁冻结屏幕，不能缩放原窗口的透明蒙版。
            let detected = DetectedWindow(name: name, windowID: windowID, layer: layer, frame: rect,
                                          requiresCompositedScreenBackdrop: rect != windowFrame)

            guard detected.isSelectableCaptureTarget else { return nil }
            return detected
        }

        return .success(detectedWindows)
    }

    static func captureFrame(
        layer: Int, windowFrame: CGRect, contentFrame: CGRect?,
        role: String, subrole: String? = nil
    ) -> CGRect {
        let isDialog = (layer == normalLayer || panelLayers.contains(layer))
            && role == kAXWindowRole as String
            && (subrole == kAXDialogSubrole as String || subrole == kAXSystemDialogSubrole as String)
        guard isDialog, let contentFrame,
              contentFrame.origin.x.isFinite, contentFrame.origin.y.isFinite,
              contentFrame.width.isFinite, contentFrame.height.isFinite,
              contentFrame.width > 0, contentFrame.height > 0,
              windowFrame.insetBy(dx: -1, dy: -1).contains(contentFrame) else { return windowFrame }
        // 独立对话框可能带透明留白，普通窗口及宿主内的 sheet 不能按子控件裁小。
        return contentFrame
    }

    static func matchingWindowID(
        at point: CGPoint, ownerPID: pid_t, in infoList: [[String: Any]]
    ) -> CGWindowID? {
        // 主窗口中心也可能被同进程对话框盖住，只有最前方对应的窗口才能使用该边界。
        for info in infoList {
            guard info[kCGWindowOwnerPID as String] as? pid_t == ownerPID,
                  (info[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let layer = info[kCGWindowLayer as String] as? Int,
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds), rect.contains(point),
                  let windowID = info[kCGWindowNumber as String] as? CGWindowID else { continue }
            if DetectedWindow(name: "", windowID: windowID, layer: layer, frame: rect).isSelectableCaptureTarget {
                return windowID
            }
        }
        return nil
    }

    private static func accessibilityBounds(
        in windowFrame: CGRect, ownerPID: pid_t
    ) -> (frame: CGRect, role: String, subrole: String?)? {
        let root = AXUIElementCreateApplication(ownerPID)
        AXUIElementSetMessagingTimeout(root, 0.05)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(
            root, Float(windowFrame.midX), Float(windowFrame.midY), &hit
        ) == .success, var element = hit else { return nil }

        // 辅助功能由其他进程响应，限制遍历深度和消息等待，失败时继续使用原窗口边界
        let deadline = ProcessInfo.processInfo.systemUptime + 0.15
        for _ in 0..<8 {
            guard ProcessInfo.processInfo.systemUptime < deadline else { return nil }
            AXUIElementSetMessagingTimeout(element, 0.05)
            var pid: pid_t = 0
            guard AXUIElementGetPid(element, &pid) == .success, pid == ownerPID else { return nil }
            var role: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role) == .success else {
                return nil
            }
            let roleName = role as? String ?? ""
            if roleName == kAXSheetRole as String || roleName == kAXMenuRole as String { return nil }
            if roleName == kAXWindowRole as String {
                var subroleValue: CFTypeRef?
                AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subroleValue)
                let subrole = subroleValue as? String
                if subrole != kAXDialogSubrole as String && subrole != kAXSystemDialogSubrole as String {
                    return nil
                }
                var positionValue: CFTypeRef?
                var sizeValue: CFTypeRef?
                guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &positionValue) == .success,
                      AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeValue) == .success,
                      let positionValue, let sizeValue,
                      CFGetTypeID(positionValue) == AXValueGetTypeID(),
                      CFGetTypeID(sizeValue) == AXValueGetTypeID() else { return nil }
                let position = unsafeBitCast(positionValue, to: AXValue.self)
                let size = unsafeBitCast(sizeValue, to: AXValue.self)
                var point = CGPoint.zero
                var dimensions = CGSize.zero
                guard AXValueGetType(position) == .cgPoint, AXValueGetType(size) == .cgSize,
                      AXValueGetValue(position, .cgPoint, &point),
                      AXValueGetValue(size, .cgSize, &dimensions) else { return nil }
                return (CGRect(origin: point, size: dimensions), roleName, subrole)
            }
            var parent: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXParentAttribute as CFString, &parent) == .success,
                  let parent, CFGetTypeID(parent) == AXUIElementGetTypeID() else { return nil }
            element = unsafeBitCast(parent, to: AXUIElement.self)
        }
        return nil
    }

    static func captureFrame(layer: Int, windowFrame: CGRect, menuFrame: CGRect?) -> CGRect {
        guard layer == popUpMenuLayer, let menuFrame,
              menuFrame.minX.isFinite, menuFrame.minY.isFinite,
              menuFrame.width.isFinite, menuFrame.height.isFinite,
              menuFrame.width > 0, menuFrame.height > 0,
              windowFrame.insetBy(dx: -1, dy: -1).contains(menuFrame) else { return windowFrame }
        // 菜单的 WindowServer 窗口包含阴影留白，只使用同一窗口内真实可操作的菜单边界
        return menuFrame
    }

    private static func menuFrame(in windowFrame: CGRect, ownerPID: pid_t) -> CGRect? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.05)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(
            system, Float(windowFrame.midX), Float(windowFrame.midY), &hit
        ) == .success, var element = hit else { return nil }

        // 辅助功能由其他进程响应，限制遍历深度和消息等待，失败时继续使用原窗口边界
        let deadline = ProcessInfo.processInfo.systemUptime + 0.15
        for _ in 0..<8 {
            guard ProcessInfo.processInfo.systemUptime < deadline else { return nil }
            AXUIElementSetMessagingTimeout(element, 0.05)
            var pid: pid_t = 0
            guard AXUIElementGetPid(element, &pid) == .success, pid == ownerPID else { return nil }
            var role: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role) == .success else {
                return nil
            }
            if role as? String == kAXMenuRole as String {
                var positionValue: CFTypeRef?
                var sizeValue: CFTypeRef?
                guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &positionValue) == .success,
                      AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeValue) == .success,
                      let positionValue, let sizeValue,
                      CFGetTypeID(positionValue) == AXValueGetTypeID(),
                      CFGetTypeID(sizeValue) == AXValueGetTypeID() else { return nil }
                let position = unsafeBitCast(positionValue, to: AXValue.self)
                let size = unsafeBitCast(sizeValue, to: AXValue.self)
                var point = CGPoint.zero
                var dimensions = CGSize.zero
                guard AXValueGetType(position) == .cgPoint, AXValueGetType(size) == .cgSize,
                      AXValueGetValue(position, .cgPoint, &point),
                      AXValueGetValue(size, .cgSize, &dimensions) else { return nil }
                return CGRect(origin: point, size: dimensions)
            }
            var parent: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXParentAttribute as CFString, &parent) == .success,
                  let parent, CFGetTypeID(parent) == AXUIElementGetTypeID() else { return nil }
            element = unsafeBitCast(parent, to: AXUIElement.self)
        }
        return nil
    }

    /// Commit a previously-created value snapshot to this detector.
    func apply(_ detectedWindows: [DetectedWindow]) {
        windows = detectedWindows
    }

    var overlayWindowLevel: NSWindow.Level {
        let highestContainer = windows.filter(\.isTransientCard).map(\.layer).max() ?? 0
        // 只跟随已验证的小卡片抬升本轮浮层，未知系统覆盖层不能改变截图层级。
        return NSWindow.Level(rawValue: max(Self.screenSaverLayer, highestContainer + 1))
    }

    /// High-layer system surfaces (menu bar, Dock, popups) are often only a
    /// translucent foreground when captured as independent windows. Capture
    /// their already-composited screen pixels instead.
    func usesCompositedScreenBackdrop(forWindowID windowID: CGWindowID) -> Bool {
        windows.first { $0.windowID == windowID }?.usesCompositedScreenBackdrop ?? false
    }

    /// Return the topmost window whose frame contains `cgPoint`
    /// (CG coordinates: origin at top-left of primary display, y increases downward).
    func windowAt(cgPoint: CGPoint) -> DetectedWindow? {
        // CGWindowListCopyWindowInfo returns windows in front-to-back z-order,
        // so the first hit is the topmost window.
        return windows.first {
            $0.isSelectableCaptureTarget && $0.frame.contains(cgPoint)
        }
    }
}
