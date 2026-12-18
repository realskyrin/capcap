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
    var silhouette: PopupSilhouette?

    var usesCompositedScreenBackdrop: Bool {
        layer >= 20 || requiresCompositedScreenBackdrop
    }

    var isOrdinaryWindow: Bool {
        layer == 0 && !isTransientCard && !requiresCompositedScreenBackdrop && silhouette == nil
    }

    func contains(_ point: CGPoint) -> Bool {
        frame.contains(point) && (silhouette?.contains(point) ?? true)
    }

    var isSelectableCaptureTarget: Bool {
        // 保留应用窗口、系统面板和弹出菜单，避免菜单栏、插入光标等表层抢占悬停选择
        Self.selectableLayers.contains(layer) || isTransientCard
    }
}

enum WindowDetectionError: Error {
    case windowListUnavailable
}

final class WindowDetector {
    private var windows: [DetectedWindow] = []
    // 尚未识别的外框只参与遮挡判断，不能作为可点击或导出的窗口。
    private var pendingWindowIDs = Set<CGWindowID>()
    private var displayBounds: [CGRect] = []
    var isPreparingInitialSnapshot = false
    private(set) var unrefinedWindowIDs = Set<CGWindowID>()
    var refinedWindows: [DetectedWindow] {
        windows.filter { !pendingWindowIDs.contains($0.windowID) && !unrefinedWindowIDs.contains($0.windowID) }
    }
    private var visualFrames = [CGDirectDisplayID: [CGRect]]()
    private var pendingVisualDisplays = [CGDirectDisplayID: CGRect]()
    private static let screenSaverLayer = Int(CGWindowLevelForKey(.screenSaverWindow))
    private static let popUpMenuLayer = Int(CGWindowLevelForKey(.popUpMenuWindow))
    private static let statusLayer = Int(CGWindowLevelForKey(.statusWindow))

    struct Entry: Equatable, Sendable {
        let pid: pid_t
        let id: CGWindowID
        let layer: Int
        let frame: CGRect
        let alpha: Double
        let name: String

        var target: DetectedWindow { DetectedWindow(name: name, windowID: id, layer: layer, frame: frame) }

        func captureImage() -> NSImage? {
            ScreenCapturer.capture(windowID: id, pointSize: frame.size, timeout: 0.65)
        }
    }

    struct Inventory: Sendable {
        let entries: [Entry]
        let displays: [ScreenSnapshotTarget]
        let pointer: CGPoint

        /// 只记录能参与吸附的窗口。系统菜单栏、插入光标及本应用的选区面板不能成为候选。
        static func read(displays: [ScreenSnapshotTarget], pointer: CGPoint) -> Self? {
            guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                    as? [[String: Any]] else { return nil }
            return fromWindowList(list, displays: displays, pointer: pointer)
        }

        static func fromWindowList(_ list: [[String: Any]], displays: [ScreenSnapshotTarget], pointer: CGPoint) -> Self {
            let menuLevel = Int(CGWindowLevelForKey(.mainMenuWindow))
            // 自动隐藏和刘海屏的可用区高度与实际菜单栏可能不同，使用同一帧 WindowServer 给出的外框。
            let systemMenuBars = list.compactMap { info -> CGRect? in
                guard info[kCGWindowLayer as String] as? Int == menuLevel,
                      let owner = info[kCGWindowOwnerName as String] as? String,
                      owner == "Window Server" || owner == "WindowServer",
                      info[kCGWindowName as String] as? String == "Menubar",
                      let bounds = info[kCGWindowBounds as String] as? NSDictionary else { return nil }
                return CGRect(dictionaryRepresentation: bounds)
            }
            let entries = list.compactMap { info -> Entry? in
                guard let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                      let id = info[kCGWindowNumber as String] as? CGWindowID, id > 0,
                      let layer = info[kCGWindowLayer as String] as? Int,
                      layer >= 0, layer < Int(CGWindowLevelForKey(.cursorWindow)),
                      let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                      let rect = CGRect(dictionaryRepresentation: bounds), rect.width > 1, rect.height > 1,
                      !(pid == ProcessInfo.processInfo.processIdentifier && layer >= screenSaverLayer)
                else { return nil }
                let alpha = info[kCGWindowAlpha as String] as? Double ?? 1
                let name = info[kCGWindowOwnerName as String] as? String ?? ""
                guard alpha > 0, name != "Window Server", name != "WindowServer",
                      let display = display(for: rect, in: displays) else { return nil }
                if layer == statusLayer || layer == menuLevel {
                    let bar = systemMenuBars.first { display.bounds.contains($0) } ?? display.menuBarBounds
                    if bar.insetBy(dx: -1, dy: -1).contains(rect) { return nil }
                }
                let fillsDisplay = isDisplayContainer(rect, display: display.bounds)
                if fillsDisplay, layer == Int(CGWindowLevelForKey(.dockWindow)) { return nil }
                return Entry(pid: pid, id: id, layer: layer, frame: rect, alpha: alpha, name: name)
            }
            return Self(entries: entries, displays: displays, pointer: pointer)
        }

