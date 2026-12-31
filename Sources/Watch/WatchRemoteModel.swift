//
//  WatchRemoteModel.swift
//  ProvikaWatch
//

import Foundation
import Observation
import WatchConnectivity
import WatchKit

// 워치 리모컨의 상태. 화면과 햅틱은 언제나 폰이 확인해 준 상태만 따른다.
@Observable
@MainActor
final class WatchRemoteModel: NSObject {
    static let shared = WatchRemoteModel()

    enum Link: Equatable {
        case connecting
        case phoneUnreachable
        case connected
    }

    enum TransientBanner: Equatable {
        case photoSaved
        case bookmarked
    }

    private(set) var link: Link = .connecting
    private(set) var snapshot: RemoteCaptureSnapshot?
    private(set) var isSending = false
    private(set) var lastRequestFailed = false
    private(set) var transientBanner: TransientBanner?

    // 폰은 카메라를 준비하고(최대 3초) 사진을 봉인한 뒤(최대 5초) 답한다. 전송 시간까지 더해 그보다 길게 기다린다.
    private let replyTimeout: Duration = .seconds(12)
    // 워치 앱이 막 켜진 직후에는 폰과 연결되기까지 잠시 걸린다.
    private let connectionTimeout: Duration = .seconds(5)
    private var pendingRequest: UUID?
    private var bannerClearTask: Task<Void, Never>?

    /// 폰과 연결되어 있고 전송 중이 아니면 시작·사진 명령을 보낼 수 있다.
    /// 폰이 갤러리·설정 탭에 있더라도 명령 수신 시 카메라 탭으로 자동 전환해 세션을 준비한다.
    var canSend: Bool {
        link == .connected && !isSending
    }

    var canBookmark: Bool {
        link == .connected && snapshot?.recording == true && !isSending
    }

    func activate() {
        #if DEBUG
        if applyDebugScreenshotStateIfRequested() { return }
        #endif
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        if session.delegate == nil {
            session.delegate = self
            session.activate()
        } else if session.activationState == .notActivated {
            session.activate()
        }
    }

    func refresh() {
        #if DEBUG
        if applyDebugScreenshotStateIfRequested() { return }
        #endif
        let session = WCSession.default
        guard session.activationState == .activated else { return }
        guard session.isReachable else {
            markUnreachable()
            return
        }
        send(.status)
    }

    #if DEBUG
    private func applyDebugScreenshotStateIfRequested() -> Bool {
        let args = ProcessInfo.processInfo.arguments
        guard let idx = args.firstIndex(of: "-ProvikaWatchScreenshotState"), idx + 1 < args.count else {
            return false
        }
        link = .connected
        isSending = false
        lastRequestFailed = false
        switch args[idx + 1] {
        case "recording":
            snapshot = RemoteCaptureSnapshot(
                available: true,
                recording: true,
                startedAt: Date().addingTimeInterval(-18),
                preRollSeconds: 15
            )
        default:
            snapshot = RemoteCaptureSnapshot(
                available: true,
                recording: false,
                startedAt: nil,
                preRollSeconds: 15
            )
        }
        return true
    }
    #endif

    func primaryAction() {
        guard canSend else { return }
        send(snapshot?.recording == true ? .stop : .start)
    }

    func capturePhotoAction() {
        guard canSend else { return }
        send(.photo)
    }

    func bookmarkAction() {
        guard canBookmark else { return }
        send(.bookmark)
    }

    /// watchOS `AppIntent`(Apple Watch Ultra 동작 버튼·Siri·스마트 스택 단축어)에서 호출하는 비동기 명령 진입점.
    @discardableResult
    func performShortcutCommand(_ command: RemoteCaptureCommand) async -> RemoteCaptureOutcome? {
        activate()
        let session = WCSession.default
        let deadline = ContinuousClock.now + connectionTimeout
        while session.activationState != .activated || !session.isReachable,
              ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard session.activationState == .activated, session.isReachable else {
            markUnreachable()
            play(.failed)
            return .unavailable
        }

        let request = UUID()
        pendingRequest = request
        isSending = true
        lastRequestFailed = false

        return await withCheckedContinuation { continuation in
            let lock = NSLock()
            var resumed = false
            func resumeOnce(_ outcome: RemoteCaptureOutcome?) {
                lock.lock()
                defer { lock.unlock() }
                guard !resumed else { return }
                resumed = true
                continuation.resume(returning: outcome)
            }

            session.sendMessage(RemoteCaptureMessage.encode(command), replyHandler: { reply in
                let next = RemoteCaptureMessage.snapshot(from: reply)
                let outcome = RemoteCaptureMessage.outcome(from: reply)
                Task { @MainActor [weak self] in
                    self?.finish(request, next: next, outcome: outcome)
                    resumeOnce(outcome)
                }
            }, errorHandler: { _ in
                Task { @MainActor [weak self] in
                    self?.fail(request)
                    resumeOnce(.failed)
                }
            })

            let timeout = replyTimeout
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: timeout)
                self?.fail(request)
                resumeOnce(.failed)
            }
        }
    }

    private func send(_ command: RemoteCaptureCommand) {
        let session = WCSession.default
        guard session.isReachable else {
            markUnreachable()
            if command != .status { play(.failed) }
            return
        }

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
        if let request, pendingRequest == request {
            pendingRequest = nil
            isSending = false
            lastRequestFailed = outcome.map { [.busy, .failed, .unavailable].contains($0) } ?? false
        }
        link = .connected
        if let next {
            apply(next, outcome: outcome)
        }
    }

    private func fail(_ request: UUID?) {
        guard let request else {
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
        if feedback == .started || feedback == .stopped || feedback == .photoCaptured || feedback == .bookmarked {
            lastRequestFailed = false
        }
        if feedback == .photoCaptured {
            showBanner(.photoSaved)
        } else if feedback == .bookmarked {
            showBanner(.bookmarked)
        }
        play(feedback)
        snapshot = next
    }

    private func showBanner(_ banner: TransientBanner) {
        transientBanner = banner
        bannerClearTask?.cancel()
        bannerClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.transientBanner = nil
        }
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
        case .photoCaptured: device.play(.success)
        case .bookmarked: device.play(.click)
        case .saved: device.play(.success)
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

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        let next = RemoteCaptureMessage.snapshot(from: message)
        Task { @MainActor [weak self] in
            guard let self, let next else { return }
            link = .connected
            apply(next, outcome: nil)
        }
    }
}
