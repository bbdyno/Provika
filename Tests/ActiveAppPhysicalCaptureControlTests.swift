import XCTest
@testable import Provika

@MainActor
final class ActiveAppPhysicalCaptureControlTests: XCTestCase {
    func testOrphanEndedOnLaunchDoesNotMisfire() {
        var photos = 0
        var starts = 0
        let photoControl = make(behavior: .photo, photo: { photos += 1 })
        photoControl.receive(.ended)
        XCTAssertEqual(photos, 0)

        let videoControl = make(behavior: .videoToggle, start: { starts += 1 })
        videoControl.receive(.ended)
        XCTAssertEqual(starts, 0)
    }

    func testPrimaryEndedCapturesOnePhoto() {
        var photos = 0
        let control = make(behavior: .photo, photo: { photos += 1 })
        control.receive(.began)
        control.receive(.ended)
        XCTAssertEqual(photos, 1)
    }

    func testPrimaryEndedStartsAndStopsVideo() {
        var starts = 0, stops = 0
        let control = make(start: { starts += 1 }, stop: { stops += 1 })
        control.receive(.began)
        control.receive(.ended)
        control.receive(.began)
        control.receive(.ended)
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(stops, 1)
    }

    func testBeganAndCancelledDoNotCapture() {
        var photos = 0
        let control = make(behavior: .photo, photo: { photos += 1 })
        control.receive(.began)
        control.receive(.cancelled)
        control.receive(.ended)
        XCTAssertEqual(photos, 0)
    }

    func testRapidAndDuplicateEndedAreSerialized() {
        var photos = 0
        let control = make(behavior: .photo, photo: { photos += 1 })
        control.receive(.began)
        control.receive(.ended)
        control.receive(.ended)
        XCTAssertEqual(photos, 1)
    }

    func testBusyStatesDoNotDuplicateMedia() {
        var photos = 0
        let control = ActiveAppPhysicalCaptureControl(
            primaryBehavior: .photo,
            isBusy: { true },
            capturePhoto: { photos += 1 }, startVideo: {}, stopVideo: {}
        )
        control.receive(.began)
        control.receive(.ended)
        XCTAssertEqual(photos, 0)
    }

    func testPhotoAllowedDuringActiveVideoRecording() {
        var starts = 0, stops = 0, photos = 0
        let control = make(
            behavior: .videoToggle,
            photo: { photos += 1 },
            start: { starts += 1 },
            stop: { stops += 1 }
        )
        control.performOnScreenVideoToggle()
        XCTAssertEqual(starts, 1)
        XCTAssertTrue(control.videoCommandActive)

        // 영상 녹화 중 사진 촬영(화면 버튼 및 물리 버튼)이 모두 동작하고 녹화 상태를 깨뜨리지 않아야 한다.
        control.performOnScreenPhoto()
        XCTAssertEqual(photos, 1)
        XCTAssertTrue(control.videoCommandActive)

        control.setPrimaryBehavior(.photo)
        control.receive(.began)
        control.receive(.ended)
        XCTAssertEqual(photos, 2)
        XCTAssertTrue(control.videoCommandActive)

        control.setPrimaryBehavior(.videoToggle)
        control.performOnScreenVideoToggle()
        XCTAssertEqual(stops, 1)
        XCTAssertFalse(control.videoCommandActive)
    }

    func testSyncRecordingStateRecoversOutOfSyncState() {
        var starts = 0, stops = 0
        let control = make(start: { starts += 1 }, stop: { stops += 1 })
        control.performOnScreenVideoToggle()
        XCTAssertTrue(control.videoCommandActive)

        // 외부 원인(탭 전환·라이터 오류 등)으로 녹화가 종료된 상태를 동기화하면 다음 토글이 정지가 아닌 새 시작을 수행한다.
        control.syncRecordingState(false)
        XCTAssertFalse(control.videoCommandActive)
        XCTAssertEqual(control.commandCoordinator.state, .idle)

        control.performOnScreenVideoToggle()
        XCTAssertEqual(starts, 2)
        XCTAssertEqual(stops, 0)
    }

    func testDiagnosticsBoundedToConfiguredLimit() {
        let coordinator = CaptureCommandCoordinator(
            capabilities: .init(physicalPrimaryAvailable: { true }),
            diagnosticsLimit: 10
        )
        for _ in 0..<25 {
            _ = coordinator.submit(.ended, from: .onScreen)
        }
        XCTAssertEqual(coordinator.diagnostics.count, 10)
    }

    func testPendingLaunchActionUniqueTicketAndExpiration() {
        let launch = PendingLaunchAction()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let first = launch.submit(.startVideo, now: now)
        let second = launch.submit(.startVideo, now: now.addingTimeInterval(1))
        XCTAssertNotEqual(first.id, second.id)
        XCTAssertNotEqual(first, second)

        // 15초 이내에는 정상 소비된다.
        XCTAssertEqual(launch.consumeValidRequest(now: now.addingTimeInterval(10)), .startVideo)
        XCTAssertNil(launch.ticket)

        // 15초가 지난 오래된 요청은 만료되어 무시된다.
        _ = launch.submit(.startVideo, now: now)
        XCTAssertNil(launch.consumeValidRequest(now: now.addingTimeInterval(120)))
        XCTAssertNil(launch.ticket)
    }

    func testBackgroundAndInterruption() {
        var stops = 0
        let control = make(start: {}, stop: { stops += 1 })
        control.receive(.began)
        control.receive(.ended)
        control.applicationDidEnterBackground()
        control.captureSessionWasInterrupted()
        control.captureSessionInterruptionEnded()
        XCTAssertEqual(stops, 1)
    }

    func testUnsupportedDevicePreservesOnScreenCapture() {
        var photos = 0
        let control = ActiveAppPhysicalCaptureControl(
            primaryBehavior: .photo,
            physicalPrimaryAvailable: { false },
            capturePhoto: { photos += 1 }, startVideo: {}, stopVideo: {}
        )
        control.receive(.began)
        control.receive(.ended)
        control.performOnScreenPhoto()
        XCTAssertEqual(photos, 1)
    }

    func testSourceDoesNotAffectValidity() {
        var physical = 0, onScreen = 0
        let physicalControl = make(behavior: .photo, photo: { physical += 1 })
        let screenControl = make(behavior: .photo, photo: { onScreen += 1 })
        physicalControl.receive(.began)
        physicalControl.receive(.ended)
        screenControl.performOnScreenPhoto()
        XCTAssertEqual(physical, onScreen)
    }

    private func make(
        behavior: ActiveAppPhysicalCaptureControl.PrimaryBehavior = .videoToggle,
        photo: @escaping () -> Void = {},
        start: @escaping () -> Void = {},
        stop: @escaping () -> Void = {}
    ) -> ActiveAppPhysicalCaptureControl {
        ActiveAppPhysicalCaptureControl(
            primaryBehavior: behavior,
            capturePhoto: photo,
            startVideo: start,
            stopVideo: stop
        )
    }
}