        var sensitiveDisplays: Set<CGDirectDisplayID> {
            // 普通应用也会用第 0 层承载失焦即关的弹窗，辅助进程的面板也可能没有键盘焦点。
            Set(displays.filter { display in entries.contains { $0.frame.intersects(display.bounds) } }.map(\.displayID))
        }

        var overlayLevelWhileDetecting: NSWindow.Level {
            // 高层透明外壳的可见边界还未知，但 WindowServer 已给出它的层级，选区应先接住鼠标。
            NSWindow.Level(rawValue: max(screenSaverLayer, (entries.map(\.layer).max() ?? 0) + 1))
        }

        func splitMenuOwners() -> (menus: Self, remaining: Self)? {
            // 原生菜单的 AX 命中来自全桌面，选区前置前先读它的宿主。同进程子菜单和父窗口一起识别。
            let owners = Set(entries.filter { $0.layer == popUpMenuLayer }.map(\.pid))
            guard !owners.isEmpty else { return nil }
            return (Self(entries: entries.filter { owners.contains($0.pid) }, displays: displays, pointer: pointer),
                    Self(entries: entries.filter { !owners.contains($0.pid) }, displays: displays, pointer: pointer))
        }

        func unobscuredMenus(in targets: [DetectedWindow]) -> [DetectedWindow] {
            // 其余宿主仍在识别时，只允许点中已证实前方没有遮挡的菜单；重叠位置继续等待完整顺序。
            targets.filter { target in
                guard target.layer == popUpMenuLayer else { return false }
                let inFront = entries.prefix(while: { $0.id != target.windowID })
                return !inFront.contains { $0.frame.intersects(target.frame) }
            }
        }

        func splitForPresentation(frontmostPID: pid_t?, regularAppPIDs: Set<pid_t>) -> (first: Self, later: Self?) {
            // 仅延后后台普通应用的独立常规窗口。鼠标下的应用、辅助进程和可能属于弹窗的同进程窗口需先取边界。
            let pointerPID = entries.first { $0.layer == 0 && $0.frame.contains(pointer) }?.pid
            let counts = Dictionary(grouping: entries, by: \.pid).mapValues(\.count)
            var first = [Entry]()
            var later = [Entry]()
            for entry in entries {
                if entry.layer == 0, regularAppPIDs.contains(entry.pid), counts[entry.pid] == 1,
                   entry.pid != frontmostPID, entry.pid != pointerPID {
                    later.append(entry)
                } else {
                    first.append(entry)
                }
            }
            guard !later.isEmpty else { return (self, nil) }
            return (Self(entries: first, displays: displays, pointer: pointer),
                    Self(entries: later, displays: displays, pointer: pointer))
        }

        func orderedTargets(_ targets: [DetectedWindow]) -> [DetectedWindow] {
            // 两次识别按最初的前后顺序合并，同一宿主的子弹窗仍排在宿主之前。
            let byID = Dictionary(grouping: targets, by: \.windowID)
            return entries.flatMap { byID[$0.id] ?? [] }
        }

