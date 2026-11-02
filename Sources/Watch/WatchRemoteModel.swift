//
//  WatchRemoteModel.swift
//  ProvikaWatch
//

import Foundation
import Observation
import WatchConnectivity
import WatchKit

// 워치 리모컨의 상태. 화면과 햅틱은 언제나 폰이 확인해 준 상태만 따른다.
// 누른 순간 표시를 바꾸면, 메시지가 사라졌을 때 녹화가 안 되는데도 "녹화 중"으로 보이게 된다.
@Observable
@MainActor
final class WatchRemoteModel: NSObject {
    enum Link: Equatable {
        case connecting
        case phoneUnreachable
        case connected
    }

    private(set) var link: Link = .connecting
    // 폰이 마지막으로 확인해 준 상태. 연결되지 않았으면 nil.
    private(set) var snapshot: RemoteCaptureSnapshot?
    private(set) var isSending = false
    private(set) var lastRequestFailed = false

    // 폰은 녹화 상태 변화를 최대 3초 기다린 뒤 응답한다. 전송 지연까지 넉넉히 둔다.
    private let replyTimeout: Duration = .seconds(8)
    private var pendingRequest: UUID?

    var canSend: Bool {
        link == .connected && snapshot?.available == true && !isSending
    }

    func activate() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        session.delegate = self
        session.activate()
    }

    // 폰의 현재 상태를 묻는다. 지난 상태를 믿지 않고, 앱이 앞으로 올 때마다 새로 확인한다.
    func refresh() {
        let session = WCSession.default
        guard session.activationState == .activated else { return }
        guard session.isReachable else {
            markUnreachable()
            return
        }
        send(.status)
    }

    func primaryAction() {
        guard canSend, let snapshot else { return }
        send(snapshot.recording ? .stop : .start)
    }

    private func send(_ command: RemoteCaptureCommand) {
        let session = WCSession.default
        guard session.isReachable else {
            markUnreachable()
            if command != .status { play(.failed) }
            return
        }

        // 상태 조회는 화면만 갱신한다. 시작·정지만 대기 표시와 시간 제한을 둔다.
        let request: UUID? = command == .status ? nil : UUID()
        if let request {
            pendingRequest = request
            isSending = true
            lastRequestFailed = false
        }

        session.sendMessage(RemoteCaptureMessage.encode(command), replyHandler: { reply in
            let next = RemoteCaptureMessage.snapshot(from: reply)
            let outcome = RemoteCaptureMessage.outcome(from: reply)
            Task { @MainActor [weak self] in
                self?.finish(request, next: next, outcome: outcome)
            }
        }, errorHandler: { _ in
            Task { @MainActor [weak self] in
                self?.fail(request)
            }
        })

        guard let request else { return }
        let timeout = replyTimeout
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: timeout)
            self?.fail(request)
        }
    }

    private func finish(_ request: UUID?, next: RemoteCaptureSnapshot?, outcome: RemoteCaptureOutcome?) {
        // 시간이 지나 실패로 처리한 요청이라도 응답에 담긴 상태는 사실이므로 반영한다.
        if let request, pendingRequest == request {
            pendingRequest = nil
            isSending = false
            lastRequestFailed = outcome.map { [.busy, .failed].contains($0) } ?? false
        }
        link = .connected
        if let next {
            apply(next, outcome: outcome)
        }
    }

    private func fail(_ request: UUID?) {
        guard let request else {
            // 상태 조회가 실패하면 지금 상태를 모른다. 낡은 상태를 보여 주지 않는다.
            markUnreachable()
            return
        }
        guard pendingRequest == request else { return }
        pendingRequest = nil
        isSending = false
        lastRequestFailed = true
        play(.failed)
        if !WCSession.default.isReachable {
            markUnreachable()
        }
    }

    private func apply(_ next: RemoteCaptureSnapshot, outcome: RemoteCaptureOutcome?) {
        let feedback = RemoteCaptureFeedback.resolve(previous: snapshot, next: next, outcome: outcome)
        // 실패 표시 뒤에 녹화 상태가 실제로 바뀌었으면, 그 상태를 보여 주는 편이 맞다.
        if feedback == .started || feedback == .stopped {
            lastRequestFailed = false
        }
        play(feedback)
        snapshot = next
    }

    private func markUnreachable() {
        link = .phoneUnreachable
        snapshot = nil
    }

    private func play(_ feedback: RemoteCaptureFeedback) {
        let device = WKInterfaceDevice.current()
        switch feedback {
        case .started: device.play(.start)
        case .stopped: device.play(.stop)
        case .failed: device.play(.failure)
        case .none: break
        }
    }
}

extension WatchRemoteModel: WCSessionDelegate {
    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {
        Task { @MainActor [weak self] in
            // 페어링된 iPhone 이 없으면 연결이 끝내 활성화되지 않는다. "연결 중"에 머물지 않게 한다.
            guard activationState == .activated else {
                self?.markUnreachable()
                return
            }
            self?.refresh()
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        Task { @MainActor [weak self] in self?.refresh() }
    }

    // 폰 쪽에서 상태가 바뀌면(화면 버튼·Siri·카메라 화면 닫힘 등) 알려 온다.
    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        let next = RemoteCaptureMessage.snapshot(from: message)
        Task { @MainActor [weak self] in
            guard let self, let next else { return }
            link = .connected
            apply(next, outcome: nil)
        }
    }
}
