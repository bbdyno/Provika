import XCTest
@testable import Provika

@MainActor
final class RemoteCaptureControlTests: XCTestCase {
    private let idle = RemoteCaptureSnapshot(available: true, recording: false, startedAt: nil)
    private let recording = RemoteCaptureSnapshot(available: true, recording: true, startedAt: Date(timeIntervalSince1970: 1_800_000_000))

    func testStartIsRejectedWithoutAnOpenCamera() async {
        var calls = 0
        let control = makeControl(start: { _ in calls += 1; return true })
        let outcome = await control.perform(.start, from: .pairedWatch)
        XCTAssertEqual(outcome, .unavailable)
        XCTAssertEqual(calls, 0)
    }

    func testStartReportsSuccessOnlyAfterRecordingIsConfirmed() async {
        let control = RemoteCaptureControl(confirmationTimeout: .seconds(2))
        var sources: [CaptureCommandSource] = []
        control.attach(.init(
            start: { [recording] source in
                sources.append(source)
                Task { @MainActor in control.update(recording) }
                return true
            },
            stop: { _ in XCTFail("stop must not run"); return false }
        ))
        control.update(idle)

        let outcome = await control.perform(.start, from: .pairedWatch)
        XCTAssertEqual(outcome, .started)
        XCTAssertEqual(sources, [.pairedWatch])
        XCTAssertEqual(control.snapshot, recording)
    }

    func testAcceptedStartThatNeverRecordsIsReportedAsFailed() async {
        let control = makeControl(start: { _ in true })
        control.update(idle)
        let outcome = await control.perform(.start, from: .pairedWatch)
        XCTAssertEqual(outcome, .failed)
    }

    func testRejectedStartIsReportedAsBusy() async {
        let control = makeControl(start: { _ in false })
        control.update(idle)
        let outcome = await control.perform(.start, from: .pairedWatch)
        XCTAssertEqual(outcome, .busy)
    }

    func testStartAndStopAreIdempotentInsteadOfToggling() async {
        var starts = 0
        var stops = 0
        let control = makeControl(start: { _ in starts += 1; return true }, stop: { _ in stops += 1; return true })

        control.update(recording)
        let startWhileRecording = await control.perform(.start, from: .pairedWatch)
        XCTAssertEqual(startWhileRecording, .alreadyRecording)

        control.update(idle)
        let stopWhileIdle = await control.perform(.stop, from: .activeAppIntent)
        XCTAssertEqual(stopWhileIdle, .notRecording)

        control.update(.unavailable)
        let stopWithoutCamera = await control.perform(.stop, from: .activeAppIntent)
        XCTAssertEqual(stopWithoutCamera, .notRecording)

        XCTAssertEqual(starts, 0)
        XCTAssertEqual(stops, 0)
    }

    func testStopReportsSuccessAfterRecordingEnds() async {
        let control = RemoteCaptureControl(confirmationTimeout: .seconds(2))
        control.attach(.init(
            start: { _ in XCTFail("start must not run"); return false },
            stop: { [idle] _ in
                Task { @MainActor in control.update(idle) }
                return true
            }
        ))
        control.update(recording)

        let outcome = await control.perform(.stop, from: .activeAppIntent)
        XCTAssertEqual(outcome, .stopped)
    }

    func testStatusHasNoOutcomeAndChangesAreAnnouncedOnce() async {
        let control = makeControl()
        var announced: [RemoteCaptureSnapshot] = []
        control.onSnapshotChange = { announced.append($0) }

        control.update(idle)
        control.update(idle)
        control.update(recording)

        let status = await control.perform(.status, from: .pairedWatch)
        XCTAssertNil(status)
        XCTAssertEqual(announced, [idle, recording])
    }

    func testMessagesRoundTripThroughPropertyListTypes() throws {
        XCTAssertEqual(RemoteCaptureMessage.command(from: RemoteCaptureMessage.encode(.stop)), .stop)
        XCTAssertNil(RemoteCaptureMessage.command(from: ["command": "toggle"]))

        let message = RemoteCaptureMessage.encode(recording, outcome: .started)
        XCTAssertTrue(PropertyListSerialization.propertyList(message, isValidFor: .binary))
        XCTAssertEqual(RemoteCaptureMessage.snapshot(from: message), recording)
        XCTAssertEqual(RemoteCaptureMessage.outcome(from: message), .started)

        let idleMessage = RemoteCaptureMessage.encode(idle)
        XCTAssertNil(idleMessage[RemoteCaptureMessage.startedAtKey])
        XCTAssertNil(RemoteCaptureMessage.outcome(from: idleMessage))
        XCTAssertNil(RemoteCaptureMessage.snapshot(from: ["recording": true]))
    }

