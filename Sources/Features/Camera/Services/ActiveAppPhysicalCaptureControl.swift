import AVFoundation
import AVKit
import UIKit

/// Testable adapter from active-app hardware capture events to the same serialized
/// command path used by on-screen controls. Capture origin is never evidence data.
@MainActor
final class ActiveAppPhysicalCaptureControl {
    enum EventPhase: String { case began, ended, cancelled }
    enum PrimaryBehavior { case photo, videoToggle }

    private static let registry = NSMapTable<AVCaptureSession, ActiveAppPhysicalCaptureControl>(
        keyOptions: .weakMemory,
        valueOptions: .weakMemory
    )

    let commandCoordinator: CaptureCommandCoordinator
    private let physicalPrimaryAvailable: @Sendable () -> Bool
    private let capturePhoto: () -> Void
    private let startVideo: () -> Void
    private let stopVideo: () -> Void
    private let isBusy: () -> Bool
    private let isRecordingConfirmed: () -> Bool
    private(set) var primaryBehavior: PrimaryBehavior
    private(set) var videoCommandActive = false
    // 앱 실행 직후 이전 버튼에서 떨어지는 고아(orphan) `.ended` 이벤트가 오발사되지 않도록 `false`로 시작한다.
    private var primaryEndedArmed = false

    init(
        primaryBehavior: PrimaryBehavior = .videoToggle,
        physicalPrimaryAvailable: @escaping @Sendable () -> Bool = { true },
        isBusy: @escaping () -> Bool = { false },
        isRecordingConfirmed: @escaping () -> Bool = { false },
        capturePhoto: @escaping () -> Void,
        startVideo: @escaping () -> Void,
        stopVideo: @escaping () -> Void,
        diagnosticsLimit: Int = 128
    ) {
        self.primaryBehavior = primaryBehavior
        self.physicalPrimaryAvailable = physicalPrimaryAvailable
        self.isBusy = isBusy
        self.isRecordingConfirmed = isRecordingConfirmed
        self.capturePhoto = capturePhoto
        self.startVideo = startVideo
        self.stopVideo = stopVideo
        commandCoordinator = CaptureCommandCoordinator(
            capabilities: .init(physicalPrimaryAvailable: physicalPrimaryAvailable),
            diagnosticsLimit: diagnosticsLimit
        )
    }

    func setPrimaryBehavior(_ behavior: PrimaryBehavior) {
        primaryBehavior = behavior
    }

    func receive(_ phase: EventPhase, primary: Bool = true) {
        guard primary else { return }
        switch phase {
        case .began:
            primaryEndedArmed = true
            return
        case .cancelled:
            primaryEndedArmed = false
            return
        case .ended:
            guard primaryEndedArmed else { return }
            primaryEndedArmed = false
        }
        switch primaryBehavior {
        case .photo:
            performPhoto(from: .physicalPrimary)
        case .videoToggle:
            performVideoToggle(from: .physicalPrimary)
        }
    }

    func performOnScreenPhoto() { performPhoto(from: .onScreen) }
    func performOnScreenVideoToggle() { performVideoToggle(from: .onScreen) }

    // 화면 밖 리모컨(Siri·워치)은 토글 대신 원하는 상태를 보낸다. 이미 그 상태면 아무것도 하지 않는다.
    func performRemoteVideoStart(from source: CaptureCommandSource) -> Bool {
        if !videoCommandActive { performVideoToggle(from: source) }
        return videoCommandActive
    }

    func performRemoteVideoStop(from source: CaptureCommandSource) -> Bool {
        if videoCommandActive { performVideoToggle(from: source) }
        return !videoCommandActive
    }

    func performRemotePhoto(from source: CaptureCommandSource) -> Bool {
        guard !isBusy() else { return false }
        performPhoto(from: source)
        return true
    }

    /// 탭 전환·백그라운드 진입·라이터 오류 등으로 실제 녹화 상태와 `videoCommandActive`가 어긋났을 때 즉시 동기화한다.
    func syncRecordingState(_ isRecording: Bool) {
        if isRecording && !videoCommandActive {
            videoCommandActive = true
            if commandCoordinator.state == .idle || commandCoordinator.state == .failed {
                _ = commandCoordinator.submit(.start, from: .onScreen)
                _ = commandCoordinator.submit(.preparationFinished(success: true), from: .onScreen)
            }
        } else if !isRecording && videoCommandActive {
            videoCommandActive = false
            switch commandCoordinator.state {
            case .preparing:
                _ = commandCoordinator.submit(.preparationFinished(success: true), from: .onScreen)
                _ = commandCoordinator.submit(.stop, from: .onScreen)
                finishStopLifecycle(from: .onScreen)
            case .capturing, .interrupted:
                _ = commandCoordinator.submit(.stop, from: .onScreen)
                finishStopLifecycle(from: .onScreen)
            case .stopping:
                finishStopLifecycle(from: .onScreen)
            case .finalizing:
                _ = commandCoordinator.submit(.finalizationFinished(success: true), from: .onScreen)
                _ = commandCoordinator.submit(.persistenceFinished(success: true), from: .onScreen)
            case .persisting:
                _ = commandCoordinator.submit(.persistenceFinished(success: true), from: .onScreen)
            case .idle, .failed, .terminated:
                break
            }
        }
    }

