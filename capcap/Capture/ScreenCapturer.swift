import AppKit
import ScreenCaptureKit

struct ScreenCapturer {
    /// 一轮滚动只枚举一次窗口；新增提示窗口改变排除列表时才刷新，避免漏截排除规则
    final class ContentSession: @unchecked Sendable {
        // 超时帧的后台任务可能晚返回，缓存读写和结束标记必须同步
        private let lock = NSLock()
        private var content: SCShareableContent?
        private var excludedWindowNumbers: [CGWindowID] = []
        private var isFinished = false

        func cachedContent(excluding windowNumbers: [CGWindowID]) throws -> SCShareableContent? {
            lock.lock()
            defer { lock.unlock() }
            guard !isFinished else { throw CancellationError() }
            return excludedWindowNumbers == windowNumbers ? content : nil
        }

        func store(_ content: SCShareableContent, excluding windowNumbers: [CGWindowID]) throws {
            lock.lock()
            defer { lock.unlock() }
            guard !isFinished else { throw CancellationError() }
            self.content = content
            excludedWindowNumbers = windowNumbers
        }

        func finish() {
            lock.lock()
            defer { lock.unlock() }
            isFinished = true
            content = nil
        }
    }

    /// - Parameter excludingWindowNumbers: window numbers (`NSWindow.windowNumber`)
    ///   to omit from the capture — used so capcap's own scroll-capture chrome
    ///   (e.g. the on-screen hint toast) is never baked into a captured frame.
    static func capture(
        rect: CGRect,
        screen: NSScreen,
        excludingWindowNumbers: [CGWindowID] = [],
        contentSession: ContentSession? = nil,
        timeout: TimeInterval? = nil
    ) -> NSImage? {
        guard rect.width > 0, rect.height > 0 else { return nil }
        let excludedWindowNumbers = effectiveExcludedWindowNumbers(excludingWindowNumbers)
        let requestedDisplayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        let screenScale = screen.backingScaleFactor

        let resultBox = CaptureResultBox()
        let semaphore = DispatchSemaphore(value: 0)

        // The headless agent entrypoint calls this bridge on the process main
        // thread. A regular Task inherits that executor and cannot start while
        // the main thread is blocked by the semaphore below.
        let task = Task.detached {
            do {
                let image = try await captureAsync(
                    rect: rect,
                    requestedDisplayID: requestedDisplayID,
                    screenScale: screenScale,
                    excludingWindowNumbers: excludedWindowNumbers,
                    contentSession: contentSession
                )
                resultBox.set(image)
            } catch {}
            semaphore.signal()
        }

        if let timeout {
            let waitResult = semaphore.wait(timeout: .now() + .milliseconds(max(1, Int(timeout * 1000))))
            if waitResult == .timedOut {
                task.cancel()
                return nil
            }
        } else {
            semaphore.wait()
        }
        return resultBox.get()
    }

    private static func effectiveExcludedWindowNumbers(_ windowNumbers: [CGWindowID]) -> [CGWindowID] {
        var seen = Set<CGWindowID>()
        return (windowNumbers + ToastWindow.captureExcludedWindowNumbers).filter { windowNumber in
            windowNumber > 0 && seen.insert(windowNumber).inserted
        }
    }

    /// Synchronous bridge retained for the headless agent command, which runs
    /// capture work outside the interactive overlay path.
    static func capture(
        windowID: CGWindowID,
        pointSize: NSSize? = nil,
        timeout: TimeInterval? = nil
    ) -> NSImage? {
        let resultBox = CaptureResultBox()
        let semaphore = DispatchSemaphore(value: 0)

        let task = Task.detached {
            do {
                let image = try await captureWindowAsync(windowID: windowID, pointSize: pointSize)
                resultBox.set(image)
            } catch {}
            semaphore.signal()
        }

        if let timeout {
            let waitResult = semaphore.wait(timeout: .now() + .milliseconds(max(1, Int(timeout * 1000))))
            if waitResult == .timedOut {
                task.cancel()
                return nil
            }
        } else {
            semaphore.wait()
        }
        return resultBox.get()
    }

