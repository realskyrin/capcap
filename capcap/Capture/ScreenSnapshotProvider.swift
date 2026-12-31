import AppKit
import CoreGraphics
import Foundation
import ScreenCaptureKit

struct ScreenSnapshotTarget: Sendable {
    let displayID: CGDirectDisplayID
    let bounds: CGRect
    let scale: CGFloat
    var menuBarHeight: CGFloat = 24
    var menuBarBounds: CGRect {
        CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: menuBarHeight)
    }

    static func current() -> [Self] {
        NSScreen.screens.compactMap { screen in
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { return nil }
            return Self(displayID: id, bounds: CGDisplayBounds(id), scale: screen.backingScaleFactor,
                        menuBarHeight: max(NSStatusBar.system.thickness, screen.safeAreaInsets.top, screen.frame.maxY - screen.visibleFrame.maxY))
        }
    }
}

enum CaptureScreenGeometry {
    static func screen(at point: CGPoint) -> NSScreen? {
        let screens = NSScreen.screens
        guard let index = screenIndex(at: point, frames: screens.map(\.frame)) else { return nil }
        return screens[index]
    }

    static func screenIndex(at point: CGPoint, frames: [CGRect]) -> Int? {
        // CG 坐标左、上边界归本屏。AppKit 的 y 轴向上，所以接缝上的点归右屏或下屏。
        var bottomEdge: Int?
        var rightEdge: Int?
        var corner: Int?
        for (index, frame) in frames.enumerated() {
            guard !frame.isEmpty, point.x >= frame.minX, point.x <= frame.maxX,
                  point.y >= frame.minY, point.y <= frame.maxY else { continue }
            if point.x < frame.maxX && point.y > frame.minY { return index }
            // 若接缝恰好落在桌面外缘，优先只需钳制一个坐标的屏幕，避免取到邻屏的角点。
            if point.x < frame.maxX { bottomEdge = index }
            else if point.y > frame.minY { rightEdge = index }
            else { corner = index }
        }
        return bottomEdge ?? rightEdge ?? corner
    }

    static func cgPoint(for point: CGPoint, in frame: CGRect, primaryHeight: CGFloat) -> CGPoint {
        // 只把恰好落在外边缘的点移入半开区间，避免舍掉最右一列或最下一行。
        CGPoint(x: min(point.x, frame.maxX.nextDown),
                y: min(primaryHeight - point.y, (primaryHeight - frame.minY).nextDown))
    }
}

enum ScreenSnapshotEvent: @unchecked Sendable {
    case image(displayID: CGDirectDisplayID, image: CGImage)
    case failure(displayID: CGDirectDisplayID, error: Error)
    case finished
}

typealias ScreenSnapshotCancellation = () -> Void

protocol ScreenSnapshotProviding {
    func prewarm()

    @discardableResult
    func capture(
        targets: [ScreenSnapshotTarget],
        eventHandler: @escaping (ScreenSnapshotEvent) -> Void
    ) -> ScreenSnapshotCancellation

    @discardableResult
    func capture(
        targets: [ScreenSnapshotTarget],
        excludingWindowIDs: Set<CGWindowID>,
        eventHandler: @escaping (ScreenSnapshotEvent) -> Void
    ) -> ScreenSnapshotCancellation
}

extension ScreenSnapshotProviding {
    func capture(
        targets: [ScreenSnapshotTarget],
        excludingWindowIDs: Set<CGWindowID>,
        eventHandler: @escaping (ScreenSnapshotEvent) -> Void
    ) -> ScreenSnapshotCancellation {
        capture(targets: targets, eventHandler: eventHandler)
    }
}

final class ScreenSnapshotProvider: ScreenSnapshotProviding {
    static let shared = ScreenSnapshotProvider()

    private let contentCache = ScreenSnapshotContentCache()
    private let cacheEpoch = ScreenSnapshotCacheEpoch()

    private init() {}

    func prewarm() {
        let contentCache = contentCache
        let cacheEpoch = cacheEpoch.current
        Task.detached(priority: .utility) {
            do {
                _ = try await contentCache.captureContent(
                    requiredDisplayIDs: [],
                    cacheEpoch: cacheEpoch
                )
            } catch {}
        }
    }

    func invalidateAndPrewarm(displayIDs: Set<CGDirectDisplayID>) {
        let contentCache = contentCache
        let cacheEpoch = cacheEpoch.advance()
        Task.detached(priority: .utility) {
            do {
                _ = try await contentCache.captureContent(
                    requiredDisplayIDs: displayIDs,
                    cacheEpoch: cacheEpoch
                )
            } catch is CancellationError {
                return
            } catch {}
        }
    }

