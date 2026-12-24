import AVFoundation
import CoreGraphics
import CoreImage
import CoreLocation
import CoreVideo
import Foundation
import Security
import UIKit
import XCTest
@testable import Provika

final class Wave2SmartDashcamAndAssistTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("Wave2SmartDashcamAndAssistTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempRoot)
    }

    // MARK: - 1. LicensePlateDetector Regex, Sharpness Scoring, & Deduplication

    func testLicensePlatePatternsAndOverlayRejection() {
        XCTAssertEqual(LicensePlateDetector.extractPlateMatch(from: "12가 3456")?.normalized, "12가3456")
        XCTAssertEqual(LicensePlateDetector.extractPlateMatch(from: "123나4567")?.normalized, "123나4567")
        XCTAssertEqual(LicensePlateDetector.extractPlateMatch(from: "서울 12가 3456")?.normalized, "서울12가3456")
        XCTAssertEqual(LicensePlateDetector.extractPlateMatch(from: "粤B·12345")?.normalized, "粤B12345")
        XCTAssertEqual(LicensePlateDetector.extractPlateMatch(from: "ABC-1234")?.normalized, "ABC1234")

        // 타임스탬프·GPS·앱 오버레이 문구는 번호판으로 오인하지 않아야 한다.
        XCTAssertNil(LicensePlateDetector.extractPlateMatch(from: "2026-08-30 14:22:10"))
        XCTAssertNil(LicensePlateDetector.extractPlateMatch(from: "14:22:10"))
        XCTAssertNil(LicensePlateDetector.extractPlateMatch(from: "GPS: 37.5665"))
        XCTAssertNil(LicensePlateDetector.extractPlateMatch(from: "Provika v2.0"))
    }

    func testSharpnessScoringAndCandidateDeduplication() throws {
        let sharpImage = try makeTestPatternCGImage(width: 120, height: 48, sharpEdges: true)
        let flatImage = try makeTestPatternCGImage(width: 120, height: 48, sharpEdges: false)

        let sharpScore = LicensePlateDetector.computeSharpnessScore(of: sharpImage)
        let flatScore = LicensePlateDetector.computeSharpnessScore(of: flatImage)
        XCTAssertGreaterThan(sharpScore, flatScore + 100, "High-contrast sharp edges must score higher than blurred/flat regions")

        let blurryCandidate = EvidenceAssistMetadata.PlateCandidate(
            text: "123가 4567",
            normalizedText: "123가4567",
            confidence: 0.85,
            sharpnessScore: 25.0,
            observedOffsetSeconds: 1.0
        )
        let sharpCandidate = EvidenceAssistMetadata.PlateCandidate(
            text: "123가4567",
            normalizedText: "123가4567",
            confidence: 0.90,
            sharpnessScore: 480.0,
            observedOffsetSeconds: 2.2
        )
        let otherCandidate = EvidenceAssistMetadata.PlateCandidate(
            text: "45나 6789",
            normalizedText: "45나6789",
            confidence: 0.80,
            sharpnessScore: 120.0,
            observedOffsetSeconds: 3.0
        )

        let ranked = LicensePlateDetector.rankAndDeduplicate([blurryCandidate, otherCandidate, sharpCandidate])
        XCTAssertEqual(ranked.count, 2)
        XCTAssertEqual(ranked[0].normalizedText, "123가4567")
        XCTAssertEqual(ranked[0].sharpnessScore, 480.0)
        XCTAssertEqual(ranked[1].normalizedText, "45나6789")
    }

    // MARK: - 2. EvidenceAssistStore & Gallery Plate Search

    func testEvidenceAssistStorePersistenceAndGallerySearchIntegration() throws {
        let assistRoot = tempRoot.appendingPathComponent("Assist", isDirectory: true)
        let pkgID = UUID()
        let key = EvidenceAssistStore.packageKey(forPackageID: pkgID)

        let initial = EvidenceAssistMetadata(
            packageKey: key,
            plateCandidates: [
                .init(text: "157하 8901", normalizedText: "157하8901", confidence: 0.93, sharpnessScore: 310)
            ],
            bookmarks: [
                .init(offsetSeconds: 4.5, kind: .manual, label: "Bookmark")
            ],
            primaryROI: .init(x: 0.4, y: 0.5, width: 0.2, height: 0.1)
        )
        try EvidenceAssistStore.save(initial, root: assistRoot)
        _ = try EvidenceAssistStore.appendBookmark(
            .init(offsetSeconds: 1.2, kind: .watchRemote, label: "Watch"),
            forKey: key,
            root: assistRoot
        )

        let loaded = try XCTUnwrap(EvidenceAssistStore.load(forRecordID: "video-package:\(key)", root: assistRoot))
        XCTAssertEqual(loaded.plateCandidates.map(\.normalizedText), ["157하8901"])
        // 북마크는 오프셋 시간순으로 정렬되어야 한다.
        XCTAssertEqual(loaded.bookmarks.map(\.offsetSeconds), [1.2, 4.5])

        let tokens = EvidenceAssistStore.searchIndexTokens(root: assistRoot)
        let recordMatch = EvidenceRecord(
            id: "video-package:\(key)",
            capturedAt: Date(),
            evidenceKindRawValue: EvidenceKind.videoEvidence.rawValue
        )
        let recordOther = EvidenceRecord(
            id: "video-package:\(UUID().uuidString.lowercased())",
            capturedAt: Date(),
            evidenceKindRawValue: EvidenceKind.videoEvidence.rawValue
        )

        let vm = GalleryViewModel()
        let filtered = vm.filterEvidenceRecords(
            [recordMatch, recordOther],
            allDates: true,
            selectedDate: Date(),
            kindFilter: .all,
            unreportedOnly: false,
            searchQuery: "157하8901",
            assistSearchTokens: tokens
        )
        XCTAssertEqual(filtered.map(\.id), [recordMatch.id])
    }

    // MARK: - 3. AutoSentinelService Thermal Policy, Impact, & Visual Motion State Machines

    func testAutoSentinelThermalImpactAndVisualMotionEvaluators() {
        // 발열 정책 검증 (4Hz -> 1Hz -> 일시중지)
        let nominal = AutoSentinelService.ThermalScanPolicy.evaluate(.nominal)
        XCTAssertEqual(nominal.scanIntervalSeconds, 0.25)
        XCTAssertFalse(nominal.isPaused)
        XCTAssertFalse(nominal.isThrottled)

        let serious = AutoSentinelService.ThermalScanPolicy.evaluate(.serious)
        XCTAssertEqual(serious.scanIntervalSeconds, 1.0)
        XCTAssertFalse(serious.isPaused)
        XCTAssertTrue(serious.isThrottled)

        let critical = AutoSentinelService.ThermalScanPolicy.evaluate(.critical)
        XCTAssertTrue(critical.isPaused)
        XCTAssertTrue(critical.isThrottled)

        // 충격 감지기 감도별 임계값(high=1.35g, medium=1.8g, low=2.35g) 및 20초 쿨다운 검증
        var impact = AutoSentinelService.ImpactEvaluator()
        XCTAssertFalse(impact.evaluate(userAccelerationX: 1.5, y: 0, z: 0, sensitivity: .medium, timestamp: 100))
        XCTAssertTrue(impact.evaluate(userAccelerationX: 1.5, y: 0, z: 0, sensitivity: .high, timestamp: 100))
        // 20초 쿨다운 내 재트리거 차단
        XCTAssertFalse(impact.evaluate(userAccelerationX: 2.8, y: 0, z: 0, sensitivity: .high, timestamp: 112))
        // 20초 경과 후 정상 재트리거
        XCTAssertTrue(impact.evaluate(userAccelerationX: 2.4, y: 0, z: 0, sensitivity: .low, timestamp: 125))

        // 시각 모션 감지기 (중앙 급팽창 및 측면 창문 투기 감지 + 쿨다운) 검증
        var motion = AutoSentinelService.VisualMotionEvaluator()
        let count = AutoSentinelService.VisualMotionEvaluator.gridWidth * AutoSentinelService.VisualMotionEvaluator.gridHeight
        let baseline = [Double](repeating: 0.2, count: count)
        XCTAssertFalse(motion.evaluate(lumaGrid: baseline, timestamp: 10))
        XCTAssertFalse(motion.evaluate(lumaGrid: baseline, timestamp: 11))

        // 측면 창문(x: 0..<8, y: 5..<14) 국소 투기 모션 급변 주입
        var lateralThrownGrid = baseline
        for y in 5..<14 {
            for x in 0..<8 {
                lateralThrownGrid[y * 32 + x] = 0.85
            }
        }
        XCTAssertTrue(motion.evaluate(lumaGrid: lateralThrownGrid, timestamp: 12))
        // 쿨다운 내 추가 급변은 무시
        XCTAssertFalse(motion.evaluate(lumaGrid: baseline, timestamp: 20))
    }

    // MARK: - 4. Deterministic ROI Contrast, Privacy Pixelation, Assist Slow-Mo, Portal MP4, & PDF Page 2

    func testDeterministicForensicPipelinePrivacyBlurAssistClipAndPDFPage2() async throws {
        let baseCG = try makeTestPatternCGImage(width: 320, height: 240, sharpEdges: true)
        let roi = EvidenceAssistMetadata.NormalizedROI(x: 0.35, y: 0.45, width: 0.3, height: 0.2)

        // 1) 결정론적 2.5배 확대·명암 보정: 두 번 실행해도 픽셀 바이트가 100% 동일해야 한다 (생성형 AI 미사용 증명).
        let cropA = try XCTUnwrap(EvidencePDFReportGenerator.cropAndEnhanceDeterministicROI(from: baseCG, roi: roi, zoomFactor: 2.5))
        let cropB = try XCTUnwrap(EvidencePDFReportGenerator.cropAndEnhanceDeterministicROI(from: baseCG, roi: roi, zoomFactor: 2.5))
        XCTAssertEqual(pngBytes(of: cropA), pngBytes(of: cropB))

        // 2) 프라이버시 모자이크: 지정 영역 내부만 변경되고 영역 바깥 픽셀은 보존되어야 한다.
        let ciInput = CIImage(cgImage: baseCG)
        let redactBox = EvidenceAssistMetadata.NormalizedROI(x: 0.05, y: 0.05, width: 0.2, height: 0.2)
        let redactedCI = EvidenceAssistMediaProcessor.applyPrivacyPixelation(
            to: ciInput,
            normalizedTopLeftBoxes: [redactBox],
            pixelScale: 20
        )
        let ciContext = CIContext(options: [.useSoftwareRenderer: false])
        let redactedCG = try XCTUnwrap(ciContext.createCGImage(redactedCI, from: ciInput.extent))
        XCTAssertNotEqual(pngBytes(of: baseCG), pngBytes(of: redactedCG))

        // 우하단 비모자이크 영역(x: 220..300, y: 160..220)의 실제 픽셀 값은 원본과 동일해야 하고,
        // 좌상단 모자이크 대상 영역(x: 16..80, y: 12..60)의 픽셀 값은 모자이크로 변경되어야 한다.
        let safeCorner = CGRect(x: 220, y: 160, width: 80, height: 60)
        let origCorner = try XCTUnwrap(baseCG.cropping(to: safeCorner))
        let redactedCorner = try XCTUnwrap(redactedCG.cropping(to: safeCorner))
        XCTAssertEqual(rawRGBABytes(of: origCorner), rawRGBABytes(of: redactedCorner))

        let targetPatch = CGRect(x: 16, y: 12, width: 64, height: 48)
        let origTarget = try XCTUnwrap(baseCG.cropping(to: targetPatch))
        let redactedTarget = try XCTUnwrap(redactedCG.cropping(to: targetPatch))
        XCTAssertNotEqual(rawRGBABytes(of: origTarget), rawRGBABytes(of: redactedTarget))

        // 3) 실제 서명된 Video V2 패키지 생성 후 원본 무결성 보존 + 보조 영상(0.35x) + 포털 MP4 + 2페이지 PDF + ZIP 검증
        let stagedMOV = try await writePlayableTestMOV(at: tempRoot.appendingPathComponent("source.mov"), frameCount: 24, fps: 12)
        let key = try makeEphemeralKey()
        let finalizer = VideoEvidencePackageFinalizerV2(
            signer: Wave2TestSigner(key: key),
            publicKeyProvider: Wave2TestPublicKey(key: key)
        )
        let packageRoot = tempRoot.appendingPathComponent("VideoPackages", isDirectory: true)
        let pipeline = VideoEvidenceCapturePipelineV2(
            rootDirectory: packageRoot,
            metadata: .init(appVersion: "2.0.1", appBuild: "201", deviceModel: "iPhone", systemVersion: "iOS 18.0"),
            finalizer: finalizer
        )
        let pub = pipeline.publish(.init(
            stagedVideoURL: stagedMOV,
            capturedAtUTC: "2026-08-30T12:00:00.000Z",
            finalizedAtUTC: "2026-08-30T12:00:02.000Z",
            audioObservation: .init(microphoneAuthorization: .denied, silentRecordingDecision: .allowWhenMicrophoneDenied, audioIncluded: false),
            location: .init(lat: 37.5665, lng: 126.9780, horizontalAccuracyMeters: 4.0)
        ))
        guard case let .completed(packageDir, _) = pub else {
            return XCTFail("Expected completed V2 package")
        }

        let originalMOV = packageDir.appendingPathComponent("original.mov")
        let hashBefore = try HashCalculator.sha256(of: originalMOV)
        let claimData = try Data(contentsOf: packageDir.appendingPathComponent("claim.json"))
        let claim = try JSONDecoder().decode(VideoEvidenceClaimV2.self, from: claimData)
        let pkgKey = EvidenceAssistStore.packageKey(forPackageID: claim.packageID)

        let assistMeta = EvidenceAssistMetadata(
            packageKey: pkgKey,
            plateCandidates: [.init(text: "12가 3456", normalizedText: "12가3456", confidence: 0.94, sharpnessScore: 340, boundingBox: roi, observedOffsetSeconds: 1.0)],
            bookmarks: [.init(offsetSeconds: 1.0, kind: .manual, label: "Thrown object")],
            primaryROI: roi
        )
        try EvidenceAssistStore.save(assistMeta)
        defer {
            try? FileManager.default.removeItem(at: EvidenceAssistStore.metadataURL(forKey: pkgKey))
            try? FileManager.default.removeItem(at: EvidenceAssistStore.highlightVideoURL(forKey: pkgKey))
        }

        // Zoom & 0.35x Slow-Mo Assist Clip 생성
        let assistOutURL = tempRoot.appendingPathComponent("assist-out.mp4")
        let generatedAssist = try await EvidenceAssistMediaProcessor.generateZoomSlowMoAssistClip(
            sourceVideoURL: originalMOV,
            originalSHA256: hashBefore,
            assist: assistMeta,
            packageKey: pkgKey,
            destinationURL: assistOutURL
        )
        let assistAsset = AVURLAsset(url: generatedAssist)
        let assistPlayable = try await assistAsset.load(.isPlayable)
        let assistDuration = try await assistAsset.load(.duration)
        XCTAssertTrue(assistPlayable)
        // 원본 2.0초 클립을 0.35배 슬로모션으로 늘렸으므로 약 5초 이상이어야 한다.
        XCTAssertGreaterThan(assistDuration.seconds, 4.0)

        // 안전신문고 포털 요약 및 범용 MP4 변환 검증
        let summary = EvidenceAssistMediaProcessor.formatPortalSummary(
            capturedAt: Date(timeIntervalSince1970: 1_756_555_200),
            latitude: 37.5665,
            longitude: 126.9780,
            sha256: hashBefore,
            note: "Cigarette littering",
            assist: assistMeta
        )
        XCTAssertTrue(summary.contains("12가 3456"))
        XCTAssertTrue(summary.contains("https://provika-ios.web.app/verify"))

        let portalMP4 = try await EvidenceAssistMediaProcessor.exportPortalCompatibleMedia(
            sourceMediaURL: originalMOV,
            isPhoto: false,
            destinationDirectory: tempRoot,
            baseName: "portal"
        )
        XCTAssertEqual(portalMP4.pathExtension, "mp4")
        let portalPlayable = try await AVURLAsset(url: portalMP4).load(.isPlayable)
        XCTAssertTrue(portalPlayable)

        // PDF Page 2 시각 보조 자료 검증 (연속 6프레임 + 2.5x ROI 크롭 -> 총 2페이지 PDF)
        let supplement = try XCTUnwrap(EvidencePDFReportGenerator.buildVisualSupplement(videoURL: originalMOV, assist: assistMeta))
        XCTAssertEqual(supplement.keyframes.count, 6)
        XCTAssertNotNil(supplement.zoomedROICrop)

        let pdfURL = tempRoot.appendingPathComponent("two-page-report.pdf")
        try EvidencePDFReportGenerator.write(
            videoClaim: claim,
            language: .korean,
            visualSupplement: supplement,
            to: pdfURL
        )
        let pdfDoc = try XCTUnwrap(CGPDFDocument(pdfURL as CFURL))
        XCTAssertEqual(pdfDoc.numberOfPages, 2)

        // ZIP 패키지 내보내기 시 assist/assist_highlight.mp4가 포함되면서도 외부 검증기는 통과하고 원본 해시는 불변이어야 한다.
        let zipOut = tempRoot.appendingPathComponent("full-export.zip")
        XCTAssertEqual(
            EvidenceExportService().exportVideoPackage(packageDirectory: packageDir, destination: zipOut, reportLanguage: .english),
            .success(zipOut)
        )
        let zipBytes = try Data(contentsOf: zipOut)
        XCTAssertNotNil(zipBytes.range(of: Data("assist/assist_highlight.mp4".utf8)))
        XCTAssertEqual(ExternalEvidenceZIPVerifier().verifyArchive(at: zipOut), .valid(.videoV2))
        XCTAssertEqual(try HashCalculator.sha256(of: originalMOV), hashBefore)
        XCTAssertEqual(VideoEvidencePackageVerifierV2().verify(packageDirectory: packageDir), .valid)
    }

    // MARK: - 5. End-to-End Photo V2 & Video V2 ZIP Export (with 2-Page PDF & Assist Clip)

    func testPhotoV2AndVideoV2ExportedZIPArchivesWithPDFAndAssistHighlightVerifyEndToEnd() async throws {
        let key = try makeEphemeralKey()
        let signer = Wave2TestSigner(key: key)
        let pubKey = Wave2TestPublicKey(key: key)

        // 1) Real Photo V2 Package -> Exported ZIP (with Evidence Report.pdf)
        let photoRoot = tempRoot.appendingPathComponent("PhotoPackages", isDirectory: true)
        let photoFinalizer = PhotoEvidencePackageFinalizerV2(signer: signer, publicKeyProvider: pubKey)
        let photoPipeline = PhotoEvidenceCapturePipelineV2(
            rootDirectory: photoRoot,
            metadata: .init(appName: "Provika", appVersion: "2.0.1", appBuild: "201", deviceModel: "iPhone", systemVersion: "iOS 18.0"),
            finalizer: photoFinalizer
        )
        let photoCG = try makeTestPatternCGImage(width: 640, height: 480, sharpEdges: true)
        let jpegData = try XCTUnwrap(UIImage(cgImage: photoCG).jpegData(compressionQuality: 0.92))
        let photoCaptureInput = PhotoEvidenceCaptureResultV2(
            fileData: jpegData,
            pixelWidth: 640,
            pixelHeight: 480,
            mediaType: "image/jpeg",
            capturedAt: Date(timeIntervalSince1970: 1_756_555_200)
        )
        let photoLocation = CLLocation(
            coordinate: .init(latitude: 37.5665, longitude: 126.9780),
            altitude: 38.0,
            horizontalAccuracy: 4.2,
            verticalAccuracy: 5.0,
            course: 90.0,
            speed: 8.5,
            timestamp: Date(timeIntervalSince1970: 1_756_555_200)
        )
        let photoOutcome: PhotoEvidenceCapturePipelineResultV2 = await withCheckedContinuation { continuation in
            photoPipeline.capture(photoCaptureInput, location: photoLocation) { result in
                continuation.resume(returning: result)
            }
        }
        guard case let .success(photoPackageDir, _) = photoOutcome else {
            return XCTFail("Expected valid Photo V2 package, got \(photoOutcome)")
        }

        let photoZipURL = tempRoot.appendingPathComponent("ios-photo-v2-export.zip")
        XCTAssertEqual(
            EvidenceExportService().exportPhotoPackage(
                packageDirectory: photoPackageDir,
                destination: photoZipURL,
                reportLanguage: .korean
            ),
            .success(photoZipURL)
        )
        XCTAssertEqual(ExternalEvidenceZIPVerifier().verifyArchive(at: photoZipURL), .valid(.photoV2))
        let photoZipData = try Data(contentsOf: photoZipURL)
        XCTAssertNotNil(photoZipData.range(of: Data("Evidence Report.pdf".utf8)))
        let extractedPhotoPDF = try extractStoredEntry(named: "Evidence Report.pdf", from: photoZipData)
        let photoPDFDoc = try XCTUnwrap(CGPDFDocument(CGDataProvider(data: extractedPhotoPDF as CFData)!))
        XCTAssertEqual(photoPDFDoc.numberOfPages, 1)

        // 2) Real Video V2 Package + Assist Highlight Clip -> Exported ZIP (with 2-page visual Evidence Report.pdf + assist/assist_highlight.mp4)
        let stagedMOV = try await writePlayableTestMOV(at: tempRoot.appendingPathComponent("e2e-source.mov"), frameCount: 24, fps: 12)
        let videoRoot = tempRoot.appendingPathComponent("VideoPackagesE2E", isDirectory: true)
        let videoFinalizer = VideoEvidencePackageFinalizerV2(signer: signer, publicKeyProvider: pubKey)
        let videoPipeline = VideoEvidenceCapturePipelineV2(
            rootDirectory: videoRoot,
            metadata: .init(appVersion: "2.0.1", appBuild: "201", deviceModel: "iPhone", systemVersion: "iOS 18.0"),
            finalizer: videoFinalizer
        )
        let videoPub = videoPipeline.publish(.init(
            stagedVideoURL: stagedMOV,
            capturedAtUTC: "2026-08-30T12:00:00.000Z",
            finalizedAtUTC: "2026-08-30T12:00:02.000Z",
            audioObservation: .init(microphoneAuthorization: .denied, silentRecordingDecision: .allowWhenMicrophoneDenied, audioIncluded: false),
            location: .init(lat: 37.5665, lng: 126.9780, horizontalAccuracyMeters: 4.0)
        ))
        guard case let .completed(videoPackageDir, _) = videoPub else {
            return XCTFail("Expected valid Video V2 package, got \(videoPub)")
        }

        let originalMOV = videoPackageDir.appendingPathComponent("original.mov")
        let videoSHA256 = try HashCalculator.sha256(of: originalMOV)
        let videoClaim = try JSONDecoder().decode(
            VideoEvidenceClaimV2.self,
            from: Data(contentsOf: videoPackageDir.appendingPathComponent("claim.json"))
        )
        let pkgKey = EvidenceAssistStore.packageKey(forPackageID: videoClaim.packageID)
        let roi = EvidenceAssistMetadata.NormalizedROI(x: 0.35, y: 0.45, width: 0.30, height: 0.20)
        let assistMeta = EvidenceAssistMetadata(
            packageKey: pkgKey,
            plateCandidates: [
                .init(text: "12가 3456", normalizedText: "12가3456", confidence: 0.94, sharpnessScore: 340, boundingBox: roi, observedOffsetSeconds: 1.0)
            ],
            bookmarks: [
                .init(offsetSeconds: 1.0, kind: .manual, label: "Thrown object")
            ],
            primaryROI: roi
        )
        try EvidenceAssistStore.save(assistMeta)
        let storeHighlightURL = EvidenceAssistStore.highlightVideoURL(forKey: pkgKey)
        defer {
            try? FileManager.default.removeItem(at: EvidenceAssistStore.metadataURL(forKey: pkgKey))
            try? FileManager.default.removeItem(at: storeHighlightURL)
        }
        _ = try await EvidenceAssistMediaProcessor.generateZoomSlowMoAssistClip(
            sourceVideoURL: originalMOV,
            originalSHA256: videoSHA256,
            assist: assistMeta,
            packageKey: pkgKey,
            destinationURL: storeHighlightURL
        )

        let videoZipURL = tempRoot.appendingPathComponent("ios-video-v2-export.zip")
        XCTAssertEqual(
            EvidenceExportService().exportVideoPackage(
                packageDirectory: videoPackageDir,
                destination: videoZipURL,
                reportLanguage: .korean
            ),
            .success(videoZipURL)
        )
        XCTAssertEqual(ExternalEvidenceZIPVerifier().verifyArchive(at: videoZipURL), .valid(.videoV2))
        let videoZipData = try Data(contentsOf: videoZipURL)
        XCTAssertNotNil(videoZipData.range(of: Data("Evidence Report.pdf".utf8)))
        XCTAssertNotNil(videoZipData.range(of: Data("assist/assist_highlight.mp4".utf8)))
        let extractedVideoPDF = try extractStoredEntry(named: "Evidence Report.pdf", from: videoZipData)
        let videoPDFDoc = try XCTUnwrap(CGPDFDocument(CGDataProvider(data: extractedVideoPDF as CFData)!))
        XCTAssertEqual(videoPDFDoc.numberOfPages, 2)

        if let exportDirPath = ProcessInfo.processInfo.environment["PROVIKA_E2E_EXPORT_DIR"],
           !exportDirPath.isEmpty {
            let exportDir = URL(fileURLWithPath: exportDirPath, isDirectory: true)
            try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
            let outPhotoZip = exportDir.appendingPathComponent("ios-photo-v2-export.zip")
            let outVideoZip = exportDir.appendingPathComponent("ios-video-v2-export.zip")
            try? FileManager.default.removeItem(at: outPhotoZip)
            try? FileManager.default.removeItem(at: outVideoZip)
            try FileManager.default.copyItem(at: photoZipURL, to: outPhotoZip)
            try FileManager.default.copyItem(at: videoZipURL, to: outVideoZip)
        }
    }

    private func extractStoredEntry(named targetName: String, from archive: Data) throws -> Data {
        func u16(_ at: Int) -> Int { Int(archive[at]) | (Int(archive[at + 1]) << 8) }
        func u32(_ at: Int) -> Int {
            Int(archive[at]) | (Int(archive[at + 1]) << 8) | (Int(archive[at + 2]) << 16) | (Int(archive[at + 3]) << 24)
        }
        var offset = 0
        while offset + 30 <= archive.count, u32(offset) == 0x04034b50 {
            let size = u32(offset + 18)
            let nameLen = u16(offset + 26)
            let extraLen = u16(offset + 28)
            let nameStart = offset + 30
            let name = try XCTUnwrap(String(data: archive[nameStart..<(nameStart + nameLen)], encoding: .utf8))
            let bodyStart = nameStart + nameLen + extraLen
            if name == targetName {
                return Data(archive[bodyStart..<(bodyStart + size)])
            }
            offset = bodyStart + size
        }
        throw NSError(domain: "Wave2Tests", code: 404)
    }

    // MARK: - 6. Remote Auto-Switch to Camera Tab

    @MainActor
    func testRemoteStartAndPhotoAutoSwitchToCameraTabWhenForegroundedOnOtherTab() async {
        let control = RemoteCaptureControl(confirmationTimeout: .seconds(2))
        var switchedToCamera = 0
        var photoCalls = 0

        control.activateCameraTabIfPossible = {
            switchedToCamera += 1
            Task { @MainActor in
                control.update(RemoteCaptureSnapshot(available: true, recording: false, startedAt: nil, preRollSeconds: 15))
            }
            return true
        }
        control.attach(.init(
            start: { _ in
                Task { @MainActor in
                    control.update(RemoteCaptureSnapshot(available: true, recording: true, startedAt: Date(), preRollSeconds: 0))
                }
                return true
            },
            stop: { _ in true },
            capturePhoto: { _ in
                photoCalls += 1
                return true
            }
        ))

        // 처음에는 갤러리 탭에 있어 available == false
        control.update(.unavailable)
        let photoOutcome = await control.perform(.photo, from: .pairedWatch)
        XCTAssertEqual(photoOutcome, .photoCaptured)
        XCTAssertEqual(switchedToCamera, 1)
        XCTAssertEqual(photoCalls, 1)

        control.update(.unavailable)
        let startOutcome = await control.perform(.start, from: .pairedWatch)
        XCTAssertEqual(startOutcome, .started)
        XCTAssertEqual(switchedToCamera, 2)
    }

    // MARK: - Helpers

    private func makeTestPatternCGImage(width: Int, height: Int, sharpEdges: Bool) throws -> CGImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format)
        let image = renderer.image { ctx in
            if sharpEdges {
                let tile = 4
                for y in stride(from: 0, to: height, by: tile) {
                    for x in stride(from: 0, to: width, by: tile) {
                        let white = ((x / tile) + (y / tile)).isMultiple(of: 2)
                        (white ? UIColor.white : UIColor.black).setFill()
                        ctx.fill(CGRect(x: x, y: y, width: tile, height: tile))
                    }
                }
            } else {
                UIColor(white: 0.5, alpha: 1).setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            }
        }
        return try XCTUnwrap(image.cgImage)
    }

    private func pngBytes(of cgImage: CGImage) -> Data? {
        UIImage(cgImage: cgImage).pngData()
    }

    private func rawRGBABytes(of cgImage: CGImage) -> [UInt8] {
        let w = cgImage.width
        let h = cgImage.height
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        if let ctx = CGContext(
            data: &buf,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) {
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return buf
    }

    private func writePlayableTestMOV(at url: URL, frameCount: Int, fps: Int32) async throws -> URL {
        let writer = VideoWriter()
        try writer.startWriting(to: url, width: 320, height: 240, codec: .h264, includeAudio: false)
        for idx in 0..<frameCount {
            let pb = try makeSolidOrPatternPixelBuffer(width: 320, height: 240, frameIndex: idx)
            writer.appendVideoBuffer(pb, at: CMTime(value: CMTimeValue(idx), timescale: fps))
            try await Task.sleep(for: .milliseconds(4))
        }
        let raw = await writer.finishWriting()
        return try XCTUnwrap(raw)
    }

    private func makeSolidOrPatternPixelBuffer(width: Int, height: Int, frameIndex: Int) throws -> CVPixelBuffer {
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:]
        ]
        var pb: CVPixelBuffer?
        guard CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pb
        ) == kCVReturnSuccess, let pixelBuffer = pb else {
            throw NSError(domain: "Wave2Tests", code: 1)
        }
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        if let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
            let ptr = base.assumingMemoryBound(to: UInt8.self)
            let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
            for y in 0..<height {
                let row = y * bytesPerRow
                for x in 0..<width {
                    let stripe = ((x + frameIndex * 4) / 8 + (y / 8)).isMultiple(of: 2)
                    let val: UInt8 = stripe ? 220 : 40
                    ptr[row + x * 4] = val
                    ptr[row + x * 4 + 1] = val
                    ptr[row + x * 4 + 2] = val
                    ptr[row + x * 4 + 3] = 255
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
        return pixelBuffer
    }

    private func makeEphemeralKey() throws -> SecKey {
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecPrivateKeyAttrs as String: [kSecAttrIsPermanent as String: false]
        ]
        return try XCTUnwrap(SecKeyCreateRandomKey(attributes as CFDictionary, nil))
    }
}

private struct Wave2TestSigner: PhotoEvidenceSigningV2 {
    let key: SecKey
    func sign(_ data: Data) throws -> Data {
        guard let sig = SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256, data as CFData, nil) else {
            throw NSError(domain: "Wave2Tests", code: 2)
        }
        return sig as Data
    }
}

private struct Wave2TestPublicKey: PhotoEvidencePublicKeyProvidingV2 {
    let key: SecKey
    func publicKeyData() throws -> Data {
        guard let pub = SecKeyCopyPublicKey(key),
              let rep = SecKeyCopyExternalRepresentation(pub, nil) else {
            throw NSError(domain: "Wave2Tests", code: 3)
        }
        return rep as Data
    }
}