    static func isEffectivelyTransparent(_ image: NSImage, alphaThreshold: UInt8 = 3) -> Bool {
        guard let cgImage = image.cgImagePreservingBacking() else { return false }

        switch cgImage.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast:
            return false
        default:
            break
        }

        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else { return true }

        let sampleMaxDimension = 32
        let sampleScale = min(
            1,
            CGFloat(sampleMaxDimension) / CGFloat(max(width, height))
        )
        let sampleWidth = max(1, Int(ceil(CGFloat(width) * sampleScale)))
        let sampleHeight = max(1, Int(ceil(CGFloat(height) * sampleScale)))
        let bytesPerPixel = 4
        let bytesPerRow = sampleWidth * bytesPerPixel
        var rgba = [UInt8](repeating: 0, count: bytesPerRow * sampleHeight)

        let drewImage = rgba.withUnsafeMutableBytes { ptr -> Bool in
            guard let context = CGContext(
                data: ptr.baseAddress,
                width: sampleWidth,
                height: sampleHeight,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                return false
            }

            context.interpolationQuality = .medium
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: sampleWidth, height: sampleHeight))
            return true
        }

        guard drewImage else { return false }

        for index in stride(from: 3, to: rgba.count, by: bytesPerPixel) {
            if rgba[index] > alphaThreshold {
                return false
            }
        }
        return true
    }

    private static func captureAsync(
        rect: CGRect,
        requestedDisplayID: CGDirectDisplayID?,
        screenScale: CGFloat,
        excludingWindowNumbers: [CGWindowID],
        contentSession: ContentSession?
    ) async throws -> NSImage? {
        let content: SCShareableContent
        if let cached = try contentSession?.cachedContent(excluding: excludingWindowNumbers) {
            content = cached
        } else {
            content = try await SCShareableContent.current
            // 超时的枚举不能在后台完成后继续抓屏，结束的会话也不能重新填入缓存
            try Task.checkCancellation()
            try contentSession?.store(content, excluding: excludingWindowNumbers)
        }
        try Task.checkCancellation()
        let excludedWindows = excludingWindowNumbers.isEmpty
            ? []
            : content.windows.filter { excludingWindowNumbers.contains($0.windowID) }

        // Find the matching SCDisplay for this screen
        guard let display = content.displays.first(where: { display in
            display.displayID == requestedDisplayID
        }) else {
            // Fallback: use first display
            guard let display = content.displays.first else { return nil }
            return try await captureDisplay(
                display,
                rect: rect,
                scale: screenScale,
                excludingWindows: excludedWindows
            )
        }

        return try await captureDisplay(
            display,
            rect: rect,
            scale: screenScale,
            excludingWindows: excludedWindows
        )
    }

    static func captureWindowAsync(
        windowID: CGWindowID,
        pointSize: NSSize?,
        preparedContent: SCShareableContent? = nil
    ) async throws -> NSImage? {
        let content: SCShareableContent
        if let preparedContent {
            content = preparedContent
        } else {
            content = try await SCShareableContent.current
        }
        guard let window = content.windows.first(where: { $0.windowID == windowID }) else {
            return nil
        }

        let filter = SCContentFilter(desktopIndependentWindow: window)
        let scale = max(CGFloat(filter.pointPixelScale), 1)
        let contentSize = filter.contentRect.size

        // Backing-store dimensions come from the ScreenCaptureKit content rect,
        // not from `pointSize`. `pointSize` is the overlay selection rect — a
        // separately measured quantity (CGWindowList frame vs ScreenCaptureKit
        // contentRect) that diverges from the real window content by sub-point
        // rounding and titlebar handling, most visibly on browsers. Tagging the
        // NSImage with it left the logical size larger than its backing pixels,
        // so rendering/export exposed a transparent strip on the right edge
        // (issue #135). `windowImage(from:scale:)` now derives the logical size
        // from the captured CGImage's own pixel dimensions, so the image is
        // always self-consistent at the display scale. `pointSize` is retained
        // on the signature only for call-site stability.
        let pixelWidth = max(Int(ceil(contentSize.width * scale)), 1)
        let pixelHeight = max(Int(ceil(contentSize.height * scale)), 1)

        let config = SCStreamConfiguration()
        config.width = pixelWidth
        config.height = pixelHeight
        config.capturesAudio = false
        config.showsCursor = false
        config.captureResolution = .best
        config.ignoreShadowsSingleWindow = true
        config.shouldBeOpaque = false
        config.queueDepth = 1

        let image = try await SCScreenshotManager.captureImage(
            contentFilter: filter,
            configuration: config
        )

        return windowImage(from: image, scale: scale)
    }

    /// Wrap a captured window `CGImage` in an `NSImage` whose logical size is
    /// derived from the image's own backing pixel dimensions (not from any
    /// overlay selection rect), so it is always self-consistent at `scale`:
    /// rendered at its logical size, it reproduces exactly its pixel count,
    /// with no edge overhang into transparent space (issue #135, browser
    /// auto-snap right blank strip). Tagging from the actual `CGImage` width
    /// — rather than the requested `config.width` — also stays correct if
    /// ScreenCaptureKit ever returns a pixel count that differs from the
    /// request (e.g. under `captureResolution = .best`).
    static func windowImage(from cgImage: CGImage, scale: CGFloat) -> NSImage {
        let imageSize = NSSize(
            width: logicalSize(forPixelWidth: cgImage.width, scale: scale),
            height: logicalSize(forPixelWidth: cgImage.height, scale: scale)
        )
        return NSImage(cgImage: cgImage, size: imageSize)
    }

    /// Convert a backing-store pixel extent to the logical (point) extent that
    /// maps onto exactly that many pixels at `scale` — the inverse of the
    /// `ceil(points * scale)` rounding used to size a window capture. Tagging
    /// an `NSImage` with sizes produced by this helper keeps it self-consistent:
    /// rendered at its logical size at `scale`, it reproduces exactly its
    /// backing pixel count, so no edge overhangs into transparent space.
    static func logicalSize(forPixelWidth pixelWidth: Int, scale: CGFloat) -> CGFloat {
        CGFloat(max(pixelWidth, 0)) / max(scale, 1)
    }

    /// Display-region stream configuration used by region and scrolling captures.
    /// `captureResolution` is `.best` so a Retina display records native pixels.
    /// The ScreenCaptureKit default `.automatic` captures nominal pixels and
    /// scales them into the 2x buffer, which softens scrolling screenshots
    /// (issue #180). The returned image is still tagged with the requested
    /// point size; only the backing pixels change.
    static func makeDisplayCaptureConfiguration(
        rect: CGRect,
        localRect: CGRect,
        scale: CGFloat
    ) -> SCStreamConfiguration {
        let scale = max(scale, 1)
        let config = SCStreamConfiguration()
        config.ignoreShadowsDisplay = false
        config.ignoreShadowsSingleWindow = false
        config.sourceRect = localRect
        config.width = max(Int(ceil(rect.width * scale)), 1)
        config.height = max(Int(ceil(rect.height * scale)), 1)
        config.capturesAudio = false
        config.showsCursor = false
        config.captureResolution = .best
        return config
    }

    private static func captureDisplay(
        _ display: SCDisplay,
        rect: CGRect,
        scale: CGFloat,
        excludingWindows: [SCWindow]
    ) async throws -> NSImage? {
        let filter = SCContentFilter(display: display, excludingWindows: excludingWindows)

        // sourceRect must be in the display's local coordinate space (top-left
        // origin of *this* display), not the global CG coordinate space. For
        // extended displays whose CGDisplayBounds origin is non-zero, passing
        // the global rect captures the wrong region (or nothing).
        let displayBounds = CGDisplayBounds(display.displayID)
        let localRect = CGRect(
            x: rect.origin.x - displayBounds.origin.x,
            y: rect.origin.y - displayBounds.origin.y,
            width: rect.width,
            height: rect.height
        )

        let config = makeDisplayCaptureConfiguration(
            rect: rect,
            localRect: localRect,
            scale: scale
        )

        let image = try await SCScreenshotManager.captureImage(
            contentFilter: filter,
            configuration: config
        )

        return NSImage(cgImage: image, size: NSSize(width: rect.width, height: rect.height))
    }

    /// Crop a region from a pre-captured full-screen CGImage (e.g. from CGDisplayCreateImage).
    static func crop(from snapshot: CGImage, captureRect: CGRect, screen: NSScreen) -> NSImage? {
        guard captureRect.width > 0, captureRect.height > 0 else { return nil }
        guard let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else {
            return nil
        }
        let displayBounds = CGDisplayBounds(displayID)

        // 只将实际裁出的像素标为可见交集的逻辑尺寸，避免部分离屏的图像被撑大。
        let visible = displayBounds.intersection(captureRect)
        guard !visible.isNull, let cropped = cropPixels(snapshot, frame: visible, display: displayBounds) else { return nil }
        return NSImage(cgImage: cropped, size: visible.size)
    }

    static func pixelRect(_ frame: CGRect, relativeTo origin: CGPoint, scaleX: CGFloat, scaleY: CGFloat) -> CGRect {
        CGRect(x: (frame.minX - origin.x) * scaleX, y: (frame.minY - origin.y) * scaleY,
               width: frame.width * scaleX, height: frame.height * scaleY).integral
    }

    private static func cropPixels(_ image: CGImage, frame: CGRect, display: CGRect) -> CGImage? {
        image.cropping(to: pixelRect(frame, relativeTo: display.origin,
                                     scaleX: CGFloat(image.width) / display.width,
                                     scaleY: CGFloat(image.height) / display.height))
    }

    /// 使用涉及的全部冻结屏幕；混合倍率取最高倍率，屏幕之间没有桌面像素的间隙保留透明。
    static func frozenImage(for frame: CGRect, displays: [ScreenSnapshotTarget],
                            snapshots: [CGDirectDisplayID: CGImage]) -> NSImage? {
        let parts = displays.filter { $0.bounds.intersects(frame) }
        guard let reference = parts.max(by: { $0.scale < $1.scale }), !frame.isEmpty,
              parts.allSatisfy({ snapshots[$0.displayID] != nil }),
              let referenceImage = snapshots[reference.displayID] else { return nil }
        if reference.bounds.contains(frame) {
            return cropPixels(referenceImage, frame: frame, display: reference.bounds).map { NSImage(cgImage: $0, size: frame.size) }
        }
        let scale = reference.scale
        let grid = pixelRect(frame, relativeTo: reference.bounds.origin, scaleX: scale, scaleY: scale)
        guard let context = CGContext(data: nil, width: Int(grid.width), height: Int(grid.height),
                                      bitsPerComponent: 8, bytesPerRow: 0,
                                      space: referenceImage.colorSpace.flatMap { $0.model == .rgb ? $0 : nil }
                                        ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        for part in parts {
            let visible = frame.intersection(part.bounds)
            guard let image = snapshots[part.displayID], let crop = cropPixels(image, frame: visible, display: part.bounds) else { return nil }
            let rect = pixelRect(visible, relativeTo: reference.bounds.origin, scaleX: scale, scaleY: scale)
            context.draw(crop, in: CGRect(x: rect.minX - grid.minX, y: grid.maxY - rect.maxY, width: rect.width, height: rect.height))
        }
        return context.makeImage().map { NSImage(cgImage: $0, size: frame.size) }
    }

    private final class CaptureResultBox: @unchecked Sendable {
        private let lock = NSLock()
        private var image: NSImage?

        func set(_ image: NSImage?) {
            lock.lock()
            self.image = image
            lock.unlock()
        }

        func get() -> NSImage? {
            lock.lock()
            defer { lock.unlock() }
            return image
        }
    }
}
