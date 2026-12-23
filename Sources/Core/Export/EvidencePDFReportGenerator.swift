import AVFoundation
import CoreGraphics
import CoreImage
import CoreText
import Foundation

/// Generates an unsigned reading copy without changing any authoritative artifact.
enum EvidencePDFReportGenerator {
    enum Error: Swift.Error { case contextCreationFailed }

    static let verificationPortalURLString = "https://provika-ios.web.app/verify"

    struct VideoVisualSupplement {
        struct KeyframeSample {
            let offsetSeconds: Double
            let cgImage: CGImage
        }

        let keyframes: [KeyframeSample]
        let zoomedROICrop: CGImage?
        let plateCandidates: [String]
        let bookmarks: [String]
        let verificationURL: String

        init(
            keyframes: [KeyframeSample],
            zoomedROICrop: CGImage?,
            plateCandidates: [String] = [],
            bookmarks: [String] = [],
            verificationURL: String = EvidencePDFReportGenerator.verificationPortalURLString
        ) {
            self.keyframes = keyframes
            self.zoomedROICrop = zoomedROICrop
            self.plateCandidates = plateCandidates
            self.bookmarks = bookmarks
            self.verificationURL = verificationURL
        }
    }

    private static let pageBounds = CGRect(x: 0, y: 0, width: 612, height: 792)
    private static let textBounds = CGRect(x: 50, y: 52, width: 512, height: 688)

    static func write(
        claim: PhotoEvidenceClaimV2,
        language: EvidenceReportLanguage = .english,
        to url: URL
    ) throws {
        let copy = EvidenceReportCopy.localized(language)
        let body = reportBody(claim: claim, copy: copy)
        try renderPDF(body: body, language: language, visualSupplement: nil, videoCopy: nil, to: url)
    }

    static func write(
        videoClaim: VideoEvidenceClaimV2,
        language: EvidenceReportLanguage = .english,
        visualSupplement: VideoVisualSupplement? = nil,
        to url: URL
    ) throws {
        let copy = EvidenceVideoReportCopy.localized(language)
        let body = reportBody(videoClaim: videoClaim, copy: copy)
        try renderPDF(
            body: body,
            language: language,
            visualSupplement: visualSupplement,
            videoCopy: copy,
            to: url
        )
    }

    /// 영상 파일과 보조 메타데이터(`EvidenceAssistMetadata`)로부터 연속 6프레임 정밀 스냅샷(~0.12초 간격)과
    /// 2.5배 확대 결정론적 명암·암부 보정(`CIHighlightShadowAdjust` + `CIColorControls` + `CISharpenLuminance`) ROI 크롭을 추출한다.
    static func buildVisualSupplement(
        videoURL: URL,
        assist: EvidenceAssistMetadata?
    ) -> VideoVisualSupplement? {
        guard FileManager.default.isReadableFile(atPath: videoURL.path) else { return nil }
        let asset = AVURLAsset(url: videoURL)
        let durationSeconds = max(0, CMTimeGetSeconds(asset.duration))
        guard durationSeconds.isFinite, durationSeconds > 0 else { return nil }

        let anchorTime: Double = {
            if let firstBookmark = assist?.bookmarks.first {
                return min(max(firstBookmark.offsetSeconds, 0), durationSeconds)
            }
            if let bestPlateOffset = assist?.plateCandidates.first?.observedOffsetSeconds {
                return min(max(bestPlateOffset, 0), durationSeconds)
            }
            return durationSeconds * 0.5
        }()

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        generator.maximumSize = CGSize(width: 960, height: 960)

        let relativeSteps: [Double] = [-0.30, -0.18, -0.06, 0.06, 0.18, 0.30]
        let maxTimestamp = max(0, durationSeconds - 0.02)
        var samples: [VideoVisualSupplement.KeyframeSample] = []

        for delta in relativeSteps {
            let clamped = min(max(anchorTime + delta, 0), maxTimestamp)
            let cmTime = CMTime(seconds: clamped, preferredTimescale: 600)
            if let cgImage = try? generator.copyCGImage(at: cmTime, actualTime: nil) {
                samples.append(.init(offsetSeconds: clamped, cgImage: cgImage))
            }
        }

        if samples.isEmpty,
           let fallbackCG = try? generator.copyCGImage(at: .zero, actualTime: nil) {
            samples.append(.init(offsetSeconds: 0, cgImage: fallbackCG))
        }
        guard !samples.isEmpty else { return nil }

        let centerFrame = samples[samples.count / 2].cgImage
        let roi = assist?.primaryROI ?? assist?.plateCandidates.first?.boundingBox
        let zoomedCrop = cropAndEnhanceDeterministicROI(from: centerFrame, roi: roi, zoomFactor: 2.5)

        let plateTexts = (assist?.plateCandidates ?? []).prefix(5).map { candidate in
            let conf = Int((min(max(candidate.confidence, 0), 1) * 100).rounded())
            return "\(bounded(candidate.text)) (\(conf)%)"
        }
        let bookmarkTexts = (assist?.bookmarks ?? []).prefix(6).map { bm in
            String(format: "+%.2fs [%@] %@", bm.offsetSeconds, bm.kind.rawValue, bounded(bm.label))
        }

        return VideoVisualSupplement(
            keyframes: samples,
            zoomedROICrop: zoomedCrop,
            plateCandidates: plateTexts,
            bookmarks: bookmarkTexts,
            verificationURL: verificationPortalURLString
        )
    }

