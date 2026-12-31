import AVFoundation
import Security
import SwiftData
import XCTest
@testable import Provika

@MainActor
final class VideoRecordingRecoveryTests: XCTestCase {
    private var root: URL!
    private var staging: VideoRecordingStaging { VideoRecordingStaging(root: root) }
    private let journal = VideoRecordingJournal(
        captureStartedAtUTC: "2026-12-31T01:02:03.456Z",
        microphoneAuthorization: .authorized,
        location: .init(lat: 37.5665, lng: 126.978, horizontalAccuracyMeters: 4.5),
        appVersion: "2.1.0",
        appBuild: "1",
        deviceModel: "iPhone",
        systemVersion: "iOS 26.0"
    )

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("VideoRecordingRecoveryTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// 파일을 닫지 않고 끊긴 영상도 마지막 조각까지 재생되고, 기록해 둔 시각·위치로 봉인된다.
    func testInterruptedRecordingIsSealedWithObservedValues() async throws {
        let id = UUID()
        try await writeInterruptedVideo(to: staging.mediaURL(id))
        try staging.writeJournal(journal, id: id)

        let container = try makeContainer()
        let store = try makeStore()
        await store.recoverAll(in: container.mainContext)

        XCTAssertEqual(store.items, [])
        let record = try XCTUnwrap(container.mainContext.fetch(FetchDescriptor<EvidenceRecord>()).first)
        XCTAssertEqual(record.id, EvidenceRecordIndexer.videoRecordID(id))
        XCTAssertEqual(record.capturedAt, EvidenceRecordIndexer.parseUTC(journal.captureStartedAtUTC))

        let package = root.appendingPathComponent(id.uuidString.lowercased(), isDirectory: true)
        XCTAssertEqual(VideoEvidencePackageVerifierV2().verify(packageDirectory: package), .valid)
        let claim = try JSONDecoder().decode(
            VideoEvidenceClaimV2.self,
            from: Data(contentsOf: package.appendingPathComponent("claim.json"))
        )
        XCTAssertEqual(claim.capture.deviceTimeUTC, journal.captureStartedAtUTC)
        XCTAssertEqual(claim.location, journal.location)
        XCTAssertGreaterThan(claim.videoTrack.durationMilliseconds, 1_000)
        // 권한은 있었는데 소리가 없는 영상을 권한 거부로 적지 않는다.
        XCTAssertEqual(claim.silentRecordingDecision, .allowWhenMicrophoneUnavailable)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [package.lastPathComponent])
    }

