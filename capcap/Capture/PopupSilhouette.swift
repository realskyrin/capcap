import AppKit

/// 用同一张透明度图确定弹窗外框、鼠标命中和导出轮廓。像素行和 CG 屏幕坐标均从顶部开始。
struct PopupSilhouette: Sendable {
    let frame: CGRect
    let width: Int
    let height: Int
    let coverage: Data
    private let samples: [UInt8]

    private static func sample(_ image: CGImage) -> [UInt8] {
        let side = 7
        var bytes = [UInt8](repeating: 0, count: side * side * 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let ctx = CGContext(data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8,
                                      bytesPerRow: side * 4, space: space,
                                      bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            ctx.interpolationQuality = .none
            ctx.setBlendMode(.copy)
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        return drawn ? bytes : []
    }

    /// 全屏壳不动时，内部卡片也可能在冻结前后移动。只比较近乎不透明的像素，磨砂背景不参与判定。
    func matchesFrozenPixels(_ image: CGImage) -> Bool? {
        let frozen = Self.sample(image)
        guard samples.count == frozen.count else { return nil }
        var compared = 0
        var different = 0
        var darkest = 255, lightest = 0
        for i in stride(from: 0, to: samples.count, by: 4) where samples[i + 3] >= 240 {
            compared += 1
            let luminance = (Int(samples[i]) + Int(samples[i + 1]) + Int(samples[i + 2])) / 3
            darkest = min(darkest, luminance)
            lightest = max(lightest, luminance)
            if (0..<3).contains(where: { abs(Int(samples[i + $0]) - Int(frozen[i + $0])) > 48 }) { different += 1 }
        }
        guard compared >= 6 else { return nil }
        if different * 2 > compared { return false }
        // 同一片纯色可能只是桌面，不能用它证明已消失的卡片仍在冻结帧里。
        return lightest - darkest >= 28 && different * 4 <= compared ? true : nil
    }

    func contains(_ point: CGPoint) -> Bool {
        guard frame.contains(point) else { return false }
        let x = min(width - 1, Int((point.x - frame.minX) * CGFloat(width) / frame.width))
        let y = min(height - 1, Int((point.y - frame.minY) * CGFloat(height) / frame.height))
        return coverage[y * width + x] >= 128
    }

    func applying(to image: NSImage, captureRect: CGRect) -> NSImage? {
        guard let provider = CGDataProvider(data: coverage as CFData),
              let mask = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8,
                                 bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                 bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                                 provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let source = image.cgImagePreservingBacking() else { return nil }
        let pw = source.width
        let ph = source.height
        let sx = CGFloat(pw) / captureRect.width
        let sy = CGFloat(ph) / captureRect.height
        // 选区部分离屏时仍按原始屏幕坐标对齐蒙版，不能把完整蒙版拉伸到可见部分。
        let maskRect = CGRect(x: (frame.minX - captureRect.minX) * sx, y: (captureRect.maxY - frame.maxY) * sy,
                              width: frame.width * sx, height: frame.height * sy)
        guard let context = CGContext(data: nil, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: source.colorSpace.flatMap { $0.model == .rgb ? $0 : nil }
                                        ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.clip(to: maskRect, mask: mask)
        context.draw(source, in: CGRect(x: 0, y: 0, width: pw, height: ph))
        return context.makeImage().map { NSImage(cgImage: $0, size: image.size) }
    }

    private struct Run {
        let y: Int
        let left: Int
        let right: Int
    }

    /// 按行填充连通区域。队列只记录连续像素段，避免在 Retina 全屏容器上为每个像素分配坐标。
    private static func takeComponent(in values: inout [UInt8], width: Int, seed: Int, minimum: UInt8) -> [Run] {
        func takeRun(at index: Int) -> Run {
            let y = index / width
            let row = y * width
            var left = index - row
            var right = left
            while left > 0 && values[row + left - 1] >= minimum { left -= 1 }
            while right + 1 < width && values[row + right + 1] >= minimum { right += 1 }
            for x in left...right { values[row + x] = 0 }
            return Run(y: y, left: left, right: right)
        }
        var runs = [takeRun(at: seed)]
        var head = 0
        let height = values.count / width
        while head < runs.count {
            let run = runs[head]
            head += 1
            for y in [run.y - 1, run.y + 1] where y >= 0 && y < height {
                var x = run.left
                while x <= run.right {
                    let i = y * width + x
                    if values[i] >= minimum {
                        let adjacent = takeRun(at: i)
                        runs.append(adjacent)
                        x = adjacent.right + 1
                    } else {
                        x += 1
                    }
                }
            }
        }
        return runs
    }

    static func components(in image: NSImage, windowFrame: CGRect, allowFullFrame: Bool) -> [Self] {
        guard !windowFrame.isInfinite, !windowFrame.isNull, windowFrame.width > 0, windowFrame.height > 0,
              windowFrame.minX.isFinite, windowFrame.minY.isFinite,
              let source = image.cgImagePreservingBacking(), WindowEffects.hasAlpha(source),
              let alpha = WindowEffects.alphaBytes(from: source, width: source.width, height: source.height)
        else { return [] }
        let width = source.width
        let sx = windowFrame.width / CGFloat(width)
        let sy = windowFrame.height / CGFloat(source.height)
        var remaining = alpha
        if !allowFullFrame {
            // 全屏壳也可能有均匀的半透明遮罩。用四边共同的透明度扣掉遮罩，让卡片彼此独立。
            var border = [UInt8]()
            for n in 0..<32 {
                let x = (width - 1) * n / 31
                let y = (source.height - 1) * n / 31
                border += [alpha[x], alpha[(source.height - 1) * width + x],
                           alpha[y * width], alpha[y * width + width - 1]]
            }
            border.sort()
            if let base = border.first, base > 3, Int(border[border.count * 7 / 8]) - Int(base) <= 2 {
                let cutoff = min(255, Int(base) + 2)
                for i in remaining.indices where remaining[i] <= cutoff { remaining[i] = 0 }
            }
        }
        var bodies = [Self]()
        for i in remaining.indices where remaining[i] >= 4 {
            let island = takeComponent(in: &remaining, width: width, seed: i, minimum: 4)
            // 每个主体单独估算透明度。半透明卡片上的不透明文字、外沿阴影不能决定整张卡片的阈值。
            var histogram = [Int](repeating: 0, count: 256)
            var count = 0
            var left = width, right = 0, top = source.height, bottom = 0
            for run in island {
                left = min(left, run.left)
                right = max(right, run.right)
                top = min(top, run.y)
                bottom = max(bottom, run.y)
                count += run.right - run.left + 1
                for x in run.left...run.right { histogram[Int(alpha[run.y * width + x])] += 1 }
            }
            guard count >= 4 else { continue }
            var peak = 255
            var covered = histogram[peak]
            while covered < max(1, count / 4) && peak > 4 {
                peak -= 1
                covered += histogram[peak]
            }
            if peak >= 230 { peak = 255 }
            let minimum = UInt8(max(4, (peak + 1) / 2))
            let stride = right - left + 1
            var core = [UInt8](repeating: 0, count: stride * (bottom - top + 1))
            for run in island {
                for x in run.left...run.right {
                    core[(run.y - top) * stride + x - left] = alpha[run.y * width + x]
                }
            }
            // 两张卡片的软阴影可能相连，去除阴影后再拆分一次。
            for seed in core.indices where core[seed] >= minimum {
                let runs = takeComponent(in: &core, width: stride, seed: seed, minimum: minimum)
                guard let x0 = runs.map(\.left).min(), let x1 = runs.map(\.right).max(),
                      let y0 = runs.map(\.y).min(), let y1 = runs.map(\.y).max() else { continue }
                let w = x1 - x0 + 1
                let h = y1 - y0 + 1
                let frame = CGRect(x: windowFrame.minX + CGFloat(left + x0) * sx,
                                   y: windowFrame.minY + CGFloat(top + y0) * sy,
                                   width: CGFloat(w) * sx, height: CGFloat(h) * sy)
                let pixels = runs.reduce(0) { $0 + $1.right - $1.left + 1 }
                guard frame.width >= 3, frame.height >= 3, pixels >= 4,
                      Double(pixels) >= Double(w * h) * 0.35,
                      allowFullFrame || Double(w * h) < Double(alpha.count) * 0.8 else { continue }
                var coverage = Data(count: w * h)
                for run in runs {
                    for y in max(y0, run.y - 1)...min(y1, run.y + 1) {
                        for x in max(x0, run.left - 1)...min(x1, run.right + 1) {
                            let a = Int(alpha[(top + y) * width + left + x])
                            // 保留抗锯齿边线。RGB 已含磨砂背景，只施加归一化覆盖率。
                            if y == run.y && x >= run.left && x <= run.right || a < Int(minimum) {
                                coverage[(y - y0) * w + x - x0] = UInt8(min(255, (a * 255 + peak / 2) / peak))
                            }
                        }
                    }
                }
                let bounds = CGRect(x: left + x0, y: top + y0, width: w, height: h)
                bodies.append(Self(frame: frame, width: w, height: h, coverage: coverage,
                                   samples: source.cropping(to: bounds).map(sample) ?? []))
            }
        }
        return bodies
    }
}