        /// 多屏时各屏的普通文档都要能独立返回。按原始顺序合并，排除上一轮已读取的菜单宿主。
        func progressiveInventory(first: Self, deferred: Self?) -> Self {
            guard displays.count > 1, let deferred else { return first }
            let ids = Set((first.entries + deferred.entries).map(\.id))
            return Self(entries: entries.filter { ids.contains($0.id) }, displays: displays, pointer: pointer)
        }

        /// 先处理指针处从前到后的窗口。按进程分组，避免把弹窗、透明外壳和宿主拆开。
        func prioritizedProcesses() -> [Self] {
            let groups = Dictionary(grouping: entries, by: \.pid)
            var seen = Set<pid_t>()
            let underPointer = entries.filter { $0.frame.insetBy(dx: -1, dy: -1).contains(pointer) }
            // 透明外壳和鼠标下的普通窗口优先，再为其他屏幕前方的窗口留出并发机会。
            let otherFronts = displays.filter { !$0.bounds.contains(pointer) }.compactMap { display in
                entries.first { $0.frame.intersects(display.bounds) }
            }
            let primary = [underPointer.first, underPointer.first { $0.layer == 0 }].compactMap { $0 }
            let priority = otherFronts.isEmpty ? underPointer : primary + otherFronts + underPointer
            return (priority + entries).compactMap { entry in
                guard seen.insert(entry.pid).inserted, let group = groups[entry.pid] else { return nil }
                return Self(entries: group, displays: displays, pointer: pointer)
            }
        }

        func changedIDs(comparedTo other: Self) -> Set<CGWindowID> {
            let previous = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
            let current = Dictionary(uniqueKeysWithValues: other.entries.map { ($0.id, $0) })
            var changed = Set(previous.keys).symmetricDifference(current.keys)
            for (id, entry) in previous where current[id] != entry { changed.insert(id) }
            let stable = entries.filter { !changed.contains($0.id) }
            guard stable.map(\.id) != other.entries.filter({ !changed.contains($0.id) }).map(\.id) else { return changed }
            let ranks = Dictionary(uniqueKeysWithValues: other.entries.enumerated().map { ($0.element.id, $0.offset) })
            // 两个窗口只有互相遮挡时，前后顺序变化才会影响冻结画面的命中。
            for (index, front) in stable.enumerated() {
                guard let frontRank = ranks[front.id] else { continue }
                for back in stable.dropFirst(index + 1) where (ranks[back.id] ?? .max) < frontRank && front.frame.intersects(back.frame) {
                    changed.insert(front.id)
                    changed.insert(back.id)
                }
            }
            return changed
        }
    }

    static func display(for frame: CGRect, in displays: [ScreenSnapshotTarget]) -> ScreenSnapshotTarget? {
        displays.filter { frame.intersects($0.bounds) }.max {
            area(frame.intersection($0.bounds)) < area(frame.intersection($1.bounds))
        }
    }

    static func isDisplayContainer(_ frame: CGRect, display: CGRect) -> Bool {
        area(frame.intersection(display)) >= area(display) * 0.8
    }

    private static func area(_ rect: CGRect) -> CGFloat {
        rect.isNull ? 0 : rect.width * rect.height
    }

    /// 找出 WindowServer 为 AX 内嵌弹层额外报告的透明外壳。
    ///
    /// 有些 AppKit 弹窗会同时出现一扇较小的 CGWindow 和一个较大的宿主窗口。
    /// AX 只把真实内容报告为宿主里的 AXSheet，较小的 CGWindow 只负责材质、圆角和阴影。
    /// 这种外壳不能参与鼠标命中，否则选择框会覆盖透明留白。
    static func transparentShellIDs(
        for entries: [Entry], surfaces: [CGWindowID: [PopupAccessibility.Surface]]
    ) -> Set<CGWindowID> {
        var shellIDs = Set<CGWindowID>()
        for host in entries {
            let embeddedSurfaces = (surfaces[host.id] ?? []).filter { surface in
                surface.embedded && surface.hostFrame.map { approximatelyEqual($0, host.frame) } == true
            }
            guard !embeddedSurfaces.isEmpty else { continue }
            for shell in entries where shell.pid == host.pid && shell.id != host.id {
                // 只处理没有自己 AX 内容、且完整位于宿主内部的较小窗口，避免误伤真正独立的浮动窗口。
                guard (surfaces[shell.id] ?? []).isEmpty,
                      !approximatelyEqual(shell.frame, host.frame),
                      host.frame.insetBy(dx: -1, dy: -1).contains(shell.frame),
                      area(shell.frame) < area(host.frame) else { continue }
                guard embeddedSurfaces.contains(where: { surface in
                    !approximatelyEqual(shell.frame, surface.frame)
                        && shell.frame.insetBy(dx: -1, dy: -1).contains(surface.frame)
                }) else { continue }
                shellIDs.insert(shell.id)
            }
        }
        return shellIDs
    }

