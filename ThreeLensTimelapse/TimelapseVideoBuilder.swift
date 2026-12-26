import Foundation
import AVFoundation
import UIKit
import Photos

enum TimelapseVideoError: LocalizedError {
    case noFrames
    case cannotAddInput
    case pixelBufferFailed
    case writerFailed(String)
    case photoPermissionDenied
    case photoSaveFailed

    var errorDescription: String? {
        switch self {
        case .noFrames: return "没有可用的照片帧"
        case .cannotAddInput: return "无法创建视频写入器输入"
        case .pixelBufferFailed: return "无法创建像素缓冲"
        case .writerFailed(let message): return "视频写入失败：\(message)"
        case .photoPermissionDenied: return "没有相册写入权限"
        case .photoSaveFailed: return "保存到相册失败"
        }
    }
}

enum TimelapseVideoBuilder {
    static func buildVideo(
        frameURLs: [URL],
        outputURL: URL,
        fps: Int = 30,
        progress: ((Double) -> Void)? = nil
    ) async throws {
        guard !frameURLs.isEmpty else { throw TimelapseVideoError.noFrames }
        guard let firstImage = UIImage(contentsOfFile: frameURLs[0].path) else {
            throw TimelapseVideoError.noFrames
        }

        let targetSize = self.targetSize(for: firstImage.size, maxDimension: 1920)
        let width = Int(targetSize.width)
        let height = Int(targetSize.height)

        if FileManager.default.fileExists(atPath: outputURL.path) {
            try? FileManager.default.removeItem(at: outputURL)
        }

        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 8_000_000,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel
            ]
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        input.expectsMediaDataInRealTime = false

        let bufferAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: bufferAttributes
        )

        guard writer.canAdd(input) else { throw TimelapseVideoError.cannotAddInput }
        writer.add(input)
        guard writer.startWriting() else {
            throw TimelapseVideoError.writerFailed(writer.error?.localizedDescription ?? "startWriting 失败")
        }
        writer.startSession(atSourceTime: .zero)

        var appendedFrames = 0
        for (index, url) in frameURLs.enumerated() {
            if Task.isCancelled {
                writer.cancelWriting()
                throw CancellationError()
            }
            let image = UIImage(contentsOfFile: url.path) ?? firstImage
            let pixelBuffer = try makePixelBuffer(
                image: image,
                size: targetSize,
                pool: adaptor.pixelBufferPool
            )

            while !input.isReadyForMoreMediaData {
                try await Task.sleep(nanoseconds: 5_000_000)
                if writer.status == .failed {
                    throw TimelapseVideoError.writerFailed(writer.error?.localizedDescription ?? "写入失败")
                }
            }

            let presentationTime = CMTime(value: CMTimeValue(appendedFrames), timescale: CMTimeScale(fps))
            guard adaptor.append(pixelBuffer, withPresentationTime: presentationTime) else {
                throw TimelapseVideoError.writerFailed(writer.error?.localizedDescription ?? "append 失败")
            }
            appendedFrames += 1
            progress?(Double(index + 1) / Double(frameURLs.count))
        }

        input.markAsFinished()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writer.finishWriting {
                continuation.resume()
            }
        }

        if writer.status != .completed {
            throw TimelapseVideoError.writerFailed(writer.error?.localizedDescription ?? "writer 状态异常")
        }
    }

    private static func targetSize(for imageSize: CGSize, maxDimension: CGFloat) -> CGSize {
        let longest = max(imageSize.width, imageSize.height)
        let scale = longest > maxDimension ? maxDimension / longest : 1.0
        var width = max(2, Int((imageSize.width * scale).rounded()))
        var height = max(2, Int((imageSize.height * scale).rounded()))
        if width % 2 != 0 { width -= 1 }
        if height % 2 != 0 { height -= 1 }
        return CGSize(width: width, height: height)
    }

    private static func makePixelBuffer(
        image: UIImage,
        size: CGSize,
        pool: CVPixelBufferPool?
    ) throws -> CVPixelBuffer {
        var pixelBuffer: CVPixelBuffer?
        if let pool {
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixelBuffer)
        }
        if pixelBuffer == nil {
            let attributes: [String: Any] = [
                kCVPixelBufferCGImageCompatibilityKey as String: true,
                kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
            ]
            CVPixelBufferCreate(
                nil,
                Int(size.width),
                Int(size.height),
                kCVPixelFormatType_32BGRA,
                attributes as CFDictionary,
                &pixelBuffer
            )
        }
        guard let buffer = pixelBuffer else { throw TimelapseVideoError.pixelBufferFailed }

        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let baseAddress = CVPixelBufferGetBaseAddress(buffer) else {
            throw TimelapseVideoError.pixelBufferFailed
        }

        let width = Int(size.width)
        let height = Int(size.height)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        guard let context = CGContext(
            data: baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else {
            throw TimelapseVideoError.pixelBufferFailed
        }

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let normalized = renderer.image { rendererContext in
            rendererContext.cgContext.setFillColor(UIColor.black.cgColor)
            rendererContext.cgContext.fill(CGRect(origin: .zero, size: size))
            let rect = aspectFitRect(imageSize: image.size, in: CGRect(origin: .zero, size: size))
            image.draw(in: rect)
        }
        guard let cgImage = normalized.cgImage else {
            throw TimelapseVideoError.pixelBufferFailed
        }

        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return buffer
    }

    private static func aspectFitRect(imageSize: CGSize, in rect: CGRect) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0 else { return rect }
        let scale = min(rect.width / imageSize.width, rect.height / imageSize.height)
        let width = imageSize.width * scale
        let height = imageSize.height * scale
        return CGRect(
            x: rect.midX - width / 2,
            y: rect.midY - height / 2,
            width: width,
            height: height
        )
    }
}

enum PhotoLibrarySaver {
    static func saveVideo(at url: URL) async throws {
        let status = await withCheckedContinuation { (continuation: CheckedContinuation<PHAuthorizationStatus, Never>) in
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                continuation.resume(returning: status)
            }
        }
        guard status == .authorized || status == .limited else {
            throw TimelapseVideoError.photoPermissionDenied
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            }) { success, error in
                if success {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: error ?? TimelapseVideoError.photoSaveFailed)
                }
            }
        }
    }
}
