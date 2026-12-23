//
//  CaptureSessionRecoveryPolicy.swift
//  Provika
//

import AVFoundation

// 캡처 세션이 끊겼을 때 무엇을 할지, 그리고 CarPlay·블루투스 외부 오디오와 공존할 때
// 오디오 세션을 어떻게 구성할지 AVFoundation 싱글턴에 의존하지 않고 순수하게 판단한다.
enum CaptureSessionRecoveryPolicy {
    enum InterruptionResponse: Equatable {
        /// 오디오 입력만 떼어 내고 영상 캡처는 계속한다.
        case suspendAudioInput
        /// 시스템이 인터럽션을 끝낼 때까지 기다린다. 세션은 스스로 재개된다.
        case waitForSystem
    }

    static let externalAudioOutputs: Set<AVAudioSession.Port> = [
        .carAudio,
        .bluetoothA2DP,
        .bluetoothLE,
        .airPlay,
        .headphones,
        .usbAudio
    ]

    static func response(to reason: AVCaptureSession.InterruptionReason?) -> InterruptionResponse {
        reason == .audioDeviceInUseByAnotherClient ? .suspendAudioInput : .waitForSystem
    }

    /// CarPlay·에어플레이·블루투스 음악과 공존하도록 `.mixWithOthers`, `.allowBluetoothA2DP`, `.allowAirPlay`를 포함한다.
    /// 외부 오디오 출력이 연결된 상태에서 `.defaultToSpeaker`를 넣으면 라우팅이 내장 스피커로 튀면서 음악이 멈추므로 제외한다.
    static func audioSessionOptions(currentOutputs: [AVAudioSession.Port]) -> AVAudioSession.CategoryOptions {
        var options: AVAudioSession.CategoryOptions = [
            .mixWithOthers,
            .allowBluetoothA2DP,
            .allowAirPlay
        ]
        let hasExternalOutput = currentOutputs.contains { externalAudioOutputs.contains($0) }
        if !hasExternalOutput {
            options.insert(.defaultToSpeaker)
        }
        return options
    }

    /// CarPlay(`.carAudio`) 출력 중 `.videoRecording` 모드를 설정하면 헤드유닛이 샘플레이트를 재협상하며 음악을 일시정지하므로 `.default`를 사용한다.
    static func audioSessionMode(currentOutputs: [AVAudioSession.Port]) -> AVAudioSession.Mode {
        currentOutputs.contains(.carAudio) ? .default : .videoRecording
    }

    /// 선녹화가 꺼져 있고 녹화 중도 아닌 단순 카메라 프리뷰에서는 마이크 입력이나 오디오 세션을 활성화하지 않는다.
    static func shouldActivateAudioCapture(
        isRecording: Bool,
        preRecordEnabled: Bool,
        microphoneAuthorization: AVAuthorizationStatus
    ) -> Bool {
        guard microphoneAuthorization == .authorized else { return false }
        return isRecording || preRecordEnabled
    }

    /// 다른 앱의 오디오가 `.mixWithOthers`로 부드럽게 재생 중일 때 불필요한 `setActive(false)`를 호출하면 라우트 변경 노이즈가 생긴다.
    static func shouldDeactivateAudioSessionOnStop(
        didActivateAudioSession: Bool,
        isOtherAudioPlaying: Bool,
        secondaryAudioShouldBeSilencedHint: Bool
    ) -> Bool {
        guard didActivateAudioSession else { return false }
        if isOtherAudioPlaying && !secondaryAudioShouldBeSilencedHint {
            return false
        }
        return true
    }

    // 차량 마이크로 입력이 넘어가면 헤드유닛이 통화 모드로 바뀌므로 기기 내장 마이크로 되돌린다.
    // 유선 마이크 등 사용자가 직접 연결한 입력은 건드리지 않는다.
    static func shouldPreferBuiltInMicrophone(
        currentInputs: [AVAudioSession.Port],
        availableInputs: [AVAudioSession.Port]
    ) -> Bool {
        currentInputs.contains(.carAudio) && availableInputs.contains(.builtInMic)
    }

    // 선호 입력을 지정하면 그 자체로 경로 변경 알림이 다시 오므로, 기기 연결·해제일 때만 재적용한다.
    static func shouldReapplyPreferredInput(after reason: AVAudioSession.RouteChangeReason?) -> Bool {
        reason == .newDeviceAvailable || reason == .oldDeviceUnavailable
    }

    // 같은 오류가 반복될 때 세션 재시작이 무한히 돌지 않도록 간격을 둔다.
    static let minimumRestartInterval: TimeInterval = 2

    static func shouldRestartAfterRuntimeError(lastRestart: Date?, now: Date) -> Bool {
        guard let lastRestart else { return true }
        return now.timeIntervalSince(lastRestart) >= minimumRestartInterval
    }
}