    static func visibleFrame(_ frame: CGRect, in displays: [ScreenSnapshotTarget]) -> CGRect {
        displays.reduce(CGRect.null) { $0.union(frame.intersection($1.bounds)) }
    }

    /// 采用包含完整 AX 外框的最小同进程窗口。中心可被子菜单遮住，也可能落在透明留白上。
    static func owner(of surface: PopupAccessibility.Surface, among entries: [Entry]) -> Entry? {
        guard !surface.frame.isEmpty, !surface.frame.isInfinite, surface.frame.minX.isFinite, surface.frame.minY.isFinite,
              surface.frame.width.isFinite, surface.frame.height.isFinite else { return nil }
        let candidates = entries.filter { $0.frame.insetBy(dx: -1, dy: -1).contains(surface.frame) }
        // 有明确宿主的内嵌弹层不能误配给同进程的无关重叠窗口；独立同尺寸弹窗优先。
        if surface.embedded, let host = surface.hostFrame {
            if let own = candidates.first(where: { approximatelyEqual($0.frame, surface.frame) }) { return own }
            if let known = candidates.first(where: { approximatelyEqual($0.frame, host) }) { return known }
        }
        return candidates.min { lhs, rhs in
            let lhsMenu = surface.role == "AXMenu" && lhs.layer == popUpMenuLayer
            let rhsMenu = surface.role == "AXMenu" && rhs.layer == popUpMenuLayer
            if lhsMenu != rhsMenu { return lhsMenu }
            return area(lhs.frame) < area(rhs.frame)
        }
    }

    /// 先提交指针处的进程，每个进程的结果独立交付，不让无关应用的 AX 超时阻塞悬停。
    static func enumerateProcesses(_ groups: [Inventory], using loader: @escaping WindowSnapshotLoader,
                                   onLoaded: @escaping @Sendable () -> Void = {},
                                   onResult: @escaping @Sendable (Inventory, Result<[DetectedWindow], WindowDetectionError>) -> Void) -> OperationQueue {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 3
        queue.qualityOfService = .userInitiated
        let finish = BlockOperation(block: onLoaded)
        for group in groups {
            let work = BlockOperation {
                onResult(group, loader(group))
            }
            finish.addDependency(work)
            queue.addOperation(work)
        }
        queue.addOperation(finish)
        return queue
    }

    static func snapshot(_ inventory: Inventory) -> Result<[DetectedWindow], WindowDetectionError> {
        let trusted = AXIsProcessTrusted()
        let groups = Dictionary(grouping: inventory.entries, by: \.pid)
        // 逐进程识别和弹窗复核通常只查一个应用，直接在当前工作线程处理，避免嵌套队列。
        if groups.count == 1, let pid = inventory.entries.first?.pid {
            return .success(processTargets(pid: pid, entries: inventory.entries, inventory: inventory, trusted: trusted))
        }
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 3
        queue.qualityOfService = .userInitiated
        let results = TargetResults()
        for (pid, entries) in groups {
            queue.addOperation {
                let targets = processTargets(pid: pid, entries: entries, inventory: inventory, trusted: trusted)
                for (id, windows) in Dictionary(grouping: targets, by: \.windowID) {
                    results.set(windows, for: id)
                }
            }
        }
        queue.waitUntilAllOperationsAreFinished()
        // AX 与独立图可并行读取，合并时始终恢复 WindowServer 的前后顺序。
        return .success(inventory.entries.flatMap { results.targets[$0.id] ?? [] })
    }

