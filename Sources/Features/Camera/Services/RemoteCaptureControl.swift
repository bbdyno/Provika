import Foundation

/// 화면 밖(Siri 정지 인텐트·워치 리모컨)에서 들어오는 시작·정지·사진·북마크 명령을 카메라에 전달한다.
///
/// 명령을 받았다고 바로 성공을 돌려주지 않는다. 녹화 상태가 실제로 바뀐 것을 확인한 뒤에야
/// `started`·`stopped` 를 돌려준다. 워치가 손목 햅틱으로 "녹화 중"을 알리는 근거가 이 확인이다.
@MainActor
final class RemoteCaptureControl {
    static let shared = RemoteCaptureControl()

    struct Target {
        // 명령을 받아들였는지. 실제 상태 변화는 `update(_:)` 로 따로 들어온다.
        var start: (CaptureCommandSource) -> Bool
        var stop: (CaptureCommandSource) -> Bool
        var capturePhoto: (CaptureCommandSource) async -> Bool = { _ in false }
        var bookmark: (CaptureCommandSource) -> Bool = { _ in false }
    }

    private(set) var snapshot: RemoteCaptureSnapshot = .unavailable
    var onSnapshotChange: ((RemoteCaptureSnapshot) -> Void)?
    /// 앱이 포그라운드의 다른 탭(갤러리·설정)에 있을 때 카메라 탭으로 전환해 세션을 준비시키는 훅.
    var activateCameraTabIfPossible: (() -> Bool)?

    private var target: Target?
    private let confirmationTimeout: Duration
    private var waiters: [UUID: Waiter] = [:]

    private struct Waiter {
        let predicate: (RemoteCaptureSnapshot) -> Bool
        let continuation: CheckedContinuation<Bool, Never>
    }

    init(confirmationTimeout: Duration = .seconds(3)) {
        self.confirmationTimeout = confirmationTimeout
    }

    func attach(_ target: Target) {
        self.target = target
    }

    func update(_ snapshot: RemoteCaptureSnapshot) {
        guard snapshot != self.snapshot else { return }
        self.snapshot = snapshot
        for (id, waiter) in waiters where waiter.predicate(snapshot) {
            waiters[id] = nil
            waiter.continuation.resume(returning: true)
        }
        onSnapshotChange?(snapshot)
    }

    /// 화면이 그려지지 않는 백그라운드에서도 저장 결과가 워치에 전달되도록 저장 상태만 따로 바꾼다.
    func updateSaveState(_ saveState: RemoteCaptureSaveState) {
        var next = snapshot
        next.saveState = saveState
        update(next)
    }

    func perform(_ command: RemoteCaptureCommand, from source: CaptureCommandSource) async -> RemoteCaptureOutcome? {
        switch command {
        case .status:
            return nil
        case .start:
            if !snapshot.available, activateCameraTabIfPossible?() == true {
                _ = await waitUntil { $0.available }
            }
            guard let target, snapshot.available else { return .unavailable }
            guard !snapshot.recording else { return .alreadyRecording }
            guard target.start(source) else { return .busy }
            return await waitUntil { $0.recording } ? .started : .failed
        case .stop:
            // 카메라 화면이 없으면 녹화도 없다. 앱이 뒤로 가면 녹화는 이미 멈춘다.
            guard let target, snapshot.available, snapshot.recording else { return .notRecording }
            guard target.stop(source) else { return .busy }
            return await waitUntil { !$0.recording } ? .stopped : .failed
        case .photo:
            if !snapshot.available, activateCameraTabIfPossible?() == true {
                _ = await waitUntil { $0.available }
            }
            guard let target, snapshot.available else { return .unavailable }
            return await target.capturePhoto(source) ? .photoCaptured : .failed
        case .bookmark:
            guard let target, snapshot.available, snapshot.recording else { return .notRecording }
            return target.bookmark(source) ? .bookmarked : .failed
        }
    }

    private func waitUntil(_ predicate: @escaping (RemoteCaptureSnapshot) -> Bool) async -> Bool {
        if predicate(snapshot) { return true }
        let id = UUID()
        let timeout = confirmationTimeout
        return await withCheckedContinuation { continuation in
            waiters[id] = Waiter(predicate: predicate, continuation: continuation)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: timeout)
                guard let waiter = self?.waiters.removeValue(forKey: id) else { return }
                waiter.continuation.resume(returning: false)
            }
        }
    }
}