    static func cropAndEnhanceDeterministicROI(
        from cgImage: CGImage,
        roi: EvidenceAssistMetadata.NormalizedROI?,
        zoomFactor: CGFloat = 2.5
    ) -> CGImage? {
        let width = CGFloat(cgImage.width)
        let height = CGFloat(cgImage.height)
        guard width > 4, height > 4 else { return nil }

        let safeZoom = max(1.2, zoomFactor)
        let cropW = max(16, min(width, width / safeZoom))
        let cropH = max(16, min(height, height / safeZoom))

        // 좌상단 원점 기준 타겟 중심 계산 (기본값: 전방 차량/노면 중심 0.5, 0.58)
        let centerTopLeft = roi?.center ?? CGPoint(x: 0.5, y: 0.58)
        // CIImage는 좌하단 원점을 사용한다.
        let ciCenterX = centerTopLeft.x * width
        let ciCenterY = (1.0 - centerTopLeft.y) * height

        let originX = min(max(ciCenterX - cropW * 0.5, 0), max(0, width - cropW))
        let originY = min(max(ciCenterY - cropH * 0.5, 0), max(0, height - cropH))
        let cropRect = CGRect(x: originX, y: originY, width: cropW, height: cropH).integral

        let baseCI = CIImage(cgImage: cgImage)
            .cropped(to: cropRect)
            .transformed(by: CGAffineTransform(translationX: -cropRect.origin.x, y: -cropRect.origin.y))

        let enhanced = applyDeterministicForensicFilters(to: baseCI)
        let ciContext = CIContext(options: [.useSoftwareRenderer: false])
        return ciContext.createCGImage(enhanced, from: CGRect(x: 0, y: 0, width: cropRect.width, height: cropRect.height))
    }

    static func applyDeterministicForensicFilters(to input: CIImage) -> CIImage {
        var current = input
        if let highlightShadow = CIFilter(name: "CIHighlightShadowAdjust") {
            highlightShadow.setValue(current, forKey: kCIInputImageKey)
            highlightShadow.setValue(0.38, forKey: "inputShadowAmount")
            highlightShadow.setValue(0.82, forKey: "inputHighlightAmount")
            if let out = highlightShadow.outputImage {
                current = out
            }
        }
        if let colorControls = CIFilter(name: "CIColorControls") {
            colorControls.setValue(current, forKey: kCIInputImageKey)
            colorControls.setValue(1.18, forKey: kCIInputContrastKey)
            colorControls.setValue(1.02, forKey: kCIInputSaturationKey)
            colorControls.setValue(0.01, forKey: kCIInputBrightnessKey)
            if let out = colorControls.outputImage {
                current = out
            }
        }
        if let sharpen = CIFilter(name: "CISharpenLuminance") {
            sharpen.setValue(current, forKey: kCIInputImageKey)
            sharpen.setValue(0.55, forKey: "inputSharpness")
            if let out = sharpen.outputImage {
                current = out
            }
        }
        return current.cropped(to: input.extent)
    }

    // MARK: - PDF Rendering

    private static func renderPDF(
        body: String,
        language: EvidenceReportLanguage,
        visualSupplement: VideoVisualSupplement?,
        videoCopy: EvidenceVideoReportCopy?,
        to url: URL
    ) throws {
        let attributed = attributedBody(body, language: language, fontSize: 11)
        let framesetter = CTFramesetterCreateWithAttributedString(attributed as CFAttributedString)

        guard let context = CGContext(url as CFURL, mediaBox: nil, nil) else {
            throw Error.contextCreationFailed
        }

        var consumed = 0
        repeat {
            context.beginPDFPage([kCGPDFContextMediaBox: pageBounds] as CFDictionary)
            context.saveGState()
            context.textMatrix = .identity
            context.translateBy(x: 0, y: pageBounds.height)
            context.scaleBy(x: 1, y: -1)

            let path = CGMutablePath()
            path.addRect(textBounds)
            let range = CFRange(location: consumed, length: 0)
            let frame = CTFramesetterCreateFrame(framesetter, range, path, nil)
            CTFrameDraw(frame, context)
            let visible = CTFrameGetVisibleStringRange(frame)
            consumed += max(visible.length, 1)

            context.restoreGState()
            context.endPDFPage()
        } while consumed < attributed.length

        if let visualSupplement, let videoCopy {
            drawVisualSupplementPage(
                context: context,
                supplement: visualSupplement,
                copy: videoCopy,
                language: language
            )
        }

        context.closePDF()
    }