    @discardableResult
    func capture(
        targets: [ScreenSnapshotTarget],
        eventHandler: @escaping (ScreenSnapshotEvent) -> Void
    ) -> ScreenSnapshotCancellation {
        capture(targets: targets, excludingWindowIDs: [], eventHandler: eventHandler)
    }

    @discardableResult
    func capture(
        targets: [ScreenSnapshotTarget],
        excludingWindowIDs: Set<CGWindowID>,
        eventHandler: @escaping (ScreenSnapshotEvent) -> Void
    ) -> ScreenSnapshotCancellation {
        let delivery = ScreenSnapshotEventDelivery(eventHandler: eventHandler)
        let contentCache = contentCache
        let requiredDisplayIDs = Set(targets.map(\.displayID))
        let cacheEpoch = cacheEpoch.current

        let task = Task.detached(priority: .userInitiated) {
            guard !Task.isCancelled else { return }

            do {
                let content = try await contentCache.captureContent(
                    requiredDisplayIDs: requiredDisplayIDs,
                    requiredWindowIDs: excludingWindowIDs,
                    cacheEpoch: cacheEpoch
                )
                guard !Task.isCancelled else { return }
                await withTaskGroup(of: ScreenSnapshotEvent.self) { group in
                    for target in targets {
                        group.addTask {
                            await Self.capture(
                                target: target,
                                content: content,
                                excludingPanelIDs: excludingWindowIDs
                            )
                        }
                    }

                    for await event in group {
                        guard !Task.isCancelled else {
                            group.cancelAll()
                            return
                        }
                        delivery.send(event)
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                for target in targets {
                    delivery.send(.failure(displayID: target.displayID, error: error))
                }
            }

            guard !Task.isCancelled else { return }
            delivery.send(.finished)
        }

        return {
            delivery.cancel()
            task.cancel()
        }
    }

    private static func capture(
        target: ScreenSnapshotTarget,
        content: SCShareableContent,
        excludingPanelIDs: Set<CGWindowID>
    ) async -> ScreenSnapshotEvent {
        guard target.bounds.width > 0,
              target.bounds.height > 0,
              target.scale > 0 else {
            return .failure(
                displayID: target.displayID,
                error: ScreenSnapshotProviderError.invalidTarget(displayID: target.displayID)
            )
        }

        guard let display = content.displays.first(where: { $0.displayID == target.displayID }) else {
            return .failure(
                displayID: target.displayID,
                error: ScreenSnapshotProviderError.displayNotFound(displayID: target.displayID)
            )
        }

        let panels = content.windows.filter { excludingPanelIDs.contains($0.windowID) }
        let filter: SCContentFilter
        if panels.count == excludingPanelIDs.count {
            filter = SCContentFilter(display: display, excludingWindows: panels)
        } else {
            // 预热面板可能尚未列入共享窗口。按进程排除才能挡住随后出现的面板，再放回可截图的本应用窗口。
            let pid = ProcessInfo.processInfo.processIdentifier
            guard let app = content.applications.first(where: { $0.processID == pid }) else {
                return .failure(displayID: target.displayID, error: ScreenSnapshotProviderError.excludedWindowsNotFound)
            }
            let otherAppWindows = content.windows.filter {
                $0.owningApplication?.processID == pid && !excludingPanelIDs.contains($0.windowID)
            }
            filter = SCContentFilter(display: display, excludingApplications: [app], exceptingWindows: otherAppWindows)
        }

        let configuration = Self.makeStreamConfiguration(for: target)

        do {
            let image = try await SCScreenshotManager.captureImage(
                contentFilter: filter,
                configuration: configuration
            )
            return .image(displayID: target.displayID, image: image)
        } catch {
            return .failure(displayID: target.displayID, error: error)
        }
    }

    static func makeStreamConfiguration(
        for target: ScreenSnapshotTarget
    ) -> SCStreamConfiguration {
        let configuration = SCStreamConfiguration()
        configuration.width = max(Int(ceil(target.bounds.width * target.scale)), 1)
        configuration.height = max(Int(ceil(target.bounds.height * target.scale)), 1)
        configuration.capturesAudio = false
        configuration.showsCursor = false
        configuration.captureResolution = .best
        // SCScreenshotManager also consults the single-window flag when
        // compositing a display on macOS 26. Set both explicitly, otherwise
        // native window shadows disappear from region screenshots (#167)
        configuration.ignoreShadowsDisplay = false
        configuration.ignoreShadowsSingleWindow = false
        // SCScreenshotManager needs one frame. Keeping the stream default here
        // leaves multiple full-resolution IOSurfaces resident after a 5K
        // capture even though no subsequent frame can be consumed.
        configuration.queueDepth = 1
        return configuration
    }
}

private final class ScreenSnapshotCacheEpoch: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    var current: Int {
        lock.withLock { value }
    }

    func advance() -> Int {
        lock.withLock {
            value += 1
            return value
        }
    }
}

private actor ScreenSnapshotContentCache {
    private struct ContentLoad {
        let id: UUID
        let task: Task<SCShareableContent, Error>
    }

    private var cachedContent: SCShareableContent?
    private var loading: ContentLoad?
    private var activeEpoch = 0

    func captureContent(
        requiredDisplayIDs: Set<CGDirectDisplayID>,
        requiredWindowIDs: Set<CGWindowID> = [],
        cacheEpoch: Int
    ) async throws -> SCShareableContent {
        synchronize(to: cacheEpoch)
        let content = try await displayContent(
            requiredDisplayIDs: requiredDisplayIDs,
            requiredWindowIDs: requiredWindowIDs,
            cacheEpoch: cacheEpoch
        )
        try validate(cacheEpoch)
        return content
    }

    private func displayContent(
        requiredDisplayIDs: Set<CGDirectDisplayID>,
        requiredWindowIDs: Set<CGWindowID>,
        cacheEpoch: Int
    ) async throws -> SCShareableContent {
        try validate(cacheEpoch)
        if let cachedContent,
           isSuitable(
               cachedContent,
               requiredDisplayIDs: requiredDisplayIDs,
               requiredWindowIDs: requiredWindowIDs
           ) {
            return cachedContent
        }
        var content = try await loadFreshContent()
        try validate(cacheEpoch)
        if !isSuitable(
            content,
            requiredDisplayIDs: requiredDisplayIDs,
            requiredWindowIDs: requiredWindowIDs
        ) {
            cachedContent = nil
            content = try await loadFreshContent()
            try validate(cacheEpoch)
        }
        cachedContent = content
        return content
    }

    private func loadFreshContent() async throws -> SCShareableContent {
        if let loading {
            do {
                let content = try await loading.task.value
                if self.loading?.id == loading.id {
                    self.loading = nil
                }
                return content
            } catch {
                if self.loading?.id == loading.id {
                    self.loading = nil
                }
                throw error
            }
        }

        let id = UUID()
        let task = Task.detached(priority: .userInitiated) {
            try await SCShareableContent.excludingDesktopWindows(
                false,
                onScreenWindowsOnly: false
            )
        }
        loading = ContentLoad(id: id, task: task)

        do {
            let content = try await task.value
            if loading?.id == id {
                loading = nil
            }
            return content
        } catch {
            if loading?.id == id {
                loading = nil
            }
            throw error
        }
    }

    private func synchronize(to cacheEpoch: Int) {
        guard cacheEpoch > activeEpoch else { return }
        activeEpoch = cacheEpoch
        cachedContent = nil
        loading?.task.cancel()
        loading = nil
    }

    private func validate(_ cacheEpoch: Int) throws {
        guard cacheEpoch == activeEpoch else {
            throw CancellationError()
        }
    }

    private func isSuitable(
        _ content: SCShareableContent,
        requiredDisplayIDs: Set<CGDirectDisplayID>,
        requiredWindowIDs: Set<CGWindowID>
    ) -> Bool {
        let displayIDs = Set(content.displays.map(\.displayID))
        let windowIDs = Set(content.windows.map(\.windowID))
        return requiredDisplayIDs.isSubset(of: displayIDs)
            && requiredWindowIDs.isSubset(of: windowIDs)
    }
}

private final class ScreenSnapshotEventDelivery: @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private var eventHandler: ((ScreenSnapshotEvent) -> Void)?
    private var isCancelled = false

    init(eventHandler: @escaping (ScreenSnapshotEvent) -> Void) {
        self.eventHandler = eventHandler
    }

    func send(_ event: ScreenSnapshotEvent) {
        lock.lock()
        defer { lock.unlock() }
        guard !isCancelled else { return }
        eventHandler?(event)
    }

    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        isCancelled = true
        eventHandler = nil
    }
}

private enum ScreenSnapshotProviderError: LocalizedError {
    case excludedWindowsNotFound
    case invalidTarget(displayID: CGDirectDisplayID)
    case displayNotFound(displayID: CGDirectDisplayID)

    var errorDescription: String? {
        switch self {
        case .excludedWindowsNotFound:
            return "ScreenCaptureKit selection overlay windows were not found"
        case let .invalidTarget(displayID):
            return "Invalid screen snapshot target for display \(displayID)"
        case let .displayNotFound(displayID):
            return "ScreenCaptureKit display \(displayID) was not found"
        }
    }
}
