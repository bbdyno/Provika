import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import ImageIO
import Vision

/// 온디바이스 Apple `Vision` 기반 번호판 후보 추출·한국/글로벌 정규식 검증·선명도(라플라시안 분산) 채점기.
enum LicensePlateDetector {
    private static let koreanModernRegex = try! NSRegularExpression(
        pattern: #"\d{2,3}\s*[가-힣]\s*\d{4}"#
    )
    private static let koreanRegionalRegex = try! NSRegularExpression(
        pattern: #"[가-힣]{2}\s*\d{2}\s*[가-힣]\s*\d{4}"#
    )
    private static let chinaPlateRegex = try! NSRegularExpression(
        pattern: #"[京津沪渝冀豫云辽黑湘皖鲁新苏浙赣鄂桂甘晋蒙陕吉闽贵粤青藏川宁琼][A-Z][\s·•\-]?[A-Z0-9]{5,6}"#
    )
    private static let globalAlphaNumFirstRegex = try! NSRegularExpression(
        pattern: #"\b[A-Z]{1,3}[\-\s]?[0-9]{2,4}[\-\s]?[A-Z0-9]{1,3}\b"#
    )
    private static let globalDigitsFirstRegex = try! NSRegularExpression(
        pattern: #"\b[0-9]{2,4}[\-\s]?[A-Z]{2,3}[\-\s]?[0-9]{1,4}\b"#
    )

    private static let excludedOverlayTokens: Set<String> = [
        "GPS", "IOS", "PROVIKA", "REC", "SHA256", "UTC", "HEVC", "H264", "AUTO"
    ]

    /// 텍스트에서 한국형 또는 국제형 번호판 후보 문자열을 추출해 원문과 정규화 키를 반환한다.
    static func extractPlateMatch(from rawText: String) -> (display: String, normalized: String)? {
        let cleaned = rawText
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count >= 5, cleaned.count <= 24 else { return nil }

        // 날짜·시각 형식 제외
        if cleaned.range(of: #"^\d{4}[\-/.]\d{2}[\-/.]\d{2}"#, options: .regularExpression) != nil {
            return nil
        }
        if cleaned.range(of: #"^\d{1,2}:\d{2}(:\d{2})?$"#, options: .regularExpression) != nil {
            return nil
        }

        let nsText = cleaned as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)

        // 1순위: 한국 지역명 포함 번호판 (예: 서울 12가 3456)
        if let match = koreanRegionalRegex.firstMatch(in: cleaned, range: fullRange) {
            let matched = nsText.substring(with: match.range).trimmingCharacters(in: .whitespaces)
            return (matched, normalizePlateText(matched))
        }

        // 2순위: 한국 표준 2~3자리 번호판 (예: 12가 3456, 123나4567)
        if let match = koreanModernRegex.firstMatch(in: cleaned, range: fullRange) {
            let matched = nsText.substring(with: match.range).trimmingCharacters(in: .whitespaces)
            return (matched, normalizePlateText(matched))
        }

        // 3순위: 중국 번호판
        let upper = cleaned.uppercased()
        let nsUpper = upper as NSString
        let upperRange = NSRange(location: 0, length: nsUpper.length)
        if let match = chinaPlateRegex.firstMatch(in: upper, range: upperRange) {
            let matched = nsUpper.substring(with: match.range).trimmingCharacters(in: .whitespaces)
            return (matched, normalizePlateText(matched))
        }

        // 4순위: 글로벌 영문+숫자 조합 번호판
        for regex in [globalAlphaNumFirstRegex, globalDigitsFirstRegex] {
            if let match = regex.firstMatch(in: upper, range: upperRange) {
                let matched = nsUpper.substring(with: match.range).trimmingCharacters(in: .whitespaces)
                let normalized = normalizePlateText(matched)
                guard normalized.count >= 5, normalized.count <= 10 else { continue }
                let hasLetter = normalized.unicodeScalars.contains { CharacterSet.uppercaseLetters.contains($0) }
                let hasDigit = normalized.unicodeScalars.contains { CharacterSet.decimalDigits.contains($0) }
                guard hasLetter && hasDigit else { continue }
                if excludedOverlayTokens.contains(where: { normalized.contains($0) }) {
                    continue
                }
                return (matched, normalized)
            }
        }