    func testSaveStateTravelsWithTheSnapshotAndOldPeersIgnoreIt() {
        let control = makeControl()
        control.update(idle)
        control.updateSaveState(.saving)
        XCTAssertTrue(control.snapshot.available)

        let message = RemoteCaptureMessage.encode(control.snapshot)
        XCTAssertEqual(RemoteCaptureMessage.snapshot(from: message)?.saveState, .saving)
        XCTAssertNil(RemoteCaptureMessage.encode(idle)[RemoteCaptureMessage.saveStateKey])
        XCTAssertEqual(
            RemoteCaptureMessage.snapshot(from: ["available": true, "recording": false, "saveState": "later"])?.saveState,
            RemoteCaptureSaveState.none
        )
    }

    func testWatchConfirmsSavingSeparatelyFromStopping() {
        var saving = idle; saving.saveState = .saving
        var saved = idle; saved.saveState = .saved
        var failed = idle; failed.saveState = .failed
        XCTAssertEqual(RemoteCaptureFeedback.resolve(previous: recording, next: saving, outcome: .stopped), .stopped)
        XCTAssertEqual(RemoteCaptureFeedback.resolve(previous: saving, next: saved, outcome: nil), .saved)
        XCTAssertEqual(RemoteCaptureFeedback.resolve(previous: saving, next: failed, outcome: nil), .failed)
        XCTAssertEqual(RemoteCaptureFeedback.resolve(previous: saved, next: idle, outcome: nil), .none)
        XCTAssertEqual(RemoteCaptureFeedback.resolve(previous: nil, next: saved, outcome: nil), .none)
    }

    func testRecordingActivityFollowsSealState() {
        XCTAssertNil(RecordingActivityController.phase(for: .idle))
        XCTAssertEqual(RecordingActivityController.phase(for: .sealing), .saving)
        XCTAssertEqual(RecordingActivityController.phase(for: .saved), .saved)
        XCTAssertEqual(RecordingActivityController.phase(for: .failed(.originalKept)), .failed)
    }

    func testWatchFeedbackFollowsConfirmedStateNotTheButtonPress() {
        // 연결 직후 처음 받은 상태에는 울리지 않는다.
        XCTAssertEqual(RemoteCaptureFeedback.resolve(previous: nil, next: recording, outcome: nil), .none)
        XCTAssertEqual(RemoteCaptureFeedback.resolve(previous: idle, next: recording, outcome: nil), .started)
        XCTAssertEqual(RemoteCaptureFeedback.resolve(previous: recording, next: idle, outcome: .stopped), .stopped)
        // 상태 알림이 응답보다 먼저 와서 이미 반영됐으면 응답으로 다시 울리지 않는다.
        XCTAssertEqual(RemoteCaptureFeedback.resolve(previous: recording, next: recording, outcome: .started), .none)
        // 워치 화면이 낡았던 경우에도 누른 결과는 확인해 준다.
        XCTAssertEqual(RemoteCaptureFeedback.resolve(previous: recording, next: recording, outcome: .alreadyRecording), .started)
        XCTAssertEqual(RemoteCaptureFeedback.resolve(previous: idle, next: idle, outcome: .notRecording), .stopped)
        for outcome: RemoteCaptureOutcome in [.unavailable, .busy, .failed] {
            XCTAssertEqual(RemoteCaptureFeedback.resolve(previous: idle, next: idle, outcome: outcome), .failed)
        }
    }

    func testPhysicalControlRemoteCommandsDoNotToggle() {
        var starts = 0
        var stops = 0
        let control = ActiveAppPhysicalCaptureControl(
            capturePhoto: {},
            startVideo: { starts += 1 },
            stopVideo: { stops += 1 }
        )

        XCTAssertTrue(control.performRemoteVideoStart(from: .pairedWatch))
        XCTAssertTrue(control.performRemoteVideoStart(from: .pairedWatch))
        XCTAssertEqual(starts, 1)

        XCTAssertTrue(control.performRemoteVideoStop(from: .activeAppIntent))
        XCTAssertTrue(control.performRemoteVideoStop(from: .activeAppIntent))
        XCTAssertEqual(stops, 1)
    }

    private func makeControl(
        start: @escaping (CaptureCommandSource) -> Bool = { _ in true },
        stop: @escaping (CaptureCommandSource) -> Bool = { _ in true }
    ) -> RemoteCaptureControl {
        let control = RemoteCaptureControl(confirmationTimeout: .milliseconds(50))
        control.attach(.init(start: start, stop: stop))
        return control
    }
}
