//
//  ProvikaWatchShortcuts.swift
//  ProvikaWatch
//

import AppIntents

struct WatchStartRecordingIntent: AppIntent {
    static var title: LocalizedStringResource = "watch.action.start"
    static var openAppWhenRun: Bool = true

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult {
        _ = await WatchRemoteModel.shared.performShortcutCommand(.start)
        return .result()
    }
}

struct WatchStopRecordingIntent: AppIntent {
    static var title: LocalizedStringResource = "watch.action.stop"
    static var openAppWhenRun: Bool = false

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult {
        _ = await WatchRemoteModel.shared.performShortcutCommand(.stop)
        return .result()
    }
}

struct WatchCapturePhotoIntent: AppIntent {
    static var title: LocalizedStringResource = "watch.action.photo"
    static var openAppWhenRun: Bool = true

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult {
        _ = await WatchRemoteModel.shared.performShortcutCommand(.photo)
        return .result()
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