    func applicationDidEnterBackground() {
        primaryEndedArmed = false
        _ = commandCoordinator.submit(.appBackgrounded, from: .onScreen)
        if videoCommandActive {
            stopVideo()
            videoCommandActive = false
            finishStopLifecycle(from: .onScreen)
        }
    }

    func captureSessionWasInterrupted() {
        primaryEndedArmed = false
        _ = commandCoordinator.submit(.interruptionBegan, from: .onScreen)
        if videoCommandActive {
            stopVideo()
            videoCommandActive = false
            finishStopLifecycle(from: .onScreen)
        }
    }

    func captureSessionInterruptionEnded() {
        _ = commandCoordinator.submit(.interruptionEnded, from: .onScreen)
    }

    func makeInteraction() -> AVCaptureEventInteraction {
        if #available(iOS 26.0, *) {
            // 기본음은 녹화 시작과 정지를 구분하지 않는다. 직접 고른 소리를 낸다.
            AVCaptureEventInteraction.defaultCaptureSoundDisabled = true
        }
        return AVCaptureEventInteraction(primary: { [weak self] event in
            let phase: EventPhase? = switch event.phase {
            case .began: .began
            case .ended: .ended
            case .cancelled: .cancelled
            @unknown default: nil
            }
            guard let phase else { return }
            Task { @MainActor in
                guard let self else { return }
                let wasActive = self.videoCommandActive
                self.receive(phase, primary: true)
                if #available(iOS 26.0, *), event.shouldPlaySound, phase == .ended {
                    await self.playAirPodsConfirmation(for: event, wasActive: wasActive)
                }
            }
        }, secondary: { _ in
            // Secondary is deliberately left to system behavior for this release.
        })
    }

    /// 에어팟 기둥을 눌렀을 때만 그 에어팟으로 소리를 낸다. 아이폰 스피커로는 나가지 않는다.
    /// 녹화 상태가 실제로 바뀐 것을 확인한 뒤에 울리고, 확인하지 못하면 소리를 내지 않는다.
    @available(iOS 26.0, *)
    private func playAirPodsConfirmation(for event: AVCaptureEvent, wasActive: Bool) async {
        if primaryBehavior == .photo {
            _ = event.play(.cameraShutter)
            return
        }
        let expected = !wasActive
        guard videoCommandActive == expected else { return }
        let deadline = ContinuousClock.now + .seconds(3)
        while isRecordingConfirmed() != expected {
            guard ContinuousClock.now < deadline else { return }
            try? await Task.sleep(for: .milliseconds(50))
        }
        _ = event.play(expected ? .beginVideoRecording : .endVideoRecording)
    }

    static func register(_ control: ActiveAppPhysicalCaptureControl, for session: AVCaptureSession) {
        registry.setObject(control, forKey: session)
    }

    static func registered(for session: AVCaptureSession) -> ActiveAppPhysicalCaptureControl? {
        registry.object(forKey: session)
    }

    private func performPhoto(from source: CaptureCommandSource) {
        guard !isBusy() else { return }

        // 영상 녹화 중에도 사진 증거 촬영(photo-during-video)을 허용한다.
        if videoCommandActive {
            if source == .physicalPrimary, !physicalPrimaryAvailable() {
                return
            }
            capturePhoto()
            return
        }

        guard case .accepted = commandCoordinator.submit(.start, from: source) else { return }
        capturePhoto()
        _ = commandCoordinator.submit(.preparationFinished(success: true), from: source)
        _ = commandCoordinator.submit(.stop, from: source)
        finishStopLifecycle(from: source)
    }

    private func performVideoToggle(from source: CaptureCommandSource) {
        if videoCommandActive {
            guard case .accepted = commandCoordinator.submit(.stop, from: source) else { return }
            stopVideo()
            videoCommandActive = false
            finishStopLifecycle(from: source)
        } else {
            guard !isBusy() else { return }
            guard case .accepted = commandCoordinator.submit(.start, from: source) else { return }
            startVideo()
            videoCommandActive = true
            _ = commandCoordinator.submit(.preparationFinished(success: true), from: source)
        }
    }

    private func finishStopLifecycle(from source: CaptureCommandSource) {
        _ = commandCoordinator.submit(.stopFinished(success: true), from: source)
        _ = commandCoordinator.submit(.finalizationFinished(success: true), from: source)
        _ = commandCoordinator.submit(.persistenceFinished(success: true), from: source)
    }
}
