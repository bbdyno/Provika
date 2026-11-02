//
//  StopRecordingIntent.swift
//  Provika
//

import AppIntents

// Siri·단축어에서 호출되는 "녹화 정지" 인텐트.
// 정지는 이미 돌고 있는 녹화에만 의미가 있으므로 앱을 새로 열지 않는다. 앱이 뒤에 있으면 녹화도 이미 멈춰 있다.
// 손을 쓰지 않고 부르는 경우가 많아, 결과를 말로 돌려준다.
struct StopRecordingIntent: AppIntent {
    static var title: LocalizedStringResource = "intent.stopRecording.title"
    static var description = IntentDescription("intent.stopRecording.description")
    static var openAppWhenRun: Bool = false

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        // 카메라가 준비되기 전에 들어온 녹화 시작 요청이 남아 있으면 함께 버린다.
        // 남겨 두면 정지라고 말한 직후 녹화가 시작된다.
        var cancelledPendingStart = false
        if let request = PendingLaunchAction.shared.request, QuickLaunchAction.resolve(request) == .startVideo {
            PendingLaunchAction.shared.request = nil
            cancelledPendingStart = true
        }

        let outcome = await RemoteCaptureControl.shared.perform(.stop, from: .activeAppIntent)
        let dialog: LocalizedStringResource = switch outcome {
        case .stopped?:
            "intent.stopRecording.dialog.stopped"
        case .notRecording? where cancelledPendingStart:
            "intent.stopRecording.dialog.cancelled"
        case .busy?, .failed?:
            "intent.stopRecording.dialog.failed"
        default:
            "intent.stopRecording.dialog.notRecording"
        }
        return .result(dialog: IntentDialog(dialog))
    }
}
