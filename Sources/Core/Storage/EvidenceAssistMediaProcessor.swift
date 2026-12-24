import AVFoundation
import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import UIKit
import Vision

/// 서명된 원본(`original.mov` / `original.jpg`)을 1바이트도 변경하지 않고 별도 임시/보조 경로에
/// 1) 2.5배 확대 + 0.35배 슬로모션 하이라이트 보조 영상,
/// 2) 안전신문고 등 신고 포털용 범용 `.mp4`/`.jpg` 사본 및 클립보드 요약문,
/// 3) 얼굴·주변 타 차량 번호판 프라이버시 모자이크(`CIPixellate`) 공유 사본을 생성한다.
enum EvidenceAssistMediaProcessor {
    enum ProcessorError: Error, Equatable {
        case unreadableSource
        case missingVideoTrack
        case writerSetupFailed
        case exportFailed
    }

    static let slowMotionFactor: Double = 0.35
    static let verificationURL = "https://provika-ios.web.app/verify"

    // MARK: - 1. Zoom (2.5x PIP Loupe) & 0.35x Slow-Mo Assist Clip

    static func generateZoomSlowMoAssistClip(
        sourceVideoURL: URL,
        originalSHA256: String,
        assist: EvidenceAssistMetadata?,
        packageKey: String? = nil,
        destinationURL: URL
    ) async throws -> URL {
        guard FileManager.default.isReadableFile(atPath: sourceVideoURL.path) else {
            throw ProcessorError.unreadableSource
        }

        let asset = AVURLAsset(url: sourceVideoURL)
        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw ProcessorError.missingVideoTrack
        }
        let rawDuration = try await asset.load(.duration)
        let totalSeconds = max(0, CMTimeGetSeconds(rawDuration))
        guard totalSeconds > 0 else { throw ProcessorError.unreadableSource }

        let (naturalSize, preferredTransform) = try await videoTrack.load(.naturalSize, .preferredTransform)
        let transformedRect = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
        let outWidth = max(320, Int(abs(transformedRect.width).rounded()) & ~1)
        let outHeight = max(240, Int(abs(transformedRect.height).rounded()) & ~1)

        let centerSeconds: Double = {
            if let firstBM = assist?.bookmarks.first {
                return min(max(firstBM.offsetSeconds, 0), totalSeconds)
            }
            if let plateOffset = assist?.plateCandidates.first?.observedOffsetSeconds {
                return min(max(plateOffset, 0), totalSeconds)
            }
            return totalSeconds * 0.5
        }()

        let windowStart = max(0, centerSeconds - 2.0)
        let windowEnd = min(totalSeconds, centerSeconds + 2.0)
        let windowDuration = max(0.2, windowEnd - windowStart)