    private static func drawVisualSupplementPage(
        context: CGContext,
        supplement: VideoVisualSupplement,
        copy: EvidenceVideoReportCopy,
        language: EvidenceReportLanguage
    ) {
        context.beginPDFPage([kCGPDFContextMediaBox: pageBounds] as CFDictionary)

        // Header block (PDF 좌표계: 좌하단 원점, y=792가 상단)
        drawSingleTextBlock(
            "\(copy.visualSupplementTitle)\n\(copy.unsigned)",
            in: CGRect(x: 50, y: 716, width: 512, height: 38),
            language: language,
            fontSize: 11,
            context: context
        )

        drawSingleTextBlock(
            copy.keyframeSequenceHeading,
            in: CGRect(x: 50, y: 690, width: 512, height: 18),
            language: language,
            fontSize: 10,
            context: context
        )

        // 3x2 연속 키프레임 그리드 (y: 444..684)
        let cols = 3
        let cellW: CGFloat = 162
        let cellH: CGFloat = 104
        let hGap: CGFloat = 13
        let vGap: CGFloat = 20
        let gridTopY: CGFloat = 682

        for (index, sample) in supplement.keyframes.prefix(6).enumerated() {
            let col = index % cols
            let row = index / cols
            let cellX = 50 + CGFloat(col) * (cellW + hGap)
            let cellTop = gridTopY - CGFloat(row) * (cellH + vGap)
            let imageBox = CGRect(x: cellX, y: cellTop - cellH, width: cellW, height: cellH)

            context.setFillColor(CGColor(gray: 0.94, alpha: 1))
            context.fill(imageBox)
            drawAspectFitImage(sample.cgImage, in: imageBox, context: context)
            context.setStrokeColor(CGColor(gray: 0.75, alpha: 1))
            context.setLineWidth(0.6)
            context.stroke(imageBox)

            drawSingleTextBlock(
                String(format: "t = +%.2fs", sample.offsetSeconds),
                in: CGRect(x: cellX, y: imageBox.minY - 14, width: cellW, height: 13),
                language: language,
                fontSize: 8.5,
                context: context
            )
        }

        // 2.5x Zoomed Contrast-Boosted ROI Crop (y: 230..418)
        drawSingleTextBlock(
            copy.zoomedDetailHeading,
            in: CGRect(x: 50, y: 404, width: 512, height: 16),
            language: language,
            fontSize: 10,
            context: context
        )

        let roiBox = CGRect(x: 50, y: 236, width: 250, height: 162)
        context.setFillColor(CGColor(gray: 0.94, alpha: 1))
        context.fill(roiBox)
        if let roiCG = supplement.zoomedROICrop ?? supplement.keyframes.first?.cgImage {
            drawAspectFitImage(roiCG, in: roiBox, context: context)
        }
        context.setStrokeColor(CGColor(gray: 0.45, alpha: 1))
        context.setLineWidth(1.0)
        context.stroke(roiBox)

        // 우측 보조 정보 요약 (번호판 후보, 북마크, 검증 URL)
        var summaryLines: [String] = []
        if !supplement.plateCandidates.isEmpty {
            summaryLines.append("\(copy.plateCandidatesHeading):")
            for plate in supplement.plateCandidates {
                summaryLines.append("• \(plate)")
            }
            summaryLines.append("")
        }
        if !supplement.bookmarks.isEmpty {
            summaryLines.append("\(copy.bookmarksHeading):")
            for bm in supplement.bookmarks {
                summaryLines.append("• \(bm)")
            }
            summaryLines.append("")
        }
        summaryLines.append("\(copy.verifyPortalHeading):")
        summaryLines.append(supplement.verificationURL)
        summaryLines.append("")
        summaryLines.append(copy.derivativeGuidance)

        drawSingleTextBlock(
            summaryLines.joined(separator: "\n"),
            in: CGRect(x: 314, y: 70, width: 248, height: 328),
            language: language,
            fontSize: 9.0,
            context: context
        )

        drawSingleTextBlock(
            "\(copy.verifyPortalHeading): \(supplement.verificationURL)",
            in: CGRect(x: 50, y: 52, width: 250, height: 28),
            language: language,
            fontSize: 8.5,
            context: context
        )

        context.endPDFPage()
    }

