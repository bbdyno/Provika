//
//  ProvikaWatchShortcuts.swift
//  ProvikaWatch
//

import AppIntents

/// 폰이 확인해 준 결과를 그대로 말로 돌려준다. 확인을 받지 못했으면 성공으로 말하지 않는다.
enum WatchCommandResult {
    static func message(for outcome: RemoteCaptureOutcome?) -> LocalizedStringResource {
        switch outcome {
        case .started, .alreadyRecording: "watch.status.recording"
        case .stopped, .notRecording: "watch.result.stopped"
        case .photoCaptured: "watch.status.photoSaved"
        case .bookmarked: "watch.status.bookmarked"
        case .unavailable: "watch.result.unavailable"
        case .busy, .failed, nil: "watch.status.failed"
        }
    }
}

struct WatchStartRecordingIntent: AppIntent {
    static var title: LocalizedStringResource = "watch.action.start"
    static var openAppWhenRun: Bool = true

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let outcome = await WatchRemoteModel.shared.performShortcutCommand(.start)
        return .result(dialog: IntentDialog(WatchCommandResult.message(for: outcome)))
    }
}

struct WatchStopRecordingIntent: AppIntent {
    static var title: LocalizedStringResource = "watch.action.stop"
    static var openAppWhenRun: Bool = true

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let outcome = await WatchRemoteModel.shared.performShortcutCommand(.stop)
        return .result(dialog: IntentDialog(WatchCommandResult.message(for: outcome)))
    }
}

struct WatchCapturePhotoIntent: AppIntent {
    static var title: LocalizedStringResource = "watch.action.photo"
    static var openAppWhenRun: Bool = true

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let outcome = await WatchRemoteModel.shared.performShortcutCommand(.photo)
        return .result(dialog: IntentDialog(WatchCommandResult.message(for: outcome)))
    }
}

/// Apple Watch Ultra 동작 버튼·Siri·스마트 스택 단축어에서 직접 `WatchRemoteModel`을 호출할 수 있게 한다.
struct ProvikaWatchShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: WatchStartRecordingIntent(),
            phrases: [
                "Start recording with \(.applicationName)",
                "Record evidence with \(.applicationName)"
            ],
            shortTitle: "watch.action.start",
            systemImageName: "record.circle.fill"
        )
        AppShortcut(
            intent: WatchStopRecordingIntent(),
            phrases: [
                "Stop recording with \(.applicationName)",
                "End recording with \(.applicationName)"
            ],
            shortTitle: "watch.action.stop",
            systemImageName: "stop.circle.fill"
        )
        AppShortcut(
            intent: WatchCapturePhotoIntent(),
            phrases: [
                "Capture photo evidence with \(.applicationName)",
                "Take evidence photo with \(.applicationName)"
            ],
            shortTitle: "watch.action.photo",
            systemImageName: "camera.circle.fill"
        )
    }
}
