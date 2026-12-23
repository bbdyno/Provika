import AVFoundation
import XCTest
@testable import Provika

final class CaptureSessionRecoveryPolicyTests: XCTestCase {
    func testAudioDeviceConflictSuspendsOnlyAudioInput() {
        XCTAssertEqual(
            CaptureSessionRecoveryPolicy.response(to: .audioDeviceInUseByAnotherClient),
            .suspendAudioInput
        )
    }

    func testOtherInterruptionsWaitForSystem() {
        let reasons: [AVCaptureSession.InterruptionReason?] = [
            .videoDeviceNotAvailableInBackground,
            .videoDeviceInUseByAnotherClient,
            .videoDeviceNotAvailableWithMultipleForegroundApps,
            .videoDeviceNotAvailableDueToSystemPressure,
            nil
        ]
        for reason in reasons {
            XCTAssertEqual(CaptureSessionRecoveryPolicy.response(to: reason), .waitForSystem)
        }
    }

    func testCarPlayAudioSessionOmitsDefaultToSpeakerAndUsesDefaultMode() {
        let options = CaptureSessionRecoveryPolicy.audioSessionOptions(currentOutputs: [.carAudio])
        XCTAssertTrue(options.contains(.mixWithOthers))
        XCTAssertTrue(options.contains(.allowBluetoothA2DP))
        XCTAssertTrue(options.contains(.allowAirPlay))
        XCTAssertFalse(options.contains(.defaultToSpeaker))
        XCTAssertEqual(CaptureSessionRecoveryPolicy.audioSessionMode(currentOutputs: [.carAudio]), .default)
    }

    func testExternalOutputsOmitDefaultToSpeakerWhileBuiltInIncludesIt() {
        for port: AVAudioSession.Port in [.bluetoothA2DP, .bluetoothLE, .airPlay, .headphones, .usbAudio] {
            let options = CaptureSessionRecoveryPolicy.audioSessionOptions(currentOutputs: [port])
            XCTAssertFalse(options.contains(.defaultToSpeaker), "External port \(port.rawValue) must not force speaker")
            XCTAssertTrue(options.contains(.allowAirPlay))
        }

        let builtInOptions = CaptureSessionRecoveryPolicy.audioSessionOptions(currentOutputs: [.builtInReceiver])
        XCTAssertTrue(builtInOptions.contains(.defaultToSpeaker))
        XCTAssertEqual(CaptureSessionRecoveryPolicy.audioSessionMode(currentOutputs: [.builtInSpeaker]), .videoRecording)
    }

    func testLazyAudioCaptureOnlyActivatesWhenAuthorizedAndNeeded() {
        // 선녹화 꺼짐 + 미녹화(단순 카메라 프리뷰) 상태에서는 권한이 있어도 마이크/오디오 세션을 열지 않는다.
        XCTAssertFalse(
            CaptureSessionRecoveryPolicy.shouldActivateAudioCapture(
                isRecording: false,
                preRecordEnabled: false,
                microphoneAuthorization: .authorized
            )
        )
        XCTAssertTrue(
            CaptureSessionRecoveryPolicy.shouldActivateAudioCapture(
                isRecording: false,
                preRecordEnabled: true,
                microphoneAuthorization: .authorized
            )
        )
        XCTAssertTrue(
            CaptureSessionRecoveryPolicy.shouldActivateAudioCapture(
                isRecording: true,
                preRecordEnabled: false,
                microphoneAuthorization: .authorized
            )
        )
        XCTAssertFalse(
            CaptureSessionRecoveryPolicy.shouldActivateAudioCapture(
                isRecording: true,
                preRecordEnabled: true,
                microphoneAuthorization: .denied
            )
        )
    }

    func testAudioDeactivationAvoidsRouteChurnWhenOtherAudioIsPlayingSmoothly() {
        XCTAssertFalse(
            CaptureSessionRecoveryPolicy.shouldDeactivateAudioSessionOnStop(
                didActivateAudioSession: false,
                isOtherAudioPlaying: false,
                secondaryAudioShouldBeSilencedHint: false
            )
        )
        XCTAssertFalse(
            CaptureSessionRecoveryPolicy.shouldDeactivateAudioSessionOnStop(
                didActivateAudioSession: true,
                isOtherAudioPlaying: true,
                secondaryAudioShouldBeSilencedHint: false
            )
        )
        XCTAssertTrue(
            CaptureSessionRecoveryPolicy.shouldDeactivateAudioSessionOnStop(
                didActivateAudioSession: true,
                isOtherAudioPlaying: false,
                secondaryAudioShouldBeSilencedHint: false
            )
        )
        XCTAssertTrue(
            CaptureSessionRecoveryPolicy.shouldDeactivateAudioSessionOnStop(
                didActivateAudioSession: true,
                isOtherAudioPlaying: true,
                secondaryAudioShouldBeSilencedHint: true
            )
        )
    }

    func testCarMicrophoneIsReplacedByBuiltInMicrophone() {
        XCTAssertTrue(
            CaptureSessionRecoveryPolicy.shouldPreferBuiltInMicrophone(
                currentInputs: [.carAudio],
                availableInputs: [.carAudio, .builtInMic]
            )
        )
    }

    func testUserAttachedMicrophoneIsLeftAlone() {
        XCTAssertFalse(
            CaptureSessionRecoveryPolicy.shouldPreferBuiltInMicrophone(
                currentInputs: [.headsetMic],
                availableInputs: [.headsetMic, .builtInMic]
            )
        )
        XCTAssertFalse(
            CaptureSessionRecoveryPolicy.shouldPreferBuiltInMicrophone(
                currentInputs: [.carAudio],
                availableInputs: [.carAudio]
            )
        )
    }

    func testPreferredInputIsReappliedOnlyWhenDevicesChange() {
        XCTAssertTrue(CaptureSessionRecoveryPolicy.shouldReapplyPreferredInput(after: .newDeviceAvailable))
        XCTAssertTrue(CaptureSessionRecoveryPolicy.shouldReapplyPreferredInput(after: .oldDeviceUnavailable))
        XCTAssertFalse(CaptureSessionRecoveryPolicy.shouldReapplyPreferredInput(after: .override))
        XCTAssertFalse(CaptureSessionRecoveryPolicy.shouldReapplyPreferredInput(after: .routeConfigurationChange))
        XCTAssertFalse(CaptureSessionRecoveryPolicy.shouldReapplyPreferredInput(after: nil))
    }

    func testRuntimeErrorRestartIsRateLimited() {
        let now = Date()
        XCTAssertTrue(CaptureSessionRecoveryPolicy.shouldRestartAfterRuntimeError(lastRestart: nil, now: now))
        XCTAssertFalse(
            CaptureSessionRecoveryPolicy.shouldRestartAfterRuntimeError(
                lastRestart: now.addingTimeInterval(-0.5),
                now: now
            )
        )
        XCTAssertTrue(
            CaptureSessionRecoveryPolicy.shouldRestartAfterRuntimeError(
                lastRestart: now.addingTimeInterval(-3),
                now: now
            )
        )
    }
}
