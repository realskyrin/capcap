import CoreGraphics
import Vision

/// 没有独立窗口或 AX 角色的自绘弹层，只从冻结像素中采纳多条边都有弹窗投影的矩形。
enum FrozenPopupDetector {
    static func frames(in source: CGImage, display: CGRect) -> [CGRect] {
        let scale = min(1, 960 / CGFloat(max(source.width, source.height)))
        let width = max(1, Int(CGFloat(source.width) * scale))
        let height = max(1, Int(CGFloat(source.height) * scale))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let bytes = context.data?.assumingMemoryBound(to: UInt8.self) else { return [] }
        context.interpolationQuality = .medium
        context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let thumbnail = context.makeImage() else { return [] }

        let request = VNDetectRectanglesRequest()
        request.minimumAspectRatio = 0.10
        request.minimumSize = 0.045
        request.minimumConfidence = 0.75
        request.quadratureTolerance = 4
        request.maximumObservations = 24
        guard (try? VNImageRequestHandler(cgImage: thumbnail).perform([request])) != nil else { return [] }

        func brightness(_ x: Int, _ y: Int) -> Int? {
            guard x >= 0, y >= 0, x < width, y < height else { return nil }
            return Int(bytes[y * width + x])
        }
        func shadowAlongEdge(x: Int, y: Int, length: Int, dx: Int, dy: Int) -> Bool {
            var matches = 0
            for n in 1...5 {
                let offset = length * n / 6
                let u = x + abs(dy) * offset
                let v = y + abs(dx) * offset
                guard let inside = brightness(u - dx * 3, v - dy * 3),
                      let near = brightness(u + dx * 2, v + dy * 2),
                      let middle = brightness(u + dx * 5, v + dy * 5),
                      let far = brightness(u + dx * 10, v + dy * 10) else { continue }
                // 投影需要由近到远连续变亮，只有硬边或照片内部的普通矩形不足以抢占宿主。
                if abs(inside - near) >= 16, middle > near + 2, far >= middle, far >= near + 7 {
                    matches += 1
                }
            }
            return matches >= 4
        }
        return (request.results ?? []).compactMap { observation in
            let b = observation.boundingBox
            let left = Int((b.minX * CGFloat(width)).rounded())
            let right = Int((b.maxX * CGFloat(width)).rounded())
            let top = Int(((1 - b.maxY) * CGFloat(height)).rounded())
            let bottom = Int(((1 - b.minY) * CGFloat(height)).rounded())
            let w = right - left, h = bottom - top
            guard w >= 12, h >= 10 else { return nil }
            let evidence = [shadowAlongEdge(x: left, y: top, length: w, dx: 0, dy: -1),
                            shadowAlongEdge(x: left, y: bottom, length: w, dx: 0, dy: 1),
                            shadowAlongEdge(x: left, y: top, length: h, dx: -1, dy: 0),
                            shadowAlongEdge(x: right, y: top, length: h, dx: 1, dy: 0)]
            guard evidence.filter({ $0 }).count >= 3 else { return nil }
            return CGRect(x: display.minX + b.minX * display.width, y: display.minY + (1 - b.maxY) * display.height,
                          width: b.width * display.width, height: b.height * display.height)
        }
    }
}