        try? FileManager.default.removeItem(at: destinationURL)
        try FileManager.default.createDirectory(
            at: destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(
            start: CMTime(seconds: windowStart, preferredTimescale: 600),
            duration: CMTime(seconds: windowDuration, preferredTimescale: 600)
        )
        let readerOutput = AVAssetReaderTrackOutput(
            track: videoTrack,
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        )
        readerOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(readerOutput) else { throw ProcessorError.writerSetupFailed }
        reader.add(readerOutput)

        let writer = try AVAssetWriter(outputURL: destinationURL, fileType: .mp4)
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: outWidth,
            AVVideoHeightKey: outHeight,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: min(max(outWidth * outHeight * 6, 3_000_000), 24_000_000)
            ]
        ]
        let writerInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        writerInput.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: writerInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: outWidth,
                kCVPixelBufferHeightKey as String: outHeight
            ]
        )
        guard writer.canAdd(writerInput) else { throw ProcessorError.writerSetupFailed }
        writer.add(writerInput)

        guard reader.startReading(), writer.startWriting() else {
            throw ProcessorError.writerSetupFailed
        }
        writer.startSession(atSourceTime: .zero)

        let ciContext = CIContext(options: [.useSoftwareRenderer: false])
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let shaPrefix = String(originalSHA256.prefix(12))
        let bannerImage = renderBannerCIImage(
            text: "ASSIST COPY · 0.35x · ORIGINAL SHA-256: \(shaPrefix)",
            width: CGFloat(outWidth)
        )
        let roi = assist?.primaryROI ?? assist?.plateCandidates.first?.boundingBox

        var firstFramePTS: CMTime?
        var lastOutputPTS: CMTime = .invalid
        var frameCounter: Int64 = 0

        while reader.status == .reading, let sample = readerOutput.copyNextSampleBuffer() {
            guard let srcPB = CMSampleBufferGetImageBuffer(sample) else { continue }
            let srcPTS = CMSampleBufferGetPresentationTimeStamp(sample)
            if firstFramePTS == nil { firstFramePTS = srcPTS }
            let basePTS = firstFramePTS ?? srcPTS
            let deltaSec = max(0, CMTimeGetSeconds(CMTimeSubtract(srcPTS, basePTS)))
            let stretchedSec = deltaSec / slowMotionFactor
            var outPTS = CMTime(seconds: stretchedSec, preferredTimescale: 600)
            if lastOutputPTS.isValid, CMTimeCompare(outPTS, lastOutputPTS) <= 0 {
                outPTS = CMTimeAdd(lastOutputPTS, CMTime(value: 20, timescale: 600))
            }

            let upright = uprightCIImage(from: srcPB, preferredTransform: preferredTransform, targetWidth: CGFloat(outWidth), targetHeight: CGFloat(outHeight))
            let composited = composeAssistLoupeFrame(
                baseImage: upright,
                bannerImage: bannerImage,
                roi: roi,
                width: CGFloat(outWidth),
                height: CGFloat(outHeight)
            )

            while !writerInput.isReadyForMoreMediaData && writer.status == .writing {
                try? await Task.sleep(for: .milliseconds(2))
            }
            guard writer.status == .writing,
                  let pool = adaptor.pixelBufferPool else { break }

            var dstPB: CVPixelBuffer?
            if CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &dstPB) == kCVReturnSuccess,
               let dstPB {
                ciContext.render(
                    composited,
                    to: dstPB,
                    bounds: CGRect(x: 0, y: 0, width: outWidth, height: outHeight),
                    colorSpace: colorSpace
                )
                if adaptor.append(dstPB, withPresentationTime: outPTS) {
                    lastOutputPTS = outPTS
                    frameCounter += 1
                }
            }
        }

        writerInput.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed, frameCounter > 0 else {
            throw ProcessorError.exportFailed
        }

        if let packageKey, !packageKey.isEmpty {
            let cachedURL = EvidenceAssistStore.highlightVideoURL(forKey: packageKey)
            if cachedURL.standardizedFileURL != destinationURL.standardizedFileURL {
                try? FileManager.default.removeItem(at: cachedURL)
                try? FileManager.default.copyItem(at: destinationURL, to: cachedURL)
            }
            FileStorage.applyBackupExclusion(to: cachedURL)
            _ = try? EvidenceAssistStore.recordHighlightClip(
                fileName: cachedURL.lastPathComponent,
                forKey: packageKey
            )
        }

        return destinationURL
    }

    // MARK: - 2. Safety Portal Summary & Universal MP4/JPG Export

    static func formatPortalSummary(
        capturedAt: Date,
        latitude: Double?,
        longitude: Double?,
        sha256: String,
        note: String?,
        assist: EvidenceAssistMetadata?
    ) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        var lines: [String] = [
            "[Provika Evidence Summary]",
            "Captured: \(formatter.string(from: capturedAt))"
        ]
        if let latitude, let longitude {
            lines.append(String(format: "GPS: %.5f, %.5f", latitude, longitude))
        }
        if let plates = assist?.plateCandidates, !plates.isEmpty {
            let joined = plates.prefix(3).map(\.text).joined(separator: ", ")
            lines.append("Plate Candidates (Machine-Assisted): \(joined)")
        }
        if let bookmarks = assist?.bookmarks, !bookmarks.isEmpty {
            let marks = bookmarks.prefix(5).map {
                String(format: "+%.1fs (%@)", $0.offsetSeconds, $0.label)
            }.joined(separator: ", ")
            lines.append("Events: \(marks)")
        }
        if let note, !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.append("Note: \(note)")
        }
        if !sha256.isEmpty {
            lines.append("Original SHA-256: \(sha256)")
        }
        lines.append("Verify: \(verificationURL)")
        return lines.joined(separator: "\n")
    }

    static func exportPortalCompatibleMedia(
        sourceMediaURL: URL,
        isPhoto: Bool,
        destinationDirectory: URL,
        baseName: String
    ) async throws -> URL {
        guard FileManager.default.isReadableFile(atPath: sourceMediaURL.path) else {
            throw ProcessorError.unreadableSource
        }
        try FileManager.default.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)

        if isPhoto {
            let ext = sourceMediaURL.pathExtension.isEmpty ? "jpg" : sourceMediaURL.pathExtension
            let dest = destinationDirectory.appendingPathComponent("\(baseName)-report.\(ext)")
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.copyItem(at: sourceMediaURL, to: dest)
            return dest
        }

        let destMP4 = destinationDirectory.appendingPathComponent("\(baseName)-report.mp4")
        try? FileManager.default.removeItem(at: destMP4)

        if sourceMediaURL.pathExtension.lowercased() == "mp4" {
            try FileManager.default.copyItem(at: sourceMediaURL, to: destMP4)
            return destMP4
        }

        let asset = AVURLAsset(url: sourceMediaURL)
        for preset in [AVAssetExportPresetHighestQuality, AVAssetExportPresetPassthrough] {
            if let session = AVAssetExportSession(asset: asset, presetName: preset),
               session.supportedFileTypes.contains(.mp4) {
                try? FileManager.default.removeItem(at: destMP4)
                do {
                    try await session.export(to: destMP4, as: .mp4)
                    if FileManager.default.fileExists(atPath: destMP4.path) {
                        return destMP4
                    }
                } catch {
                    continue
                }
            }
        }

        throw ProcessorError.exportFailed
    }

    // MARK: - 3. Privacy-Blurred Share Copy (Faces + Non-Primary Peripheral Plates)

    /// 지정된 좌상단 원점 정규화 사각형 영역들에만 `CIPixellate` 모자이크를 적용하고 나머지 영역은 원본 픽셀 그대로 보존한다.
    static func applyPrivacyPixelation(
        to image: CIImage,
        normalizedTopLeftBoxes: [EvidenceAssistMetadata.NormalizedROI],
        pixelScale: CGFloat? = nil
    ) -> CIImage {
        guard !normalizedTopLeftBoxes.isEmpty else { return image }
        let extent = image.extent
        guard extent.width > 4, extent.height > 4 else { return image }

        let scale = pixelScale ?? max(16, min(extent.width, extent.height) * 0.03)
        guard let pixellate = CIFilter(name: "CIPixellate") else { return image }
        pixellate.setValue(image.clampedToExtent(), forKey: kCIInputImageKey)
        pixellate.setValue(CIVector(x: extent.midX, y: extent.midY), forKey: kCIInputCenterKey)
        pixellate.setValue(scale, forKey: kCIInputScaleKey)
        guard let pixelatedFull = pixellate.outputImage?.cropped(to: extent) else {
            return image
        }

        var result = image
        for box in normalizedTopLeftBoxes {
            // 얼굴·번호판 테두리가 노출되지 않도록 15% 여유 마진을 둔다.
            let padX = box.width * 0.15
            let padY = box.height * 0.15
            let minX = max(0, box.x - padX) * Double(extent.width) + Double(extent.minX)
            let maxX = min(1, box.x + box.width + padX) * Double(extent.width) + Double(extent.minX)
            let topY = max(0, box.y - padY)
            let bottomY = min(1, box.y + box.height + padY)
            // 좌상단 원점 -> CIImage 좌하단 원점 변환
            let ciMinY = (1.0 - bottomY) * Double(extent.height) + Double(extent.minY)
            let ciMaxY = (1.0 - topY) * Double(extent.height) + Double(extent.minY)

            let rect = CGRect(
                x: minX,
                y: ciMinY,
                width: max(4, maxX - minX),
                height: max(4, ciMaxY - ciMinY)
            ).intersection(extent)
            guard !rect.isNull, !rect.isEmpty else { continue }

            let patch = pixelatedFull.cropped(to: rect)
            result = patch.composited(over: result)
        }
        return result
    }

    static func detectPrivacyRedactionBoxes(
        in cgImage: CGImage,
        primaryTargetROI: EvidenceAssistMetadata.NormalizedROI?
    ) -> [EvidenceAssistMetadata.NormalizedROI] {
        var boxes: [EvidenceAssistMetadata.NormalizedROI] = []

        let faceRequest = VNDetectFaceRectanglesRequest { req, _ in
            guard let faces = req.results as? [VNFaceObservation] else { return }
            for face in faces {
                boxes.append(.fromVisionBoundingBox(face.boundingBox))
            }
        }

        var plateBoxes: [EvidenceAssistMetadata.NormalizedROI] = []
        let textRequest = VNRecognizeTextRequest { req, _ in
            guard let texts = req.results as? [VNRecognizedTextObservation] else { return }
            for obs in texts {
                guard let candidate = obs.topCandidates(1).first,
                      LicensePlateDetector.matchesAnyPlatePattern(candidate.string) else {
                    continue
                }
                plateBoxes.append(.fromVisionBoundingBox(obs.boundingBox))
            }
        }
        textRequest.recognitionLevel = .fast
        textRequest.recognitionLanguages = ["ko-KR", "en-US"]
        textRequest.usesLanguageCorrection = false

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        try? handler.perform([faceRequest, textRequest])

        // 중앙 타겟 차량 번호판 1개는 증거 식별을 위해 보존하고, 주변 타 차량 번호판은 모두 모자이크 처리한다.
        let targetAnchor = primaryTargetROI?.center ?? CGPoint(x: 0.5, y: 0.55)
        let preservedIndex: Int? = {
            if let primaryTargetROI {
                return plateBoxes.enumerated().min(by: {
                    hypot($0.element.center.x - primaryTargetROI.center.x, $0.element.center.y - primaryTargetROI.center.y)
                        < hypot($1.element.center.x - primaryTargetROI.center.x, $1.element.center.y - primaryTargetROI.center.y)
                }).flatMap { idx, box in
                    let dist = hypot(box.center.x - primaryTargetROI.center.x, box.center.y - primaryTargetROI.center.y)
                    return dist <= 0.22 ? idx : nil
                }
            } else {
                // 중앙 타겟 존(x: 0.32..0.68, y: 0.28..0.78) 안의 가장 중심에 가까운 번호판 1개 보존
                let centralCandidates = plateBoxes.enumerated().filter { _, box in
                    (0.32...0.68).contains(box.center.x) && (0.28...0.78).contains(box.center.y)
                }
                return centralCandidates.min(by: {
                    hypot($0.element.center.x - targetAnchor.x, $0.element.center.y - targetAnchor.y)
                        < hypot($1.element.center.x - targetAnchor.x, $1.element.center.y - targetAnchor.y)
                })?.offset
            }
        }()

        for (index, plateBox) in plateBoxes.enumerated() where index != preservedIndex {
            boxes.append(plateBox)
        }
        return boxes
    }

    static func generatePrivacyBlurredPhoto(
        sourcePhotoURL: URL,
        assist: EvidenceAssistMetadata?,
        destinationURL: URL
    ) throws -> URL {
        guard let data = try? Data(contentsOf: sourcePhotoURL),
              let rawCI = CIImage(data: data, options: [.applyOrientationProperty: true]) else {
            throw ProcessorError.unreadableSource
        }
        let extent = rawCI.extent.integral
        let normalized = rawCI.transformed(by: CGAffineTransform(translationX: -extent.origin.x, y: -extent.origin.y))
        let ciContext = CIContext(options: [.useSoftwareRenderer: false])
        guard let cgImage = ciContext.createCGImage(normalized, from: CGRect(origin: .zero, size: extent.size)) else {
            throw ProcessorError.unreadableSource
        }

        let boxes = detectPrivacyRedactionBoxes(
            in: cgImage,
            primaryTargetROI: assist?.primaryROI ?? assist?.plateCandidates.first?.boundingBox
        )
        let redacted = applyPrivacyPixelation(to: normalized, normalizedTopLeftBoxes: boxes)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let jpegData = ciContext.jpegRepresentation(
            of: redacted,
            colorSpace: colorSpace,
            options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.90]
        ) else {
            throw ProcessorError.exportFailed
        }

        try FileManager.default.createDirectory(
            at: destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try jpegData.write(to: destinationURL, options: [.atomic])
        return destinationURL
    }

    static func generatePrivacyBlurredVideo(
        sourceVideoURL: URL,
        assist: EvidenceAssistMetadata?,
        destinationURL: URL
    ) async throws -> URL {
        guard FileManager.default.isReadableFile(atPath: sourceVideoURL.path) else {
            throw ProcessorError.unreadableSource
        }
        let asset = AVURLAsset(url: sourceVideoURL)
        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw ProcessorError.missingVideoTrack
        }
        let audioTrack = (try? await asset.loadTracks(withMediaType: .audio))?.first

        let (naturalSize, preferredTransform) = try await videoTrack.load(.naturalSize, .preferredTransform)
        let transformedRect = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
        let outWidth = max(320, Int(abs(transformedRect.width).rounded()) & ~1)
        let outHeight = max(240, Int(abs(transformedRect.height).rounded()) & ~1)

        try? FileManager.default.removeItem(at: destinationURL)
        try FileManager.default.createDirectory(
            at: destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        let reader = try AVAssetReader(asset: asset)
        let videoReaderOut = AVAssetReaderTrackOutput(
            track: videoTrack,
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        )
        videoReaderOut.alwaysCopiesSampleData = false
        guard reader.canAdd(videoReaderOut) else { throw ProcessorError.writerSetupFailed }
        reader.add(videoReaderOut)

        var audioReaderOut: AVAssetReaderTrackOutput?
        if let audioTrack {
            let aOut = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: nil)
            if reader.canAdd(aOut) {
                reader.add(aOut)
                audioReaderOut = aOut
            }
        }

        let writer = try AVAssetWriter(outputURL: destinationURL, fileType: .mp4)
        let vInput = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: outWidth,
                AVVideoHeightKey: outHeight,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: min(max(outWidth * outHeight * 5, 2_500_000), 20_000_000)
                ]
            ]
        )
        vInput.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: vInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: outWidth,
                kCVPixelBufferHeightKey as String: outHeight
            ]
        )
        guard writer.canAdd(vInput) else { throw ProcessorError.writerSetupFailed }
        writer.add(vInput)

        var aInput: AVAssetWriterInput?
        if audioReaderOut != nil {
            let audioWriterIn = AVAssetWriterInput(mediaType: .audio, outputSettings: nil)
            audioWriterIn.expectsMediaDataInRealTime = false
            if writer.canAdd(audioWriterIn) {
                writer.add(audioWriterIn)
                aInput = audioWriterIn
            }
        }

        guard reader.startReading(), writer.startWriting() else {
            throw ProcessorError.writerSetupFailed
        }

        let ciContext = CIContext(options: [.useSoftwareRenderer: false])
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let primaryROI = assist?.primaryROI ?? assist?.plateCandidates.first?.boundingBox

        var startedSession = false
        var cachedBoxes: [EvidenceAssistMetadata.NormalizedROI] = []
        var frameIdx = 0

        while reader.status == .reading, let sample = videoReaderOut.copyNextSampleBuffer() {
            guard let srcPB = CMSampleBufferGetImageBuffer(sample) else { continue }
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            if !startedSession {
                writer.startSession(atSourceTime: pts)
                startedSession = true
            }

            let upright = uprightCIImage(
                from: srcPB,
                preferredTransform: preferredTransform,
                targetWidth: CGFloat(outWidth),
                targetHeight: CGFloat(outHeight)
            )
            // 3프레임마다 Vision 검출을 갱신해 처리 속도와 모자이크 추적 안정성을 동시에 확보한다.
            if frameIdx % 3 == 0,
               let cg = ciContext.createCGImage(upright, from: CGRect(x: 0, y: 0, width: outWidth, height: outHeight)) {
                cachedBoxes = detectPrivacyRedactionBoxes(in: cg, primaryTargetROI: primaryROI)
            }
            frameIdx += 1

            let redacted = applyPrivacyPixelation(to: upright, normalizedTopLeftBoxes: cachedBoxes)

            while !vInput.isReadyForMoreMediaData && writer.status == .writing {
                try? await Task.sleep(for: .milliseconds(2))
            }
            guard writer.status == .writing, let pool = adaptor.pixelBufferPool else { break }

            var dstPB: CVPixelBuffer?
            if CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &dstPB) == kCVReturnSuccess,
               let dstPB {
                ciContext.render(
                    redacted,
                    to: dstPB,
                    bounds: CGRect(x: 0, y: 0, width: outWidth, height: outHeight),
                    colorSpace: colorSpace
                )
                _ = adaptor.append(dstPB, withPresentationTime: pts)
            }
        }

        vInput.markAsFinished()

        if let audioReaderOut, let aInput, startedSession {
            while let aSample = audioReaderOut.copyNextSampleBuffer() {
                while !aInput.isReadyForMoreMediaData && writer.status == .writing {
                    try? await Task.sleep(for: .milliseconds(2))
                }
                guard writer.status == .writing else { break }
                _ = aInput.append(aSample)
            }
            aInput.markAsFinished()
        } else {
            aInput?.markAsFinished()
        }

        await writer.finishWriting()
        guard writer.status == .completed, startedSession else {
            throw ProcessorError.exportFailed
        }
        return destinationURL
    }

    // MARK: - Private CoreImage Helpers

    private static func uprightCIImage(
        from pixelBuffer: CVPixelBuffer,
        preferredTransform: CGAffineTransform,
        targetWidth: CGFloat,
        targetHeight: CGFloat
    ) -> CIImage {
        let raw = CIImage(cvPixelBuffer: pixelBuffer)
        // CoreImage는 좌하단 원점, AVAssetTrack.preferredTransform은 좌상단 기준 회전을 나타내므로 y축 반전 정합
        let h = raw.extent.height
        let flipToTopLeft = CGAffineTransform(scaleX: 1, y: -1).translatedBy(x: 0, y: -h)
        let combined = flipToTopLeft.concatenating(preferredTransform)
        let transformed = raw.transformed(by: combined)
        let normalized = transformed.transformed(
            by: CGAffineTransform(
                translationX: -transformed.extent.minX,
                y: -transformed.extent.minY
            )
        )
        let flipBack = normalized
            .transformed(by: CGAffineTransform(scaleX: 1, y: -1).translatedBy(x: 0, y: -normalized.extent.height))
        let finalMoved = flipBack.transformed(
            by: CGAffineTransform(translationX: -flipBack.extent.minX, y: -flipBack.extent.minY)
        )
        let sx = targetWidth / max(1, finalMoved.extent.width)
        let sy = targetHeight / max(1, finalMoved.extent.height)
        return finalMoved.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
            .cropped(to: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
    }

    private static func composeAssistLoupeFrame(
        baseImage: CIImage,
        bannerImage: CIImage?,
        roi: EvidenceAssistMetadata.NormalizedROI?,
        width: CGFloat,
        height: CGFloat
    ) -> CIImage {
        let enhancedBase = EvidencePDFReportGenerator.applyDeterministicForensicFilters(to: baseImage)
        var composited = enhancedBase

        // 2.5x 확대 PIP 루페 인셋 (우하단 38% 폭)
        let cropW = max(32, width / 2.5)
        let cropH = max(32, height / 2.5)
        let centerTopLeft = roi?.center ?? CGPoint(x: 0.5, y: 0.58)
        let ciCenterX = centerTopLeft.x * width
        let ciCenterY = (1.0 - centerTopLeft.y) * height
        let cropX = min(max(ciCenterX - cropW * 0.5, 0), max(0, width - cropW))
        let cropY = min(max(ciCenterY - cropH * 0.5, 0), max(0, height - cropH))
        let cropRect = CGRect(x: cropX, y: cropY, width: cropW, height: cropH)

        let pipWidth = width * 0.38
        let pipScale = pipWidth / cropW
        let pipHeight = cropH * pipScale
        let margin: CGFloat = max(16, min(width, height) * 0.025)
        let pipOriginX = width - pipWidth - margin
        let pipOriginY = margin

        let borderRect = CGRect(
            x: pipOriginX - 3,
            y: pipOriginY - 3,
            width: pipWidth + 6,
            height: pipHeight + 6
        )
        let whiteBorder = CIImage(color: CIColor(red: 1, green: 0.25, blue: 0.2, alpha: 0.95))
            .cropped(to: borderRect)
        composited = whiteBorder.composited(over: composited)

        let zoomedPIP = enhancedBase
            .cropped(to: cropRect)
            .transformed(by: CGAffineTransform(translationX: -cropRect.minX, y: -cropRect.minY))
            .transformed(by: CGAffineTransform(scaleX: pipScale, y: pipScale))
            .transformed(by: CGAffineTransform(translationX: pipOriginX, y: pipOriginY))
            .cropped(to: CGRect(x: pipOriginX, y: pipOriginY, width: pipWidth, height: pipHeight))
        composited = zoomedPIP.composited(over: composited)

        if let bannerImage {
            let bannerY = height - bannerImage.extent.height
            let positionedBanner = bannerImage.transformed(by: CGAffineTransform(translationX: 0, y: bannerY))
            composited = positionedBanner.composited(over: composited)
        }

        return composited.cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
    }

    private static func renderBannerCIImage(text: String, width: CGFloat) -> CIImage? {
        let bannerHeight: CGFloat = max(28, min(48, width * 0.036))
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: bannerHeight), format: format)
        let img = renderer.image { ctx in
            UIColor.black.withAlphaComponent(0.68).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: bannerHeight))
            let fontSize = max(12, bannerHeight * 0.46)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.monospacedSystemFont(ofSize: fontSize, weight: .bold),
                .foregroundColor: UIColor.white
            ]
            let ns = text as NSString
            let textSize = ns.size(withAttributes: attrs)
            ns.draw(
                at: CGPoint(x: 14, y: (bannerHeight - textSize.height) * 0.5),
                withAttributes: attrs
            )
        }
        guard let cg = img.cgImage else { return nil }
        return CIImage(cgImage: cg)
    }
}