        return nil
    }

    static func matchesAnyPlatePattern(_ text: String) -> Bool {
        extractPlateMatch(from: text) != nil
    }

    static func normalizePlateText(_ text: String) -> String {
        text.uppercased()
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: "·", with: "")
            .replacingOccurrences(of: "•", with: "")
    }

    /// 2차원 라플라시안 분산을 계산해 번호판 크롭의 선명도를 정량 평가한다.
    static func computeSharpnessScore(
        of cgImage: CGImage,
        normalizedROI: EvidenceAssistMetadata.NormalizedROI? = nil
    ) -> Double {
        let targetImage: CGImage
        if let roi = normalizedROI {
            let imgW = Double(cgImage.width)
            let imgH = Double(cgImage.height)
            let cropRect = CGRect(
                x: max(0, roi.x * imgW),
                y: max(0, roi.y * imgH),
                width: min(imgW, max(4, roi.width * imgW)),
                height: min(imgH, max(4, roi.height * imgH))
            ).integral
            targetImage = cgImage.cropping(to: cropRect) ?? cgImage
        } else {
            targetImage = cgImage
        }

        let sampleW = min(max(targetImage.width, 8), 160)
        let sampleH = min(max(targetImage.height, 8), 64)
        var gray = [UInt8](repeating: 0, count: sampleW * sampleH)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: &gray,
            width: sampleW,
            height: sampleH,
            bitsPerComponent: 8,
            bytesPerRow: sampleW,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return 0
        }
        ctx.interpolationQuality = .medium
        ctx.draw(targetImage, in: CGRect(x: 0, y: 0, width: sampleW, height: sampleH))

        guard sampleW >= 3, sampleH >= 3 else { return 0 }
        var sum = 0.0
        var sumSq = 0.0
        var count = 0

        for y in 1..<(sampleH - 1) {
            let row = y * sampleW
            for x in 1..<(sampleW - 1) {
                let center = Int(gray[row + x])
                let lap = -4 * center
                    + Int(gray[row + x - 1])
                    + Int(gray[row + x + 1])
                    + Int(gray[row - sampleW + x])
                    + Int(gray[row + sampleW + x])
                let val = Double(lap)
                sum += val
                sumSq += val * val
                count += 1
            }
        }
        guard count > 0 else { return 0 }
        let mean = sum / Double(count)
        return max(0, (sumSq / Double(count)) - (mean * mean))
    }

    static func computeSharpnessScore(
        in pixelBuffer: CVPixelBuffer,
        normalizedROI: EvidenceAssistMetadata.NormalizedROI
    ) -> Double {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let bufW = CVPixelBufferGetWidth(pixelBuffer)
        let bufH = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let format = CVPixelBufferGetPixelFormatType(pixelBuffer)
        guard format == kCVPixelFormatType_32BGRA,
              let base = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            let ci = CIImage(cvPixelBuffer: pixelBuffer)
            let context = CIContext(options: [.useSoftwareRenderer: false])
            guard let cg = context.createCGImage(ci, from: ci.extent) else { return 0 }
            return computeSharpnessScore(of: cg, normalizedROI: normalizedROI)
        }

        let ptr = base.assumingMemoryBound(to: UInt8.self)
        let startX = max(1, min(bufW - 2, Int(normalizedROI.x * Double(bufW))))
        let endX = max(startX + 1, min(bufW - 1, Int((normalizedROI.x + normalizedROI.width) * Double(bufW))))
        let startY = max(1, min(bufH - 2, Int(normalizedROI.y * Double(bufH))))
        let endY = max(startY + 1, min(bufH - 1, Int((normalizedROI.y + normalizedROI.height) * Double(bufH))))

        let stepX = max(1, (endX - startX) / 96)
        let stepY = max(1, (endY - startY) / 48)

        @inline(__always)
        func luma(_ x: Int, _ y: Int) -> Int {
            let offset = y * bytesPerRow + x * 4
            let b = Int(ptr[offset])
            let g = Int(ptr[offset + 1])
            let r = Int(ptr[offset + 2])
            return (r * 77 + g * 150 + b * 29) >> 8
        }

        var sum = 0.0
        var sumSq = 0.0
        var count = 0
        var y = startY
        while y < endY {
            var x = startX
            while x < endX {
                let c = luma(x, y)
                let lap = -4 * c
                    + luma(max(0, x - stepX), y)
                    + luma(min(bufW - 1, x + stepX), y)
                    + luma(x, max(0, y - stepY))
                    + luma(x, min(bufH - 1, y + stepY))
                let val = Double(lap)
                sum += val
                sumSq += val * val
                count += 1
                x += stepX
            }
            y += stepY
        }
        guard count > 0 else { return 0 }
        let mean = sum / Double(count)
        return max(0, (sumSq / Double(count)) - (mean * mean))
    }

    static func recognizePlates(
        in pixelBuffer: CVPixelBuffer,
        accurate: Bool = false,
        observedOffsetSeconds: Double? = nil
    ) -> [EvidenceAssistMetadata.PlateCandidate] {
        var detected: [EvidenceAssistMetadata.PlateCandidate] = []
        let request = VNRecognizeTextRequest { req, _ in
            guard let observations = req.results as? [VNRecognizedTextObservation] else { return }
            for obs in observations {
                guard let top = obs.topCandidates(1).first,
                      let match = extractPlateMatch(from: top.string) else {
                    continue
                }
                let roi = EvidenceAssistMetadata.NormalizedROI.fromVisionBoundingBox(obs.boundingBox)
                let sharpness = computeSharpnessScore(in: pixelBuffer, normalizedROI: roi)
                detected.append(.init(
                    text: match.display,
                    normalizedText: match.normalized,
                    confidence: Double(top.confidence),
                    sharpnessScore: sharpness,
                    boundingBox: roi,
                    observedOffsetSeconds: observedOffsetSeconds
                ))
            }
        }
        request.recognitionLevel = accurate ? .accurate : .fast
        request.recognitionLanguages = ["ko-KR", "en-US"]
        request.usesLanguageCorrection = false

        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up, options: [:])
        try? handler.perform([request])
        return detected
    }

    static func recognizePlates(in cgImage: CGImage) -> [EvidenceAssistMetadata.PlateCandidate] {
        var detected: [EvidenceAssistMetadata.PlateCandidate] = []
        let request = VNRecognizeTextRequest { req, _ in
            guard let observations = req.results as? [VNRecognizedTextObservation] else { return }
            for obs in observations {
                guard let top = obs.topCandidates(1).first,
                      let match = extractPlateMatch(from: top.string) else {
                    continue
                }
                let roi = EvidenceAssistMetadata.NormalizedROI.fromVisionBoundingBox(obs.boundingBox)
                let sharpness = computeSharpnessScore(of: cgImage, normalizedROI: roi)
                detected.append(.init(
                    text: match.display,
                    normalizedText: match.normalized,
                    confidence: Double(top.confidence),
                    sharpnessScore: sharpness,
                    boundingBox: roi,
                    observedOffsetSeconds: nil
                ))
            }
        }
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["ko-KR", "en-US"]
        request.usesLanguageCorrection = false

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        try? handler.perform([request])
        return rankAndDeduplicate(detected)
    }

    /// 정규화된 번호판 문자열 기준으로 중복을 제거하고 `선명도 × 신뢰도` 순으로 상위 후보를 반환한다.
    static func rankAndDeduplicate(
        _ candidates: [EvidenceAssistMetadata.PlateCandidate],
        limit: Int = 5
    ) -> [EvidenceAssistMetadata.PlateCandidate] {
        var bestByNormalized: [String: EvidenceAssistMetadata.PlateCandidate] = [:]
        for candidate in candidates {
            let score = compositeScore(of: candidate)
            if let existing = bestByNormalized[candidate.normalizedText] {
                if score > compositeScore(of: existing) {
                    bestByNormalized[candidate.normalizedText] = candidate
                }
            } else {
                bestByNormalized[candidate.normalizedText] = candidate
            }
        }
        return bestByNormalized.values
            .sorted { compositeScore(of: $0) > compositeScore(of: $1) }
            .prefix(max(1, limit))
            .map { $0 }
    }

    static func compositeScore(of candidate: EvidenceAssistMetadata.PlateCandidate) -> Double {
        let clampedConfidence = min(max(candidate.confidence, 0.05), 1.0)
        return max(candidate.sharpnessScore, 1.0) * (0.45 + 0.55 * clampedConfidence)
    }
}
