//
//  PhoneWatchBridge.swift
//  Provika
//

import WatchConnectivity
import os

// 워치 리모컨의 명령을 RemoteCaptureControl 로 넘기고, 녹화 상태가 바뀌면 워치에 알린다.
// 워치가 꺼져 있을 때 남겨 둘 상태(applicationContext)는 쓰지 않는다. 낡은 "녹화 중"을 보여 주느니
// 워치가 켜질 때마다 새로 묻게 한다.
@MainActor
final class PhoneWatchBridge: NSObject {
    static let shared = PhoneWatchBridge()

    private let logger = Logger(subsystem: "com.bbdyno.app.provika", category: "WatchBridge")

    func activate() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        session.delegate = self
        session.activate()
        RemoteCaptureControl.shared.onSnapshotChange = { [weak self] snapshot in
            self?.publish(snapshot)
        }
    }

    private func publish(_ snapshot: RemoteCaptureSnapshot) {
        let session = WCSession.default
        guard session.activationState == .activated,
              session.isPaired,
              session.isWatchAppInstalled,
              session.isReachable else { return }
        session.sendMessage(RemoteCaptureMessage.encode(snapshot), replyHandler: nil) { [logger] error in
            logger.info("워치 상태 알림 실패: \(error.localizedDescription)")
        }
    }
}

extension PhoneWatchBridge: WCSessionDelegate {
    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {}

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

    // 다른 워치로 바꾸면 세션이 비활성화된다. 새 워치와 다시 연결한다.
    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
    }

    nonisolated func session(
        _ session: WCSession,
        didReceiveMessage message: [String: Any],
        replyHandler: @escaping ([String: Any]) -> Void
    ) {
        let command = RemoteCaptureMessage.command(from: message)
        Task { @MainActor in
            let control = RemoteCaptureControl.shared
            // 알 수 없는 명령이면 상태만 돌려준다.
            var outcome: RemoteCaptureOutcome?
            if let command {
                outcome = await control.perform(command, from: .pairedWatch)
            }
            replyHandler(RemoteCaptureMessage.encode(control.snapshot, outcome: outcome))
        }
    }
}
