import ApplicationServices
import Foundation

enum PopupAccessibility {
    struct Surface: Equatable {
        let frame: CGRect
        let role: String
        let subrole: String
        let hostFrame: CGRect?
        let embedded: Bool
    }

    private struct Node {
        let role: String
        let subrole: String
        let frame: CGRect?
        let modal: Bool
        let children: [AXUIElement]

        var isSurface: Bool {
            switch role {
            case "AXSheet", "AXPopover", "AXHelpTag", "AXMenu", "AXDialog", "AXAlertDialog": return true
            case "AXWindow": return ["AXDialog", "AXSystemDialog", "AXFloatingWindow", "AXSystemFloatingWindow"].contains(subrole) || modal
            default: return modal || ["AXApplicationDialog", "AXApplicationAlertDialog"].contains(subrole)
            }
        }
    }

    private static func attribute(_ element: AXUIElement, _ key: CFString) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, key, &value) == .success else { return nil }
        return value
    }

    private static func element(_ value: CFTypeRef?) -> AXUIElement? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeBitCast(value, to: AXUIElement.self)
    }

    private static func node(_ element: AXUIElement, includeChildren: Bool) -> Node? {
        AXUIElementSetMessagingTimeout(element, 0.035)
        var keys: [CFString] = [kAXRoleAttribute as CFString, kAXSubroleAttribute as CFString,
                                kAXPositionAttribute as CFString, kAXSizeAttribute as CFString, kAXModalAttribute as CFString]
        if includeChildren { keys.append(kAXChildrenAttribute as CFString) }
        var result: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, keys as CFArray, [], &result) == .success,
              let values = result as? [AnyObject], values.count == keys.count,
              let role = values[0] as? String else { return nil }
        var frame: CGRect?
        if CFGetTypeID(values[2]) == AXValueGetTypeID(), CFGetTypeID(values[3]) == AXValueGetTypeID() {
            let position = unsafeBitCast(values[2], to: AXValue.self)
            let size = unsafeBitCast(values[3], to: AXValue.self)
            var point = CGPoint.zero
            var dimensions = CGSize.zero
            if AXValueGetType(position) == .cgPoint, AXValueGetType(size) == .cgSize,
               AXValueGetValue(position, .cgPoint, &point), AXValueGetValue(size, .cgSize, &dimensions),
               point.x.isFinite, point.y.isFinite, dimensions.width.isFinite, dimensions.height.isFinite,
               dimensions.width > 0, dimensions.height > 0 {
                frame = CGRect(origin: point, size: dimensions)
            }
        }
        return Node(role: role, subrole: values[1] as? String ?? "", frame: frame,
                    modal: values[4] as? Bool == true,
                    children: includeChildren ? (values[5] as? [AXUIElement] ?? []) : [])
    }

    static func surfaces(for pid: pid_t, windows: [WindowDetector.Entry], pointer: CGPoint) -> [Surface] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.04)
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.04)
        var surfaces = [Surface]()
        func append(_ info: Node, host: CGRect?) {
            guard info.isSurface || (info.role == "AXWindow" && info.subrole == "AXStandardWindow"),
                  let frame = info.frame else { return }
            let embedded = info.role == "AXSheet" || info.role == "AXPopover"
                || info.subrole.hasPrefix("AXApplication") || (host != nil && info.role != "AXWindow")
            let surface = Surface(frame: frame, role: info.role, subrole: info.subrole, hostFrame: host, embedded: embedded)
            if !surfaces.contains(where: { $0.role == info.role && $0.frame == frame }) { surfaces.append(surface) }
        }
        func ancestors(of hit: AXUIElement) {
            var path = [Node]()
            var current: AXUIElement? = hit
            for _ in 0..<20 {
                guard let item = current, let info = node(item, includeChildren: false) else { break }
                if info.role == "AXWindow" {
                    for child in path { append(child, host: info.frame) }
                    append(info, host: nil)
                    return
                }
                if info.isSurface { path.append(info) }
                current = element(attribute(item, kAXParentAttribute as CFString))
            }
            for child in path { append(child, host: nil) }
        }
        if let focused = element(attribute(app, kAXFocusedUIElementAttribute as CFString)) { ancestors(of: focused) }
        var queue: [(AXUIElement, CGRect?)] = (attribute(app, kAXWindowsAttribute as CFString) as? [AXUIElement] ?? [])
            .map { ($0, nil) }
        if let menu = element(attribute(app, kAXShownMenuUIElementAttribute as CFString)) { queue.insert((menu, nil), at: 0) }
        // 有些 AppKit 菜单不在应用的 AXWindows 列表中。命中指针、中心及四个偏心位置后沿父链验证归属。
        let probeDeadline = ProcessInfo.processInfo.systemUptime + 0.20
        for window in windows {
            let frame = window.frame
            var points = frame.contains(pointer) ? [pointer] : []
            if window.layer != 0 || points.isEmpty {
                points.append(CGPoint(x: frame.midX, y: frame.midY))
            }
            if window.layer != 0 {
                for (x, y) in [(0.2, 0.2), (0.8, 0.2), (0.2, 0.8), (0.8, 0.8)] {
                    points.append(CGPoint(x: frame.minX + x * frame.width, y: frame.minY + y * frame.height))
                }
            }
            for point in points {
                guard ProcessInfo.processInfo.systemUptime < probeDeadline else { break }
                var hit: AXUIElement?
                let root = window.layer == Int(CGWindowLevelForKey(.popUpMenuWindow)) ? system : app
                if AXUIElementCopyElementAtPosition(root, Float(point.x), Float(point.y), &hit) == .success,
                   let hit {
                    var owner: pid_t = 0
                    if AXUIElementGetPid(hit, &owner) == .success, owner == pid { ancestors(of: hit) }
                }
            }
        }
        // 查找普通宿主内的 sheet、popover 和 Web 模态对话框。优先处理浅层，避免大型网页阻塞整个截图。
        let deadline = ProcessInfo.processInfo.systemUptime + 0.14
        var visited = Set<AXUIElement>()
        var index = 0
        while index < queue.count, index < 384, ProcessInfo.processInfo.systemUptime < deadline {
            let (item, host) = queue[index]
            index += 1
            guard visited.insert(item).inserted, let info = node(item, includeChildren: true) else { continue }
            append(info, host: host)
            let parent = info.role == "AXWindow" ? info.frame : host
            for child in info.children.prefix(max(0, 512 - queue.count)) { queue.append((child, parent)) }
        }
        return surfaces
    }
}
