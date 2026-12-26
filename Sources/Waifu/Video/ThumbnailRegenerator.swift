import AVFoundation
import CoreImage
import CoreMedia
import Foundation

/// Rebuilds evicted thumbnails from the source video without retaining decoded frames.
final class ThumbnailRegenerator: @unchecked Sendable {
    static let shared = ThumbnailRegenerator()

    private init() {}

    func jpegData(for url: URL, timeSeconds: Double, analysisWidth: Int) async throws -> Data {
        let (url, timeSeconds) = VideoCollection.resolve(url, seconds: timeSeconds)
        if PhotosMedia.isPhotos(url) {
            let image = try await PhotosMedia.shared.analysisImage(url, seconds: timeSeconds, maxPixelSize: analysisWidth, allowNetwork: false)
            try Task.checkCancellation()
            let picture = image.cropping(to: FramePictureArea.bounds(image)) ?? image
            let input = CIImage(cgImage: picture)
            let scale = min(1, CGFloat(analysisWidth) / max(input.extent.width, input.extent.height))
            let scaled = input.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            guard let output = CIContext(options: [.cacheIntermediates: false]).createCGImage(scaled, from: scaled.extent) else {
                throw PhotosMedia.failure("Could not regenerate the Photos thumbnail.")
            }
            try Task.checkCancellation()
            return try ThumbnailCache.encodeJPEG(output)
        }
        try Task.checkCancellation()
        // Each request owns its decoder: cancelling an offscreen frame must not
        // cancel another visible frame from the same video.
        let asset = VideoAssetFactory.asset(for: url)
        let image: CGImage
        do {
            image = try await PreviewFrameReader(
                asset: asset, maximumPixelSize: analysisWidth
            ).image(at: timeSeconds)
        } catch {
            try Task.checkCancellation()
            image = try await Self.readVideoFrame(asset: asset, timeSeconds: timeSeconds)
        }
        try Task.checkCancellation()
        let picture = image.cropping(to: FramePictureArea.bounds(image)) ?? image
        let scale = min(1, CGFloat(analysisWidth) / CGFloat(max(picture.width, picture.height)))
        let scaled = CIImage(cgImage: picture)
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let thumbnail = CIContext(options: [.cacheIntermediates: false])
            .createCGImage(scaled, from: scaled.extent) else {
            throw ThumbnailStoreError.writeFailed("Could not resize a regenerated thumbnail")
        }
        try Task.checkCancellation()
        return try ThumbnailCache.encodeJPEG(thumbnail)
    }

    /// Some MP4 edit boundaries are readable by the analysis decoder even when
    /// the image generator rejects an exact seek to the same presentation time.
    static func readVideoFrame(asset: AVAsset, timeSeconds: Double) async throws -> CGImage {
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw FrameSamplingError.noVideoTrack
        }
        let transform = try await track.load(.preferredTransform)
        try Task.checkCancellation()

        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw FrameSamplingError.assetReaderFailed("cannot add the video output")
        }
        reader.add(output)

        // Start before the requested frame. A reader can clip a sample's
        // timestamp to the start of the range, so seeking exactly to the target
        // could otherwise make a preceding frame look like an exact match.
        let start = CMTime(seconds: max(0, timeSeconds - 0.1), preferredTimescale: 60000)
        let end = CMTime(seconds: timeSeconds + 0.1, preferredTimescale: 60000)
        reader.timeRange = CMTimeRange(start: start, end: end)
        guard reader.startReading() else {
            throw reader.error ?? FrameSamplingError.assetReaderFailed("could not start reading")
        }
        defer { reader.cancelReading() }

        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            // Allow for floating-point conversion of collection timestamps.
            guard abs(sample.presentationTimeStamp.seconds - timeSeconds) < 0.000001,
                  let pixels = sample.imageBuffer else { continue }
            let oriented = CIImage(cvPixelBuffer: pixels).transformed(by: transform)
            if let image = CIContext(options: [.cacheIntermediates: false])
                .createCGImage(oriented, from: oriented.extent) {
                return image
            }
            break
        }
        try Task.checkCancellation()
        throw reader.error ?? FrameSamplingError.decodingFailed("could not read the frame at \(timeSeconds)s")
    }
}