    func testFailedSigningKeepsTheOriginalForRetry() async throws {
        let id = UUID()
        try await writeInterruptedVideo(to: staging.mediaURL(id))
        try staging.writeJournal(journal, id: id)
        let original = try Data(contentsOf: staging.mediaURL(id))

        let container = try makeContainer()
        await makeFailingStore().recoverAll(in: container.mainContext)
        XCTAssertEqual(try Data(contentsOf: staging.mediaURL(id)), original)
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: root.path).filter { !$0.hasPrefix(VideoRecordingStaging.prefix) },
            [],
            "부분 패키지가 남으면 안 된다"
        )

        let store = try makeStore()
        await store.recoverAll(in: container.mainContext)
        XCTAssertEqual(try container.mainContext.fetchCount(FetchDescriptor<EvidenceRecord>()), 1)
    }

    func testOriginalWithoutTimeIsKeptButNeverSealed() async throws {
        let id = UUID()
        try await writeInterruptedVideo(to: staging.mediaURL(id))

        let container = try makeContainer()
        let store = try makeStore()
        await store.recoverAll(in: container.mainContext)
        XCTAssertEqual(store.items.map(\.id), [id])
        XCTAssertNil(store.items.first?.startedAt)
        XCTAssertEqual(try container.mainContext.fetchCount(FetchDescriptor<EvidenceRecord>()), 0)

        store.delete(try XCTUnwrap(store.items.first))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }

    func testPendingScanSkipsActiveAndEmptyFilesAndRestoresAbandonedOriginals() throws {
        let active = UUID(), empty = UUID(), sealed = UUID(), abandoned = UUID()
        ActiveVideoRecordings.insert(active)
        defer { ActiveVideoRecordings.remove(active) }
        try Data([1]).write(to: staging.mediaURL(active))
        try Data().write(to: staging.mediaURL(empty))
        try staging.writeJournal(journal, id: empty)
        try staging.writeJournal(journal, id: sealed)
        try staging.writeJournal(journal, id: abandoned)
        let packageStaging = root.appendingPathComponent(
            ".\(abandoned.uuidString.lowercased()).video-staging-\(UUID().uuidString)", isDirectory: true
        )
        try FileManager.default.createDirectory(at: packageStaging, withIntermediateDirectories: true)
        try Data([7, 7]).write(to: packageStaging.appendingPathComponent("original.mov"))

        XCTAssertEqual(staging.pendingIDs(), [abandoned])
        XCTAssertEqual(try Data(contentsOf: staging.mediaURL(abandoned)), Data([7, 7]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: packageStaging.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: staging.mediaURL(active).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.journalURL(empty).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.journalURL(sealed).path))
    }

    func testCaptureTimeIsTheFirstFrameNotTheButtonPress() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func start(lead: Double) -> Date? {
            VideoCaptureStartClock.firstFrameDate(
                now: now,
                clockNow: CMTime(seconds: 500, preferredTimescale: 1_000),
                firstFrameTime: CMTime(seconds: 500 - lead, preferredTimescale: 1_000),
                maximumLead: 120
            )
        }
        XCTAssertEqual(start(lead: 15.25), now.addingTimeInterval(-15.25))
        XCTAssertNil(start(lead: -1))
        XCTAssertNil(start(lead: 500))
    }

    func testSilentReasonSeparatesDeniedFromUnavailable() {
        func decision(_ microphone: VideoMicrophoneAuthorization, _ audio: Bool) -> VideoSilentRecordingDecision {
            VideoAudioPermissionPolicy.observation(microphone: microphone, audioIncluded: audio).silentRecordingDecision
        }
        XCTAssertEqual(decision(.authorized, true), .disallow)
        XCTAssertEqual(decision(.authorized, false), .allowWhenMicrophoneUnavailable)
        XCTAssertEqual(decision(.denied, false), .allowWhenMicrophoneDenied)
    }

    // MARK: - 도우미

    private func makeContainer() throws -> ModelContainer {
        try ModelContainer(
            for: Recording.self, EvidenceProject.self, EvidenceRecord.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
    }

    private func makeStore() throws -> PendingVideoRecoveryStore {
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecPrivateKeyAttrs as String: [kSecAttrIsPermanent as String: false]
        ]
        let signer = RecoverySigner(key: try XCTUnwrap(SecKeyCreateRandomKey(attributes as CFDictionary, nil)))
        return makeStore(signer: signer, publicKey: signer)
    }

    private func makeFailingStore() -> PendingVideoRecoveryStore {
        makeStore(signer: FailingSigner(), publicKey: FailingSigner())
    }

    private func makeStore(
        signer: any PhotoEvidenceSigningV2,
        publicKey: any PhotoEvidencePublicKeyProvidingV2
    ) -> PendingVideoRecoveryStore {
        let root = root!
        return PendingVideoRecoveryStore(root: { root }, makeSealer: {
            VideoRecordingSealer(
                staging: $0,
                finalizer: VideoEvidencePackageFinalizerV2(signer: signer, publicKeyProvider: publicKey)
            )
        })
    }

    /// 녹화 도중의 파일을 그대로 복사해, 앱이 강제 종료된 순간의 디스크 상태를 만든다.
    private func writeInterruptedVideo(to destination: URL) async throws {
        let live = FileManager.default.temporaryDirectory.appendingPathComponent("live-\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: live) }
        let writer = VideoWriter()
        try writer.startWriting(to: live, width: 320, height: 240, codec: .h264, includeAudio: false)
        for frame in 0..<180 {
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, 320, 240, kCVPixelFormatType_32BGRA, nil, &buffer)
            writer.appendVideoBuffer(try XCTUnwrap(buffer), at: CMTime(value: CMTimeValue(frame), timescale: 15))
            try await Task.sleep(for: .milliseconds(3))
        }
        try await Task.sleep(for: .milliseconds(500))
        try FileManager.default.copyItem(at: live, to: destination)
        _ = await writer.finishWriting()
    }
}

private struct RecoverySigner: PhotoEvidenceSigningV2, PhotoEvidencePublicKeyProvidingV2 {
    let key: SecKey

    func sign(_ data: Data) throws -> Data {
        guard let signature = SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256, data as CFData, nil) else {
            throw CocoaError(.featureUnsupported)
        }
        return signature as Data
    }

    func publicKeyData() throws -> Data {
        guard let publicKey = SecKeyCopyPublicKey(key),
              let data = SecKeyCopyExternalRepresentation(publicKey, nil) else { throw CocoaError(.featureUnsupported) }
        return data as Data
    }
}

private struct FailingSigner: PhotoEvidenceSigningV2, PhotoEvidencePublicKeyProvidingV2 {
    func sign(_ data: Data) throws -> Data { throw CocoaError(.featureUnsupported) }
    func publicKeyData() throws -> Data { throw CocoaError(.featureUnsupported) }
}
