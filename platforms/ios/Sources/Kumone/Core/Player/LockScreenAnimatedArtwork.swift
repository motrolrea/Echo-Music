#if os(iOS)
import AVFoundation
import MediaPlayer
import UIKit

/// iOS 26 lock-screen "immersive" cover: the system plays a looping video behind
/// the Now Playing controls (the same mechanism Apple Music uses). Third-party
/// apps hand it an `MPMediaItemAnimatedArtwork`; for songs that only have a still
/// cover we render a short seamless loop (slow breathing zoom) in 3:4 and 1:1.
@available(iOS 26.0, *)
enum LockScreenAnimatedArtwork {
    private static func variants(lowResolution: Bool) -> [(name: String, size: CGSize)] {
        lowResolution
            ? [("3x4", CGSize(width: 480, height: 640)),
               ("1x1", CGSize(width: 720, height: 720))]
            : [("3x4", CGSize(width: 720, height: 960)),
               ("1x1", CGSize(width: 960, height: 960))]
    }

    /// Animated artwork keyed by variant name ("3x4", "1x1").
    static func artworks(for image: UIImage, key: String,
                         lowResolution: Bool) async -> [String: MPMediaItemAnimatedArtwork] {
        var result: [String: MPMediaItemAnimatedArtwork] = [:]
        let variants = self.variants(lowResolution: lowResolution)
        let qualityTag = lowResolution ? "lo" : "hi"
        // Both loops are rendered at the same time (they used to be rendered one after the other).
        let first = variants[0], second = variants[1]
        async let firstURL = renderVideo(image: image, size: first.size,
                                         identifier: "\(stableHash(key))-\(qualityTag)-\(first.name)",
                                         lowResolution: lowResolution)
        async let secondURL = renderVideo(image: image, size: second.size,
                                          identifier: "\(stableHash(key))-\(qualityTag)-\(second.name)",
                                          lowResolution: lowResolution)
        let rendered = await [firstURL, secondURL]
        for (variant, rendered) in zip(variants, rendered) {
            let identifier = "\(stableHash(key))-\(qualityTag)-\(variant.name)"
            guard let url = rendered else { continue }
            let preview = aspectFill(image, size: variant.size, scale: 1)
            let artwork = MPMediaItemAnimatedArtwork(
                artworkID: identifier,
                previewImageRequestHandler: { _ in preview },
                videoAssetFileURLRequestHandler: { _ in url }
            )
            result[variant.name] = artwork
        }
        return result
    }

    /// 切换清晰度或想强制重新生成时，清掉已渲染的视频。
    static func clearCache() {
        try? FileManager.default.removeItem(at: directory)
    }

    private static func stableHash(_ text: String) -> String {
        var hash: UInt64 = 14695981039346656037
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1099511628211
        }
        return String(hash, radix: 16)
    }

    private static var directory: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LockScreenArtwork", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    private static func trimCache(keeping keep: Int = 16) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let sorted = files.sorted {
            let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return a > b
        }
        for file in sorted.dropFirst(keep) { try? fm.removeItem(at: file) }
    }

    private static func aspectFill(_ image: UIImage, size: CGSize, scale: CGFloat) -> UIImage {
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { _ in
            let ratio = max(size.width / image.size.width, size.height / image.size.height) * scale
            let drawSize = CGSize(width: image.size.width * ratio, height: image.size.height * ratio)
            image.draw(in: CGRect(x: (size.width - drawSize.width) / 2, y: (size.height - drawSize.height) / 2,
                                  width: drawSize.width, height: drawSize.height))
        }
    }

    /// `UIImage.cgImage` 是未应用 EXIF 方向的原始位图；封面若带 180°/镜像方向，
    /// 直接写进视频就会出现上下颠倒 + 镜像。先重绘成 .up 再取位图。
    private static func uprightCGImage(_ image: UIImage) -> CGImage? {
        guard let cgImage = image.cgImage else { return nil }
        guard image.imageOrientation != .up else { return cgImage }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let normalized = UIGraphicsImageRenderer(size: image.size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: image.size))
        }
        return normalized.cgImage
    }

    private static func renderVideo(image: UIImage, size: CGSize, identifier: String,
                                    lowResolution: Bool) async -> URL? {
        let url = directory.appendingPathComponent("\(identifier).mp4")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        return await Task.detached(priority: .utility) { () -> URL? in
            try? FileManager.default.removeItem(at: url)
            guard let cgImage = Self.uprightCGImage(image),
                  let writer = try? AVAssetWriter(outputURL: url, fileType: .mp4) else { return nil }
            let width = Int(size.width)
            let height = Int(size.height)
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: lowResolution ? 1_200_000 : 3_000_000
                ]
            ])
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(
                assetWriterInput: input,
                sourcePixelBufferAttributes: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferWidthKey as String: width,
                    kCVPixelBufferHeightKey as String: height
                ])
            guard writer.canAdd(input) else { return nil }
            writer.add(input)
            guard writer.startWriting() else { return nil }
            writer.startSession(atSourceTime: .zero)

            let fps: Int32 = 24
            // 6 秒一个完整循环，接近 QQ 音乐动态封面的节奏（原来是 4 秒）。
            let frames = 144
            let imageWidth = CGFloat(cgImage.width)
            let imageHeight = CGFloat(cgImage.height)
            let fill = max(CGFloat(width) / imageWidth, CGFloat(height) / imageHeight)
            for index in 0..<frames {
                // 写入器失败时不要无限忙等，最多等 2 秒就收工，避免占满 CPU。
                var waited = 0.0
                while !input.isReadyForMoreMediaData && waited < 2 {
                    Thread.sleep(forTimeInterval: 0.004)
                    waited += 0.004
                }
                guard input.isReadyForMoreMediaData else { break }
                guard let pool = adaptor.pixelBufferPool else { break }
                var buffer: CVPixelBuffer?
                CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
                guard let buffer else { break }
                CVPixelBufferLockBaseAddress(buffer, [])
                if let context = CGContext(
                    data: CVPixelBufferGetBaseAddress(buffer),
                    width: width, height: height, bitsPerComponent: 8,
                    bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
                    // A full breathing cycle (in and back out) makes the loop seamless.
                    let phase = 0.5 - 0.5 * cos(2 * Double.pi * Double(index) / Double(frames))
                    // 推近幅度从 7% 提到 14%，并叠加轻微上下漂移，锁屏上才能明显看出「动态」。
                    let zoom = fill * CGFloat(1.0 + 0.14 * phase)
                    let drawWidth = imageWidth * zoom
                    let drawHeight = imageHeight * zoom
                    let drift = CGFloat(height) * 0.02 * CGFloat(sin(2 * Double.pi * Double(index) / Double(frames)))
                    context.interpolationQuality = .high
                    // CGContext 与 CVPixelBuffer 都是自上而下的行序，不能再翻一次，
                    // 否则锁屏上会上下颠倒并镜像。
                    context.draw(cgImage, in: CGRect(x: (CGFloat(width) - drawWidth) / 2,
                                                     y: (CGFloat(height) - drawHeight) / 2 + drift,
                                                     width: drawWidth, height: drawHeight))
                }
                CVPixelBufferUnlockBaseAddress(buffer, [])
                adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: fps))
            }
            input.markAsFinished()
            await writer.finishWriting()
            guard writer.status == .completed else {
                try? FileManager.default.removeItem(at: url)
                return nil
            }
            trimCache()
            return url
        }.value
    }
}
#endif