    private static func processTargets(pid: pid_t, entries: [Entry], inventory: Inventory, trusted: Bool) -> [DetectedWindow] {
        var loadImage: (Entry) -> NSImage? = { $0.captureImage() }
        if entries.count == 1, let entry = entries.first,
           entry.layer == statusLayer + 1, entry.name == "MenuBarAgent",
           let display = inventory.displays.first(where: { $0.bounds == entry.frame }),
           NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.MenuBarAgent" {
            // 系统菜单栏用整屏窗口绘制刘海。只有栏外像素全部透明时才能跳过弹窗枚举。
            let menuBarImage = entry.captureImage()
            if let menuBarImage, containsOnlyMenuBarPixels(menuBarImage, on: display) { return [] }
            // 该进程此时仅有这扇窗口，复用本次结果，采集超时也只等待一次。
            loadImage = { _ in menuBarImage }
        }
        var surfaces = [CGWindowID: [PopupAccessibility.Surface]]()
        if trusted {
            for surface in PopupAccessibility.surfaces(for: pid, windows: entries, pointer: inventory.pointer) {
                if let entry = owner(of: surface, among: entries) {
                    surfaces[entry.id, default: []].append(surface)
                }
            }
        }
        let transparentShellIDs = Self.transparentShellIDs(for: entries, surfaces: surfaces)
        var frontWindows = [DetectedWindow]()
        for entry in entries {
            if transparentShellIDs.contains(entry.id) {
                continue
            }
            let detected = targets(for: entry, surfaces: surfaces[entry.id] ?? [],
                                   displays: inventory.displays, behind: frontWindows, loadImage: loadImage)
            frontWindows.append(contentsOf: detected)
        }
        return frontWindows
    }

    static func containsOnlyMenuBarPixels(_ image: NSImage, on display: ScreenSnapshotTarget) -> Bool {
        guard let source = image.cgImagePreservingBacking(), WindowEffects.hasAlpha(source),
              display.menuBarHeight > 0, display.menuBarHeight < display.bounds.height,
              let alpha = WindowEffects.alphaBytes(from: source, width: source.width, height: source.height)
        else { return false }
        // 保留跨菜单栏底边的像素行，按原分辨率检查，避免漏掉很小的浮层。
        let barRows = Int(floor(display.menuBarHeight * CGFloat(source.height) / display.bounds.height))
        let endOfBar = barRows * source.width
        // 空白独立图不足以证明窗口是菜单栏装饰，交由原有的辅助功能识别继续确认。
        return alpha[..<endOfBar].contains { $0 > 0 } && alpha[endOfBar...].allSatisfy { $0 == 0 }
    }

    private final class TargetResults: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var targets = [CGWindowID: [DetectedWindow]]()

        func set(_ windows: [DetectedWindow], for id: CGWindowID) {
            lock.withLock { targets[id] = windows }
        }
    }

    static func refineBackgroundWindows(in inventory: Inventory, using loader: @escaping WindowSnapshotLoader,
                                        onRegularWindowReady: @escaping @Sendable (CGWindowID) -> Void,
                                        completion: @escaping @Sendable ([DetectedWindow]) -> Void) -> OperationQueue {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 2
        queue.qualityOfService = .utility
        let results = TargetResults()
        let finish = BlockOperation {
            completion(inventory.entries.flatMap { results.targets[$0.id] ?? [] })
        }
        // 延后的每个进程只有一个窗口。关闭选区时可取消尚未开始的查询，连续截图不会积压整批 AX 请求。
        for entry in inventory.entries {
            let work = BlockOperation {
                let single = Inventory(entries: [entry], displays: inventory.displays, pointer: inventory.pointer)
                let targets = try? loader(single).get()
                results.set(targets ?? [entry.target], for: entry.id)
                // 整窗外框已经确认即可响应点选，子弹窗仍须与冻结像素核对。
                if let targets, targets.count == 1, let target = targets.first,
                   target.isOrdinaryWindow, target.windowID == entry.id, target.frame == entry.frame {
                    onRegularWindowReady(entry.id)
                }
            }
            finish.addDependency(work)
            queue.addOperation(work)
        }
        queue.addOperation(finish)
        return queue
    }

    static func targets(for entry: Entry, surfaces: [PopupAccessibility.Surface], displays: [ScreenSnapshotTarget],
                        behind frontWindows: [DetectedWindow] = [],
                        loadImage: (Entry) -> NSImage? = { $0.captureImage() }) -> [DetectedWindow] {
        guard let display = display(for: entry.frame, in: displays) else { return [] }
        // 同一应用可叠放两层同尺寸窗口。前方整窗已覆盖后窗的所有命中点，无需再扫描后窗的 Retina 像素。
        if entry.layer == 0, surfaces.isEmpty, frontWindows.contains(where: {
            $0.isOrdinaryWindow && $0.frame.contains(entry.frame)
        }) { return [entry.target] }
        let full = isDisplayContainer(entry.frame, display: display.bounds)
        let ordinary = entry.layer == 0
        let standardHost = surfaces.contains { $0.subrole == "AXStandardWindow" && approximatelyEqual($0.frame, entry.frame) }
        let popups = surfaces.filter { $0.subrole != "AXStandardWindow" }
        let embedded = popups.filter {
            $0.embedded && $0.hostFrame.map { approximatelyEqual($0, entry.frame) } == true && $0.frame != entry.frame
        }
        let independent = popups.filter { !embedded.contains($0) }
        var targets = [DetectedWindow]()
        func append(_ rect: CGRect, shape: PopupSilhouette? = nil) {
            let visible = visibleFrame(rect, in: displays)
            guard !visible.isNull, !targets.contains(where: { $0.frame == visible }) else { return }
            targets.append(DetectedWindow(name: entry.name, windowID: entry.id, layer: entry.layer, frame: visible,
                                          requiresCompositedScreenBackdrop: true, isTransientCard: true, silhouette: shape))
        }
        for surface in embedded.sorted(by: { area($0.frame) < area($1.frame) }) { append(surface.frame) }
        if ordinary, independent.isEmpty, standardHost || !embedded.isEmpty {
            targets.append(entry.target)
            return targets
        }

        var shapes = [PopupSilhouette]()
        var verifiedOpaqueFrame = false
        // 层级本身不是可见内容。全屏壳必须证明内部有主体，独立小浮窗可以占满自身外框。
        let tries = full && entry.layer >= screenSaverLayer ? 2 : 1
        for _ in 0..<tries {
            if let image = loadImage(entry) {
                verifiedOpaqueFrame = !full && image.cgImagePreservingBacking().map { !WindowEffects.hasAlpha($0) } == true
                shapes = PopupSilhouette.components(in: image, windowFrame: entry.frame, allowFullFrame: !full)
            }
            if !shapes.isEmpty { break }
        }
        // 不提供 AX 的文档窗口仍走原来的独立窗口路径；透明留白或分离主体才需要修边。
        if ordinary, independent.isEmpty, shapes.isEmpty || (shapes.count == 1 && approximatelyEqual(shapes[0].frame, entry.frame)) {
            targets.append(entry.target)
            return targets
        }
        for surface in independent.sorted(by: { area($0.frame) < area($1.frame) }) {
            // AX 只报完整外壳时优先使用里面的连通主体；外壳本身不应抢走透明处的命中。
            if approximatelyEqual(surface.frame, entry.frame), !shapes.isEmpty { continue }
            if full && !ordinary && isDisplayContainer(surface.frame, display: display.bounds) { continue }
            let shape = shapes.first { approximatelyEqual($0.frame, surface.frame) }
            append(surface.frame, shape: shape)
        }
        for shape in shapes {
            // AX 已提供菜单外框时，内部文字等零散分量不能作为更小的独立目标。
            if independent.contains(where: {
                !approximatelyEqual($0.frame, entry.frame) && $0.frame.intersects(shape.frame)
            }) || targets.contains(where: { $0.frame.insetBy(dx: -1, dy: -1).contains(shape.frame) }) { continue }
            append(shape.frame, shape: shape)
        }
        if targets.isEmpty, verifiedOpaqueFrame { append(entry.frame) }
        if targets.isEmpty, entry.target.isSelectableCaptureTarget {
            if entry.layer < 20, full { return [entry.target] }
            if !full || ordinary { append(entry.frame) }
        }
        return targets
    }

    private static func approximatelyEqual(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        abs(lhs.minX - rhs.minX) <= 1 && abs(lhs.minY - rhs.minY) <= 1
            && abs(lhs.maxX - rhs.maxX) <= 1 && abs(lhs.maxY - rhs.maxY) <= 1
    }

    static func changedPopupIDs(from original: [DetectedWindow], to confirmed: [DetectedWindow],
                                checking ids: Set<CGWindowID>) -> Set<CGWindowID> {
        let old = Dictionary(grouping: original.filter(\.isTransientCard), by: \.windowID)
        let new = Dictionary(grouping: confirmed.filter(\.isTransientCard), by: \.windowID)
        return ids.union(new.keys).filter { id in
            let before = old[id] ?? []
            let after = new[id] ?? []
            return before.count != after.count || !before.allSatisfy { window in
                after.contains { approximatelyEqual($0.frame, window.frame) }
            }
        }
    }

    func apply(_ detectedWindows: [DetectedWindow], unrefinedWindowIDs: Set<CGWindowID> = [],
               preservingPendingIn inventory: Inventory? = nil) {
        isPreparingInitialSnapshot = false
        pendingWindowIDs.subtract(unrefinedWindowIDs)
        if let inventory, !pendingWindowIDs.isEmpty {
            // 超时或读取失败时，未知前窗仍遮挡原位置，不能把暂存的点击补发给后窗。
            let unresolved = inventory.entries.filter { pendingWindowIDs.contains($0.id) }
            windows = inventory.orderedTargets(detectedWindows + unresolved.map(\.target))
        } else {
            pendingWindowIDs.removeAll()
            windows = detectedWindows
        }
        self.unrefinedWindowIDs = unrefinedWindowIDs
    }

    func beginProgressiveSnapshot(in inventory: Inventory, pending: [Entry], confirmed: [DetectedWindow]) {
        isPreparingInitialSnapshot = true
        unrefinedWindowIDs.removeAll()
        displayBounds = inventory.displays.map(\.bounds)
        pendingWindowIDs = Set(pending.map(\.id))
        windows = inventory.orderedTargets(confirmed + pending.map(\.target))
    }

    // 先记录真实轮廓供其他进程核对遮挡。冻结和弹窗复核完成前，这组窗口仍不可选。
    func stage(_ entries: [Entry], with targets: [DetectedWindow], in inventory: Inventory) {
        let ids = Set(entries.map(\.id))
        windows = inventory.orderedTargets(windows.filter { !ids.contains($0.windowID) } + targets)
    }

    /// 透明外壳可能先于真实卡片关闭。只有卡片前方的轮廓未返回时才推迟冻结像素比对。
    func popupValidationOrder(for ids: Set<CGWindowID>, loading: Set<CGWindowID>) -> [DetectedWindow]? {
        for (index, target) in windows.enumerated() where ids.contains(target.windowID) && target.silhouette != nil {
            if windows[..<index].contains(where: { loading.contains($0.windowID) && $0.frame.intersects(target.frame) }) {
                return nil
            }
        }
        return windows
    }

    func resolve(_ entries: [Entry], keeping isStable: (DetectedWindow) -> Bool = { _ in true }) {
        let ids = Set(entries.map(\.id))
        pendingWindowIDs.subtract(ids)
        windows.removeAll { ids.contains($0.windowID) && !isStable($0) }
    }

    func confirmRegularWindow(_ id: CGWindowID) -> Bool {
        unrefinedWindowIDs.remove(id) != nil
    }

    func clear() {
        isPreparingInitialSnapshot = false
        pendingWindowIDs.removeAll()
        displayBounds.removeAll()
        windows.removeAll()
        unrefinedWindowIDs.removeAll()
        visualFrames.removeAll()
        pendingVisualDisplays.removeAll()
    }

    func beginVisualDetection(on display: ScreenSnapshotTarget) {
        pendingVisualDisplays[display.displayID] = display.bounds
    }

    @discardableResult
    func finishVisualDetection(on displayID: CGDirectDisplayID) -> Bool {
        pendingVisualDisplays.removeValue(forKey: displayID) != nil
    }

    func shouldDeferClick(on window: DetectedWindow, at point: CGPoint) -> Bool {
        // 自绘弹窗和整窗共用 ID。悬停可先显示宿主，点击只等按下位置所在屏幕的识别。
        unrefinedWindowIDs.contains(window.windowID)
            || (window.isOrdinaryWindow && pendingVisualDisplays.values.contains { $0.contains(point) })
    }

    func setVisualFrames(_ frames: [CGRect], displayID: CGDirectDisplayID) {
        finishVisualDetection(on: displayID)
        visualFrames[displayID] = frames.sorted { Self.area($0) < Self.area($1) }
    }

    private func visualTarget(at point: CGPoint, in hostIndex: Int) -> DetectedWindow? {
        let host = windows[hostIndex]
        guard host.layer == 0, !host.usesCompositedScreenBackdrop else { return nil }
        for frames in visualFrames.values {
            for frame in frames where frame.contains(point) && host.frame.contains(frame) && Self.area(frame) < Self.area(host.frame) * 0.8 {
                // 冻结屏上的投影也可能属于前方另一独立窗口，不能把它认作后方应用自己的模态框。
                if windows[..<hostIndex].contains(where: { $0.frame.intersects(frame) }) { continue }
                return DetectedWindow(name: host.name, windowID: host.windowID, layer: host.layer, frame: frame,
                                      requiresCompositedScreenBackdrop: true)
            }
        }
        return nil
    }

    func remove(windowIDs: Set<CGWindowID>, popupsOnly: Bool) {
        windows.removeAll { windowIDs.contains($0.windowID) && (!popupsOnly || $0.isTransientCard) }
    }

    var overlayWindowLevel: NSWindow.Level {
        let highest = windows.filter { $0.isTransientCard || pendingWindowIDs.contains($0.windowID) }.map(\.layer).max() ?? 0
        return NSWindow.Level(rawValue: max(Self.screenSaverLayer, highest + 1))
    }

    func target(id: CGWindowID, frame: CGRect) -> DetectedWindow? {
        guard !pendingWindowIDs.contains(id) else { return nil }
        // 同一宿主可能承载多个弹窗；整窗和子选区必须用几何一起匹配。
        if let native = windows.first(where: { $0.windowID == id && Self.approximatelyEqual($0.frame, frame) }) { return native }
        guard let host = windows.first(where: { $0.windowID == id && $0.layer == 0 && $0.frame.contains(frame) }),
              visualFrames.values.contains(where: { $0.contains(where: { Self.approximatelyEqual($0, frame) }) }) else { return nil }
        return DetectedWindow(name: host.name, windowID: id, layer: host.layer, frame: frame,
                              requiresCompositedScreenBackdrop: true)
    }

    func windowAt(cgPoint: CGPoint) -> DetectedWindow? {
        for (index, window) in windows.enumerated() {
            if pendingWindowIDs.contains(window.windowID) {
                // 用本次悬停或按下的位置核对遮挡。AX 边界允许有 1pt 舍入误差，高层透明壳也可能包含卡片。
                guard window.frame.insetBy(dx: -1, dy: -1).contains(cgPoint) else { continue }
                // 容差不能越过屏幕接缝，把相邻屏幕的第一列或第一行也挡住。
                if let screen = displayBounds.first(where: { $0.contains(cgPoint) }),
                   !window.frame.intersects(screen) { continue }
                return nil
            } else if window.isSelectableCaptureTarget && window.contains(cgPoint) {
                return visualTarget(at: cgPoint, in: index) ?? window
            }
        }
        return nil
    }
}
