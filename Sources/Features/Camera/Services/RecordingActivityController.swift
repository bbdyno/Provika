import ActivityKit
import Foundation
import os

/// 녹화 상태를 실시간 현황으로 내보낸다. 실제 녹화·봉인 상태가 바뀐 뒤에만 호출한다.
@MainActor
final class RecordingActivityController {
    typealias State = RecordingActivityAttributes.ContentState

    // 앱이 강제 종료되면 현황을 고칠 수 없다. 이 시간이 지나면 "녹화 중" 대신 확인 불가로 바뀐다.
    static let staleInterval: TimeInterval = 60
    private static let refreshInterval: Duration = .seconds(30)

    private let logger = Logger(subsystem: "com.bbdyno.app.provika", category: "Activity")
    private var activity: Activity<RecordingActivityAttributes>?
    private var refreshTask: Task<Void, Never>?
    // 갱신이 도착한 순서대로 적용되도록 앞선 갱신을 기다린다.
    private var lastUpdate: Task<Void, Never>?

    static func phase(for state: VideoSealState) -> RecordingActivityAttributes.Phase? {
        switch state {
        case .idle: nil
        case .sealing: .saving
        case .saved: .saved
        case .failed: .failed
        }
    }

    func start(at startedAt: Date) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        if let previous = activity { end(previous, state: nil, dismissal: .immediate) }
        activity = nil
        do {
            activity = try Activity.request(
                attributes: RecordingActivityAttributes(),
                content: content(.init(phase: .recording, startedAt: startedAt)),
                pushType: nil
            )
            keepFresh(startedAt: startedAt)
        } catch {
            // 현황 표시는 보조 기능이다. 실패해도 녹화는 계속한다.
            logger.info("실시간 현황 시작 실패: \(error.localizedDescription)")
        }
    }

    func update(for sealState: VideoSealState) {
        guard let activity, let phase = Self.phase(for: sealState) else { return }
        refreshTask?.cancel()
        let state = State(phase: phase, startedAt: activity.content.state.startedAt)
        switch phase {
        case .recording, .saving:
            enqueue { [content = content(state)] in await activity.update(content) }
        case .saved:
            end(activity, state: state, dismissal: .after(Date().addingTimeInterval(10)))
            self.activity = nil
        case .failed:
            end(activity, state: state, dismissal: .default)
            self.activity = nil
        }
    }

    /// 지난 실행이 강제 종료되며 남긴 현황을 거둔다.
    static func endLeftoverActivities() {
        // 이번 실행에서 곧 시작할 현황까지 거두지 않도록 지금 있는 것만 고른다.
        let leftovers = Activity<RecordingActivityAttributes>.activities
        Task {
            for activity in leftovers {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
        }
    }

    private func keepFresh(startedAt: Date) {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            while true {
                try? await Task.sleep(for: Self.refreshInterval)
                guard !Task.isCancelled, let self, let activity = self.activity else { return }
                let content = self.content(.init(phase: .recording, startedAt: startedAt))
                self.enqueue { await activity.update(content) }
            }
        }
    }

    private func content(_ state: State) -> ActivityContent<State> {
        ActivityContent(state: state, staleDate: Date().addingTimeInterval(Self.staleInterval))
    }

    private func end(
        _ activity: Activity<RecordingActivityAttributes>,
        state: State?,
        dismissal: ActivityUIDismissalPolicy
    ) {
        refreshTask?.cancel()
        let final = state.map { ActivityContent(state: $0, staleDate: nil) }
        enqueue { await activity.end(final, dismissalPolicy: dismissal) }
    }

    private func enqueue(_ operation: @escaping @Sendable () async -> Void) {
        let previous = lastUpdate
        lastUpdate = Task {
            await previous?.value
            await operation()
        }
    }
}