    private static func drawAspectFitImage(_ image: CGImage, in box: CGRect, context: CGContext) {
        let imgW = CGFloat(image.width)
        let imgH = CGFloat(image.height)
        guard imgW > 0, imgH > 0 else { return }
        let scale = min(box.width / imgW, box.height / imgH)
        let drawW = imgW * scale
        let drawH = imgH * scale
        let target = CGRect(
            x: box.minX + (box.width - drawW) * 0.5,
            y: box.minY + (box.height - drawH) * 0.5,
            width: drawW,
            height: drawH
        )
        context.draw(image, in: target)
    }

    private static func drawSingleTextBlock(
        _ text: String,
        in rectInPDFCoords: CGRect,
        language: EvidenceReportLanguage,
        fontSize: CGFloat,
        context: CGContext
    ) {
        let attributed = attributedBody(text, language: language, fontSize: fontSize)
        let framesetter = CTFramesetterCreateWithAttributedString(attributed as CFAttributedString)
        let path = CGMutablePath()
        path.addRect(rectInPDFCoords)
        let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil)
        context.saveGState()
        context.textMatrix = .identity
        CTFrameDraw(frame, context)
        context.restoreGState()
    }

    private static func reportBody(claim: PhotoEvidenceClaimV2, copy: EvidenceReportCopy) -> String {
        var sections = [
            copy.title,
            "",
            "\(copy.packageID): \(claim.packageID.uuidString)",
            "\(copy.deviceTime): \(bounded(claim.capture.deviceTime))"
        ]
        if let location = claim.location {
            sections.append("\(copy.location): \(location.lat), \(location.lng) (±\(location.horizontalAccuracyMeters)m)")
        }
        sections += [
            "",
            copy.displayCopy,
            copy.originalEvidencePackage,
            copy.unsigned,
            copy.derivativeGuidance,
            verificationPortalURLString
        ]
        return sections.joined(separator: "\n")
    }

    private static func reportBody(videoClaim: VideoEvidenceClaimV2, copy: EvidenceVideoReportCopy) -> String {
        let width = videoClaim.videoTrack.width ?? 0
        let height = videoClaim.videoTrack.height ?? 0
        let durationSec = String(format: "%.2fs", Double(videoClaim.videoTrack.durationMilliseconds) / 1_000.0)
        var sections = [
            copy.title,
            "",
            "\(copy.packageID): \(videoClaim.packageID.uuidString)",
            "\(copy.deviceTime): \(bounded(videoClaim.capture.deviceTimeUTC))",
            "\(copy.finalizedTime): \(bounded(videoClaim.finalization.completedAtUTC))",
            "\(copy.mediaDigest): \(bounded(videoClaim.media.sha256))",
            "\(copy.videoTrack): \(bounded(videoClaim.videoTrack.codec)) (\(width)x\(height), \(durationSec))",
            "\(copy.audioIncluded): \(videoClaim.audioIncluded ? copy.yesValue : copy.noValue)"
        ]
        if let location = videoClaim.location {
            sections.append("\(copy.location): \(location.lat), \(location.lng) (±\(location.horizontalAccuracyMeters)m)")
        }
        sections += [
            "",
            copy.displayCopy,
            copy.originalEvidencePackage,
            copy.unsigned,
            copy.derivativeGuidance,
            "\(copy.verifyPortalHeading): \(verificationPortalURLString)"
        ]
        return sections.joined(separator: "\n")
    }

    private static func attributedBody(
        _ body: String,
        language: EvidenceReportLanguage,
        fontSize: CGFloat
    ) -> NSAttributedString {
        let base = CTFontCreateUIFontForLanguage(.system, fontSize, language.rawValue as CFString)
            ?? CTFontCreateWithName("Helvetica" as CFString, fontSize, nil)
        let characters = Array(body.utf16)
        var glyphs = Array(repeating: CGGlyph(), count: characters.count)
        _ = CTFontGetGlyphsForCharacters(base, characters, &glyphs, characters.count)
        let paragraph = CTParagraphStyleCreate(nil, 0)
        return NSAttributedString(
            string: body,
            attributes: [
                kCTFontAttributeName as NSAttributedString.Key: base,
                kCTForegroundColorAttributeName as NSAttributedString.Key: CGColor(gray: 0.08, alpha: 1),
                kCTParagraphStyleAttributeName as NSAttributedString.Key: paragraph
            ]
        )
    }

    private static func bounded(_ value: String) -> String {
        String(value.prefix(512)).replacingOccurrences(of: "\u{0000}", with: "")
    }
}
