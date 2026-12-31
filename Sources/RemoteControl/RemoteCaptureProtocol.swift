//
//  RemoteCaptureProtocol.swift
//  Provika
//

import Foundation

// 폰 앱과 워치 리모컨이 주고받는 메시지. 앱과 워치 타깃이 함께 컴파일한다.
// 워치는 원격 버튼일 뿐이며, 여기 담기는 값은 증거 데이터가 아니고 클레임에도 들어가지 않는다.

// 명령은 토글이 아니라 원하는 상태를 적는다. 워치가 본 상태가 낡았더라도 시작과 정지가 뒤바뀌지 않는다.
enum RemoteCaptureCommand: String, Sendable {
    case start
    case stop
    case photo
    case bookmark
    case status
}

enum RemoteCaptureOutcome: String, Sendable {
    case started
    case stopped
    case alreadyRecording
    case notRecording
    case photoCaptured
    case bookmarked
    // 폰에서 카메라 화면을 사용할 수 없어 명령을 받을 수 없다.
    case unavailable
    // 사진 촬영 등 다른 작업 중이라 명령을 받지 않았다.
    case busy
    // 명령은 받았지만 정해진 시간 안에 상태가 바뀌지 않았다.
    case failed
}

// 정지한 영상이 증거로 저장되기까지의 상태. 녹화가 멈춘 것과 저장이 끝난 것은 다르다.
enum RemoteCaptureSaveState: String, Sendable {
    case none
    case saving
    case saved
    case failed
}

struct RemoteCaptureSnapshot: Equatable, Sendable {
    // 폰에서 카메라 세션이 준비되어 명령을 받을 수 있는지.
    var available: Bool
    var recording: Bool
    var startedAt: Date?
    // 현재 확보된 선녹화 버퍼 길이(초). 0이면 선녹화 꺼짐 또는 아직 미확보.
    var preRollSeconds: Int = 0
    var saveState: RemoteCaptureSaveState = .none

    static let unavailable = RemoteCaptureSnapshot(available: false, recording: false, startedAt: nil, preRollSeconds: 0)
}

// WatchConnectivity 메시지는 프로퍼티 리스트 사전이어야 하므로 키와 기본 타입으로만 옮긴다.
enum RemoteCaptureMessage {
    static let commandKey = "command"
    static let outcomeKey = "outcome"
    static let availableKey = "available"
    static let recordingKey = "recording"
    static let startedAtKey = "startedAt"
    static let preRollSecondsKey = "preRollSeconds"
    static let saveStateKey = "saveState"

    static func encode(_ command: RemoteCaptureCommand) -> [String: Any] {
        [commandKey: command.rawValue]
    }

    static func command(from message: [String: Any]) -> RemoteCaptureCommand? {
        (message[commandKey] as? String).flatMap(RemoteCaptureCommand.init(rawValue:))
    }

    static func encode(_ snapshot: RemoteCaptureSnapshot, outcome: RemoteCaptureOutcome? = nil) -> [String: Any] {
        var message: [String: Any] = [
            availableKey: snapshot.available,
            recordingKey: snapshot.recording,
            preRollSecondsKey: snapshot.preRollSeconds
        ]
        if let startedAt = snapshot.startedAt {
            message[startedAtKey] = startedAt.timeIntervalSince1970
        }
        if snapshot.saveState != .none {
            message[saveStateKey] = snapshot.saveState.rawValue
        }
        if let outcome {
            message[outcomeKey] = outcome.rawValue
        }
        return message
    }

    static func snapshot(from message: [String: Any]) -> RemoteCaptureSnapshot? {
        guard let available = message[availableKey] as? Bool,
              let recording = message[recordingKey] as? Bool else { return nil }
        let startedAt = (message[startedAtKey] as? TimeInterval).map(Date.init(timeIntervalSince1970:))
        let preRollSeconds = (message[preRollSecondsKey] as? Int) ?? 0
        return RemoteCaptureSnapshot(
            available: available,
            recording: recording,
            startedAt: startedAt,
            preRollSeconds: preRollSeconds,
            // 이 값을 모르는 예전 앱과 연결돼도 나머지 상태는 그대로 쓴다.
            saveState: (message[saveStateKey] as? String).flatMap(RemoteCaptureSaveState.init(rawValue:)) ?? .none
        )
    }

    static func outcome(from message: [String: Any]) -> RemoteCaptureOutcome? {
        (message[outcomeKey] as? String).flatMap(RemoteCaptureOutcome.init(rawValue:))
    }
}

// 워치가 울릴 햅틱. 누른 순간이 아니라 폰이 확인해 준 상태를 기준으로 정한다.
enum RemoteCaptureFeedback: Equatable, Sendable {
    case started
    case stopped
    case photoCaptured
    case bookmarked
    case saved
    case failed
    case none

    // previous: 워치가 마지막으로 확인받은 상태. 연결 직후 처음 받은 상태에는 울리지 않는다.
    // outcome: 워치가 보낸 명령에 대한 응답일 때만 있다. 상태 알림이면 nil.
    static func resolve(
        previous: RemoteCaptureSnapshot?,
        next: RemoteCaptureSnapshot,
        outcome: RemoteCaptureOutcome?
    ) -> RemoteCaptureFeedback {
        switch outcome {
        case .unavailable?, .busy?, .failed?:
            return .failed
        case .photoCaptured?:
            return .photoCaptured
        case .bookmarked?:
            return .bookmarked
        default:
            break
        }
        if let previous, previous.recording != next.recording {
            return next.recording ? .started : .stopped
        }
        if let previous, previous.saveState != next.saveState {
            switch next.saveState {
            case .saved: return .saved
            case .failed: return .failed
            case .none, .saving: break
            }
        }
        // 워치 화면이 낡아 이미 원하는 상태였던 경우에도, 사용자가 누른 결과는 확인해 준다.
        switch outcome {
        case .alreadyRecording?: return .started
        case .notRecording?: return .stopped
        default: return .none
        }
    }
}
