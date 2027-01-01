import AVFoundation
import Compression
import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import Security
import SwiftData
import UIKit
import XCTest
@testable import Provika

final class Wave1MediaAndExportTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("Wave1MediaAndExportTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempRoot)
    }

    // MARK: - 1. Compressed PreRecordBuffer & Landscape Passthrough MOV

    func testCompressedPreRecordBufferTrimsToKeyframeWindowWithMinimalRAM() throws {
        let buffer = PreRecordBuffer(duration: 2.0, codec: .h264, frameRate: 15)
        var observedSeconds: [Int] = []
        buffer.onBufferedSecondsChanged = { observedSeconds.append($0) }

        // 4초(60프레임) 분량의 640x360 BGRA 프레임을 공급한다 (비압축 시 ~55MB, 압축 시 수백 KB 미만).
        let frameCount = 60
        for index in 0..<frameCount {
            let pb = try makePixelBuffer(width: 360, height: 640, lumaSeed: UInt8((index * 7) & 0xff))
            let pts = CMTime(value: CMTimeValue(index), timescale: 15)
            buffer.appendVideo(time: pts, renderedBuffer: pb, orientation: .up)
        }

        XCTAssertEqual(buffer.currentBufferedSeconds, 2)
        XCTAssertTrue(observedSeconds.contains(1))
        XCTAssertTrue(observedSeconds.contains(2))
        // 비압축 60프레임(360*640*4*60 = ~55.3MB) 대비 95% 이상 절감 확인
        XCTAssertLessThan(buffer.bufferedVideoByteCount, 2_000_000)

        let flushed = buffer.flush()
        XCTAssertFalse(flushed.video.isEmpty)
        XCTAssertTrue(PreRecordBuffer.isKeyframe(flushed.video[0]), "Flushed pre-roll must start on an IDR keyframe")
        XCTAssertEqual(buffer.currentBufferedSeconds, 0)
    }

    func testPreRecordBufferDoesNotDeadlockAcrossConcurrentSessionStopAndTabSwitchCycles() throws {
        // 실기기 AppleAVE 하드웨어 인코더 및 탭 왕복(appendVideo <-> clear(invalidateEncoder: true) <-> flush) 동시성 회귀 검증
        let buffer = PreRecordBuffer(duration: 3.0, codec: .hevc, frameRate: 30)
        let writerQ = DispatchQueue(label: "test.writer")
        let sessionQ = DispatchQueue(label: "test.session")
        let group = DispatchGroup()

        for cycle in 0..<8 {
            group.enter()
            writerQ.async {
                defer { group.leave() }
                for frame in 0..<12 {
                    if let pb = try? self.makePixelBuffer(width: 360, height: 640, lumaSeed: UInt8((cycle * 13 + frame) & 0xff)) {
                        let pts = CMTime(value: CMTimeValue(cycle * 30 + frame), timescale: 30)
                        buffer.appendVideo(time: pts, renderedBuffer: pb, orientation: .up)
                    }
                }
            }

            group.enter()
            sessionQ.asyncAfter(deadline: .now() + .milliseconds(5)) {
                defer { group.leave() }
                if cycle.isMultiple(of: 2) {
                    buffer.clear(invalidateEncoder: true)
                } else {
                    _ = buffer.flush()
                }
            }
        }

        let waitResult = group.wait(timeout: .now() + .seconds(10))
        XCTAssertEqual(waitResult, .success, "PreRecordBuffer must never deadlock across tab-switch encoder invalidation and frame encoding")
    }

    @MainActor
    func testRealHardwareCameraTabRoundtripsAndCaptureNeverFreeze() async throws {
        guard AVCaptureDevice.default(for: .video) != nil else {
            throw XCTSkip("Simulator has no physical AVCaptureDevice; runs on connected iPhone hardware.")
        }
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            throw XCTSkip("Camera permission not yet authorized on device.")
        }

        let service = CaptureService()
        defer {
            service.stopSession()
        }

        // 초기 진입 + 5회 탭 전환 왕복(Camera -> Gallery/Settings -> Camera) 스트레스 검증
        for round in 0..<5 {
            service.startSessionRefreshingConfiguration()

            let startDeadline = ContinuousClock.now + .seconds(4)
            while !service.isSessionRunning, ContinuousClock.now < startDeadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertTrue(service.isSessionRunning, "Round \(round): session must start running after returning to Camera tab")

            if service.preRecordBuffer.isEnabled {
                let preRollDeadline = ContinuousClock.now + .seconds(3)
                while service.preRollSeconds < 1, ContinuousClock.now < preRollDeadline {
                    try await Task.sleep(for: .milliseconds(100))
                }
                XCTAssertGreaterThanOrEqual(
                    service.preRollSeconds,
                    1,
                    "Round \(round): AppleAVE hardware PreRecordBuffer must actively encode frames after tab return without deadlocking"
                )
            }

            // 다른 탭(Gallery / Settings)으로 이탈 시뮬레이션
            service.stopSession()
            let stopDeadline = ContinuousClock.now + .seconds(3)
            while service.isSessionRunning, ContinuousClock.now < stopDeadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertFalse(service.isSessionRunning, "Round \(round): session must stop cleanly without writerQueue/sessionQueue deadlock")
        }

        // 5회 왕복 직후 다시 카메라 탭으로 복귀하여 실제 사진 촬영까지 정상 완료되는지 확인
        service.startSessionRefreshingConfiguration()
        let finalDeadline = ContinuousClock.now + .seconds(4)
        while !service.isSessionRunning, ContinuousClock.now < finalDeadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(service.isSessionRunning)
        try await Task.sleep(for: .milliseconds(800))

        let photoExpectation = expectation(description: "Photo capture succeeds after 5 tab roundtrips")
        service.capturePhoto { result in
            if case let .success(photo) = result {
                XCTAssertGreaterThan(photo.fileData.count, 1_000)
            } else {
                XCTFail("Photo capture failed after tab roundtrips: \(result)")
            }
            photoExpectation.fulfill()
        }
        await fulfillment(of: [photoExpectation], timeout: 6.0)
    }

    func testLandscapePreRecordAndLivePassthroughProducesPlayableQuickTimeMOV() async throws {
        let buffer = PreRecordBuffer(duration: 2.0, codec: .h264, frameRate: 15)

        // 처음에는 세로(.up) 프레임 5개를 넣었다가 가로 거치대(.right, 640x360)로 전환한다.
        for index in 0..<5 {
            let portrait = try makePixelBuffer(width: 360, height: 640, lumaSeed: UInt8(index))
            buffer.appendVideo(time: CMTime(value: CMTimeValue(index), timescale: 15), renderedBuffer: portrait, orientation: .up)
        }
        XCTAssertEqual(buffer.currentOrientation, .up)

        // 가로(.right) 프레임 30개(2초)를 넣어 가로 선녹화 버퍼를 구성한다.
        for index in 10..<40 {
            let landscape = try makePixelBuffer(width: 640, height: 360, lumaSeed: UInt8((index * 11) & 0xff))
            buffer.appendVideo(time: CMTime(value: CMTimeValue(index), timescale: 15), renderedBuffer: landscape, orientation: .right)
        }
        XCTAssertEqual(buffer.currentOrientation, .right)
        XCTAssertEqual(buffer.currentBufferedSeconds, 2)

        let flushed = buffer.flush()
        XCTAssertEqual(flushed.orientation, .right)
        XCTAssertEqual(flushed.dimensions.width, 640)
        XCTAssertEqual(flushed.dimensions.height, 360)
        let formatDesc = try XCTUnwrap(flushed.formatDescription)

        let movURL = tempRoot.appendingPathComponent("landscape-preroll.mov")
        let writer = VideoWriter()
        try writer.startWritingPassthrough(
            to: movURL,
            videoFormatDescription: formatDesc,
            includeAudio: false
        )
        writer.appendPreRecordedBuffers(video: flushed.video, audio: [])

        // 선녹화 직후 본 녹화 라이브 프레임 15개(1초)를 동일 인코더로 이어 붙인다.
        for index in 40..<55 {
            let landscape = try makePixelBuffer(width: 640, height: 360, lumaSeed: UInt8((index * 13) & 0xff))
            let pts = CMTime(value: CMTimeValue(index), timescale: 15)
            let encoded = try XCTUnwrap(buffer.encodeLiveFrame(time: pts, renderedBuffer: landscape, orientation: .right))
            writer.appendEncodedVideoBuffer(encoded, waitForReady: true)
        }

        let rawFinishedURL = await writer.finishWriting()
        let finishedURL = try XCTUnwrap(rawFinishedURL)
        let validation = VideoEvidenceMediaValidator().validate(
            url: finishedURL,
            audioObservation: .init(
                microphoneAuthorization: .denied,
                silentRecordingDecision: .allowWhenMicrophoneDenied,
                audioIncluded: false
            )
        )
        guard case let .success(observation) = validation else {
            return XCTFail("Expected valid playable landscape MOV, got \(validation)")
        }
        XCTAssertTrue(observation.playable)
        XCTAssertEqual(observation.videoTrack.width, 640)
        XCTAssertEqual(observation.videoTrack.height, 360)
        XCTAssertNil(observation.audioTrack)
        XCTAssertGreaterThanOrEqual(observation.videoTrack.durationMilliseconds, 2_000)
    }

    // MARK: - 2. Streaming SafeEvidenceZIPExporter

    func testOriginalMediaShareCopyKeepsBytesAndNeverOverwrites() throws {
        let source = tempRoot.appendingPathComponent("original.mov")
        let bytes = Data((0..<4096).map { UInt8($0 & 0xff) })
        try bytes.write(to: source)
        let directory = tempRoot.appendingPathComponent("share", isDirectory: true)

        let copy = try EvidenceExportService.copyOriginalMedia(
            mediaURL: source, destinationDirectory: directory, baseName: "record-1"
        )

        XCTAssertEqual(copy.lastPathComponent, "record-1.mov")
        XCTAssertEqual(try Data(contentsOf: copy), bytes)
        XCTAssertEqual(try Data(contentsOf: source), bytes)
        try Data([1]).write(to: source)
        XCTAssertThrowsError(try EvidenceExportService.copyOriginalMedia(
            mediaURL: source, destinationDirectory: directory, baseName: "record-1"
        ))
        XCTAssertEqual(try Data(contentsOf: copy), bytes)
    }

    func testStreamingZIPExporterHandlesMultiChunkPayloadAndUpgradedDefaultLimits() throws {
        let exporter = SafeEvidenceZIPExporter()
        XCTAssertEqual(exporter.maximumEntries, 32)
        XCTAssertEqual(exporter.maximumEntrySize, 2 * 1024 * 1024 * 1024)
        XCTAssertEqual(exporter.maximumTotalSize, 4 * 1024 * 1024 * 1024 - 1)

        // 64KB 청크 경계를 여러 번 넘도록 210KB 페이로드 생성
        var payload = Data(count: 210 * 1024)
        for idx in 0..<payload.count {
            payload[idx] = UInt8((idx * 31 + 17) & 0xff)
        }
        let sourceURL = tempRoot.appendingPathComponent("multi-chunk.bin")
        try payload.write(to: sourceURL)

        let zipURL = tempRoot.appendingPathComponent("streamed.zip")
        try exporter.write(
            entries: [.init(name: "EvidencePackage/multi-chunk.bin", sourceURL: sourceURL)],
            to: zipURL
        )

        let archive = try Data(contentsOf: zipURL)
        let nameLen = Int(archive[26]) | (Int(archive[27]) << 8)
        let bodyStart = 30 + nameLen
        XCTAssertEqual(archive.subdata(in: bodyStart..<(bodyStart + payload.count)), payload)
    }

    // MARK: - 3. End-to-End Video V2 Export + External ZIP Verifier (Stored & Deflate)

    func testVideoEvidenceV2ExportAndExternalZIPVerifierRoundTripAndSecurityChecks() async throws {
        let movURL = try await writePlayableTestMOV(at: tempRoot.appendingPathComponent("staged.mov"))
        let privateKey = try makeEphemeralKey()
        let finalizer = VideoEvidencePackageFinalizerV2(
            signer: EphemeralSigner(key: privateKey),
            publicKeyProvider: EphemeralPublicKey(key: privateKey)
        )
        let packageRoot = tempRoot.appendingPathComponent("VideoPackages", isDirectory: true)
        let pipeline = VideoEvidenceCapturePipelineV2(
            rootDirectory: packageRoot,
            metadata: .init(appVersion: "2.0.1", appBuild: "201", deviceModel: "iPhone", systemVersion: "iOS 18.0"),
            finalizer: finalizer
        )

        let publishResult = pipeline.publish(.init(
            stagedVideoURL: movURL,
            capturedAtUTC: "2026-08-30T10:00:00.000Z",
            finalizedAtUTC: "2026-08-30T10:00:02.000Z",
            audioObservation: .init(
                microphoneAuthorization: .denied,
                silentRecordingDecision: .allowWhenMicrophoneDenied,
                audioIncluded: false
            ),
            location: .init(lat: 37.5665, lng: 126.9780, horizontalAccuracyMeters: 4.5)
        ))
        guard case let .completed(packageDirectory, _) = publishResult else {
            return XCTFail("Expected V2 video package publication, got \(publishResult)")
        }

        // 1) iOS Stored ZIP 내보내기 및 외부 ZIP 검증기 통과 확인
        let exportZipURL = tempRoot.appendingPathComponent("exported-video-v2.zip")
        let exportOutcome = EvidenceExportService().exportVideoPackage(
            packageDirectory: packageDirectory,
            destination: exportZipURL,
            reportLanguage: .korean
        )
        XCTAssertEqual(exportOutcome, .success(exportZipURL))
        XCTAssertEqual(ExternalEvidenceZIPVerifier().verifyArchive(at: exportZipURL), .valid(.videoV2))

        // 2) Android 호환 DEFLATE(method 8) 압축 ZIP도 외부 ZIP 검증기가 정상 검증하는지 확인
        let deflatedZipURL = tempRoot.appendingPathComponent("android-deflated-video-v2.zip")
        try writeDeflatedZIP(fromPackageDirectory: packageDirectory, to: deflatedZipURL)
        XCTAssertEqual(ExternalEvidenceZIPVerifier().verifyArchive(at: deflatedZipURL), .valid(.videoV2))

        // 3) 변조된 미디어 바이트가 들어간 ZIP은 패키지 무결성 실패로 거부해야 한다
        let tamperedDir = tempRoot.appendingPathComponent("tampered-pkg", isDirectory: true)
        try FileManager.default.copyItem(at: packageDirectory, to: tamperedDir)
        var tamperedMedia = try Data(contentsOf: tamperedDir.appendingPathComponent("original.mov"))
        tamperedMedia[0] ^= 0xff
        try tamperedMedia.write(to: tamperedDir.appendingPathComponent("original.mov"))
        let tamperedZip = tempRoot.appendingPathComponent("tampered.zip")
        try SafeEvidenceZIPExporter().write(
            entries: ["original.mov", "claim.json", "signature.json", "manifest.json"].map {
                .init(name: "EvidencePackage/\($0)", sourceURL: tamperedDir.appendingPathComponent($0))
            },
            to: tamperedZip
        )
        XCTAssertEqual(ExternalEvidenceZIPVerifier().verifyArchive(at: tamperedZip), .invalid(.packageIntegrityFailed))

        // 4) 경로 탐색(`../escape`) 엔트리가 포함된 악성 ZIP 거부 확인
        let traversalZip = tempRoot.appendingPathComponent("traversal.zip")
        try writeRawSingleEntryStoredZIP(entryName: "../escape.txt", payload: Data("evil".utf8), externalAttr: 0, to: traversalZip)
        XCTAssertEqual(ExternalEvidenceZIPVerifier().verifyArchive(at: traversalZip), .invalid(.unsafeEntryPath))

        // 5) 심볼릭 링크 속성(0120777) 엔트리가 포함된 악성 ZIP 거부 확인
        let symlinkZip = tempRoot.appendingPathComponent("symlink.zip")
        try writeRawSingleEntryStoredZIP(
            entryName: "EvidencePackage/claim.json",
            payload: Data("/etc/passwd".utf8),
            externalAttr: UInt32(0o120777) << 16,
            to: symlinkZip
        )
        XCTAssertEqual(ExternalEvidenceZIPVerifier().verifyArchive(at: symlinkZip), .invalid(.symbolicLinkRejected))
    }

    // MARK: - 4. Storage Backup Exclusion, UUID Container Rotation, AutoDelete, Purchase Pending, Locked Import

    @MainActor
    func testStorageBackupExclusionContainerResolutionAutoDeleteAndPendingState() async throws {
        // iCloud 백업 제외 속성 검증
        for dir in [
            FileStorage.recordingsDirectory,
            FileStorage.photoEvidencePackageRoot,
            FileStorage.videoEvidencePackageRoot,
            FileStorage.assistRoot,
            FileStorage.thumbnailsRoot,
            FileStorage.lockedCaptureQuarantineRoot
        ] {
            let values = try dir.resourceValues(forKeys: [.isExcludedFromBackupKey])
            XCTAssertEqual(values.isExcludedFromBackup, true, "\(dir.lastPathComponent) must exclude iCloud backup")
        }

        // 컨테이너 UUID 회전 경로 복원 검증
        let fakeNewRecordingsRoot = tempRoot.appendingPathComponent("NewContainer/Documents/Recordings", isDirectory: true)
        let rotatedLegacyPath = "/var/mobile/Containers/Data/Application/OLD-UUID-1234/Documents/Recordings/2026-08-01/PV_001.mov"
        let resolved = FileStorage.resolveMediaURL(storedPath: rotatedLegacyPath, recordingsRoot: fakeNewRecordingsRoot)
        XCTAssertEqual(resolved.path, fakeNewRecordingsRoot.appendingPathComponent("2026-08-01/PV_001.mov").path)

        // totalStorageUsed 다중 루트 합산 검증
        let rootA = tempRoot.appendingPathComponent("RootA", isDirectory: true)
        let rootB = tempRoot.appendingPathComponent("RootB", isDirectory: true)
        try FileManager.default.createDirectory(at: rootA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rootB, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 1024).write(to: rootA.appendingPathComponent("a.bin"))
        try Data(repeating: 2, count: 2048).write(to: rootB.appendingPathComponent("b.bin"))
        XCTAssertEqual(FileStorage.totalStorageUsed(roots: [rootA, rootB]), 3072)

        // Settings preRecordDuration 기본값(.seconds15) 검증
        let suiteName = "Wave1PreRecordDefault-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        XCTAssertEqual(SettingsViewModel.currentPreRecordDuration(in: defaults), .seconds15)
        defaults.set(0, forKey: "preRecordDuration")
        XCTAssertEqual(SettingsViewModel.currentPreRecordDuration(in: defaults), .off)

        // TipPurchaseStateMachine .pending 탈출 검증
        var machine = TipPurchaseStateMachine()
        _ = machine.beginLoading()
        machine.finishLoading(hasProducts: true)
        _ = machine.beginPurchase()
        machine.markPending()
        XCTAssertEqual(machine.state, .pending)
        machine.markFailed()
        XCTAssertEqual(machine.state, .failed)
        _ = machine.beginPurchase()
        machine.markPending()
        machine.markCancelled()
        XCTAssertEqual(machine.state, .cancelled)
        _ = machine.beginPurchase()
        machine.markPending()
        machine.reset()
        XCTAssertEqual(machine.state, .idle)

        // AutoDeleteService 검증 (오래된 미신고 항목만 삭제, 신고 완료 항목과 미래 시각 항목은 보존)
        let modelConfig = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(
            for: Recording.self,
            EvidenceProject.self,
            EvidenceRecord.self,
            configurations: modelConfig
        )
        let context = ModelContext(container)
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        let expiredPkg = tempRoot.appendingPathComponent("Packages/expired-pkg", isDirectory: true)
        try FileManager.default.createDirectory(at: expiredPkg, withIntermediateDirectories: true)
        try Data("expired".utf8).write(to: expiredPkg.appendingPathComponent("claim.json"))

        let expiredRecord = EvidenceRecord(
            id: "expired",
            capturedAt: now.addingTimeInterval(-40 * 86_400),
            evidenceKindRawValue: EvidenceKind.photoEvidence.rawValue,
            packagePath: expiredPkg.path,
            isReported: false
        )
        let reportedOldRecord = EvidenceRecord(
            id: "reported-old",
            capturedAt: now.addingTimeInterval(-60 * 86_400),
            evidenceKindRawValue: EvidenceKind.photoEvidence.rawValue,
            isReported: true
        )
        let futureSkewRecord = EvidenceRecord(
            id: "future-skew",
            capturedAt: now.addingTimeInterval(3_600),
            evidenceKindRawValue: EvidenceKind.photoEvidence.rawValue,
            isReported: false
        )
        context.insert(expiredRecord)
        context.insert(reportedOldRecord)
        context.insert(futureSkewRecord)
        try context.save()

        let deleted = AutoDeleteService(clock: { now }, defaults: defaults).run(policyDays: 30, in: context)
        XCTAssertEqual(deleted, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: expiredPkg.path))
        let remainingIDs = Set(try context.fetch(FetchDescriptor<EvidenceRecord>()).map(\.id))
        XCTAssertEqual(remainingIDs, ["reported-old", "future-skew"])

        // LockedCaptureImportCoordinator 빈 세션 정리 & 심볼릭 링크 pending-* 격리 & 격리 폴더 용량 정리 검증
        let emptySession = tempRoot.appendingPathComponent("empty-locked-session", isDirectory: true)
        try FileManager.default.createDirectory(at: emptySession, withIntermediateDirectories: true)
        var emptyInvalidated = 0
        let coordinator = LockedCaptureImportCoordinator(
            dependencies: .init(protectedDataAvailable: { true }, verify: { _, _ in true }, persist: { _, _ in }, quarantine: { _, _ in })
        )
        _ = await coordinator.importSessionContent(at: emptySession, invalidateSessionContent: { emptyInvalidated += 1 })
        XCTAssertEqual(emptyInvalidated, 1)

        let symlinkSession = tempRoot.appendingPathComponent("symlink-locked-session", isDirectory: true)
        let outsideTarget = tempRoot.appendingPathComponent("outside-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: symlinkSession, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideTarget, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: symlinkSession.appendingPathComponent("pending-link"),
            withDestinationURL: outsideTarget
        )
        var symlinkQuarantined = 0
        let symlinkCoordinator = LockedCaptureImportCoordinator(
            dependencies: .init(
                protectedDataAvailable: { true },
                verify: { _, _ in true },
                persist: { _, _ in XCTFail("Must not import symlink pending directory") },
                quarantine: { url, _ in
                    symlinkQuarantined += 1
                    try? FileManager.default.removeItem(at: url)
                }
            )
        )
        let symOutcome = await symlinkCoordinator.importSessionContent(at: symlinkSession)
        guard case .quarantined = symOutcome else { return XCTFail("Expected quarantine for symlink pending directory") }
        XCTAssertEqual(symlinkQuarantined, 1)

        let quarantineDir = tempRoot.appendingPathComponent("QuarantineCapTest", isDirectory: true)
        try FileManager.default.createDirectory(at: quarantineDir, withIntermediateDirectories: true)
        for idx in 0..<4 {
            let file = quarantineDir.appendingPathComponent("item-\(idx).bin")
            try Data(repeating: UInt8(idx), count: 1024).write(to: file)
        }
        LockedCaptureEvidenceSealer.pruneQuarantine(in: quarantineDir, maxAge: 86_400, maxTotalBytes: 2048)
        let remainingQuarantine = try FileManager.default.contentsOfDirectory(atPath: quarantineDir.path)
        XCTAssertLessThanOrEqual(remainingQuarantine.count, 2)
    }

    // MARK: - Helpers

    private func makePixelBuffer(width: Int, height: Int, lumaSeed: UInt8) throws -> CVPixelBuffer {
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:]
        ]
        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pb
        )
        guard status == kCVReturnSuccess, let pixelBuffer = pb else {
            throw NSError(domain: "Wave1MediaAndExportTests", code: Int(status))
        }
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        if let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
            memset(base, Int32(lumaSeed), CVPixelBufferGetDataSize(pixelBuffer))
        }
        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
        return pixelBuffer
    }

    private func writePlayableTestMOV(at url: URL) async throws -> URL {
        let writer = VideoWriter()
        try writer.startWriting(to: url, width: 320, height: 240, codec: .h264, includeAudio: false)
        for frame in 0..<15 {
            let pb = try makePixelBuffer(width: 320, height: 240, lumaSeed: UInt8(frame * 10))
            writer.appendVideoBuffer(pb, at: CMTime(value: CMTimeValue(frame), timescale: 15))
            try await Task.sleep(for: .milliseconds(5))
        }
        let rawFinished = await writer.finishWriting()
        return try XCTUnwrap(rawFinished)
    }

    private func makeEphemeralKey() throws -> SecKey {
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecPrivateKeyAttrs as String: [kSecAttrIsPermanent as String: false]
        ]
        return try XCTUnwrap(SecKeyCreateRandomKey(attributes as CFDictionary, nil))
    }

    private func rawDeflate(_ input: Data) throws -> Data {
        if input.isEmpty { return Data() }
        let dstCapacity = max(input.count + 512, 4096)
        let dstBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: dstCapacity)
        defer { dstBuffer.deallocate() }
        let compressedCount = input.withUnsafeBytes { rawSrc -> Int in
            guard let base = rawSrc.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compression_encode_buffer(dstBuffer, dstCapacity, base, input.count, nil, COMPRESSION_ZLIB)
        }
        guard compressedCount > 0 else {
            throw NSError(domain: "Wave1MediaAndExportTests", code: 99)
        }
        return Data(bytes: dstBuffer, count: compressedCount)
    }

    private func writeDeflatedZIP(fromPackageDirectory packageDir: URL, to destination: URL) throws {
        let names = try FileManager.default.contentsOfDirectory(atPath: packageDir.path).sorted()
        var archive = Data()
        var central = Data()
        let attr = UInt32(0o100644) << 16

        for fileName in names {
            let entryName = "EvidencePackage/\(fileName)"
            let raw = try Data(contentsOf: packageDir.appendingPathComponent(fileName))
            let deflated = try rawDeflate(raw)
            let crc = StreamingCRC32.checksum(raw)
            let nameData = Data(entryName.utf8)
            let offset = UInt32(archive.count)

            archive.appendLE(UInt32(0x04034b50))
            archive.appendLE(UInt16(20))
            archive.appendLE(UInt16(0x0800))
            archive.appendLE(UInt16(8)) // method 8: DEFLATE
            archive.appendLE(UInt16(0))
            archive.appendLE(UInt16(0x0021))
            archive.appendLE(crc)
            archive.appendLE(UInt32(deflated.count))
            archive.appendLE(UInt32(raw.count))
            archive.appendLE(UInt16(nameData.count))
            archive.appendLE(UInt16(0))
            archive.append(nameData)
            archive.append(deflated)

            central.appendLE(UInt32(0x02014b50))
            central.appendLE(UInt16(0x0314))
            central.appendLE(UInt16(20))
            central.appendLE(UInt16(0x0800))
            central.appendLE(UInt16(8))
            central.appendLE(UInt16(0))
            central.appendLE(UInt16(0x0021))
            central.appendLE(crc)
            central.appendLE(UInt32(deflated.count))
            central.appendLE(UInt32(raw.count))
            central.appendLE(UInt16(nameData.count))
            central.appendLE(UInt16(0))
            central.appendLE(UInt16(0))
            central.appendLE(UInt16(0))
            central.appendLE(UInt16(0))
            central.appendLE(attr)
            central.appendLE(offset)
            central.append(nameData)
        }

        let cdOffset = UInt32(archive.count)
        let cdSize = UInt32(central.count)
        archive.append(central)
        archive.appendLE(UInt32(0x06054b50))
        archive.appendLE(UInt16(0))
        archive.appendLE(UInt16(0))
        archive.appendLE(UInt16(names.count))
        archive.appendLE(UInt16(names.count))
        archive.appendLE(cdSize)
        archive.appendLE(cdOffset)
        archive.appendLE(UInt16(0))
        try archive.write(to: destination)
    }

    private func writeRawSingleEntryStoredZIP(
        entryName: String,
        payload: Data,
        externalAttr: UInt32,
        to destination: URL
    ) throws {
        let nameData = Data(entryName.utf8)
        let crc = StreamingCRC32.checksum(payload)
        var archive = Data()
        var central = Data()

        archive.appendLE(UInt32(0x04034b50))
        archive.appendLE(UInt16(20))
        archive.appendLE(UInt16(0x0800))
        archive.appendLE(UInt16(0))
        archive.appendLE(UInt16(0))
        archive.appendLE(UInt16(0x0021))
        archive.appendLE(crc)
        archive.appendLE(UInt32(payload.count))
        archive.appendLE(UInt32(payload.count))
        archive.appendLE(UInt16(nameData.count))
        archive.appendLE(UInt16(0))
        archive.append(nameData)
        archive.append(payload)

        central.appendLE(UInt32(0x02014b50))
        central.appendLE(UInt16(0x0314))
        central.appendLE(UInt16(20))
        central.appendLE(UInt16(0x0800))
        central.appendLE(UInt16(0))
        central.appendLE(UInt16(0))
        central.appendLE(UInt16(0x0021))
        central.appendLE(crc)
        central.appendLE(UInt32(payload.count))
        central.appendLE(UInt32(payload.count))
        central.appendLE(UInt16(nameData.count))
        central.appendLE(UInt16(0))
        central.appendLE(UInt16(0))
        central.appendLE(UInt16(0))
        central.appendLE(UInt16(0))
        central.appendLE(externalAttr)
        central.appendLE(UInt32(0))
        central.append(nameData)

        let cdOffset = UInt32(archive.count)
        let cdSize = UInt32(central.count)
        archive.append(central)
        archive.appendLE(UInt32(0x06054b50))
        archive.appendLE(UInt16(0))
        archive.appendLE(UInt16(0))
        archive.appendLE(UInt16(1))
        archive.appendLE(UInt16(1))
        archive.appendLE(cdSize)
        archive.appendLE(cdOffset)
        archive.appendLE(UInt16(0))
        try archive.write(to: destination)
    }
}

private struct EphemeralSigner: PhotoEvidenceSigningV2 {
    let key: SecKey
    func sign(_ data: Data) throws -> Data {
        guard let sig = SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256, data as CFData, nil) else {
            throw NSError(domain: "Wave1MediaAndExportTests", code: 1)
        }
        return sig as Data
    }
}

private struct EphemeralPublicKey: PhotoEvidencePublicKeyProvidingV2 {
    let key: SecKey
    func publicKeyData() throws -> Data {
        guard let pub = SecKeyCopyPublicKey(key),
              let rep = SecKeyCopyExternalRepresentation(pub, nil) else {
            throw NSError(domain: "Wave1MediaAndExportTests", code: 2)
        }
        return rep as Data
    }
}

private extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        var little = value.littleEndian
        Swift.withUnsafeBytes(of: &little) { append(contentsOf: $0) }
    }
}
