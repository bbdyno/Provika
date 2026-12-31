import ActivityKit
import Foundation

/// 녹화 상태를 잠금 화면·다이내믹 아일랜드·차량 화면에 보여 주는 실시간 현황.
/// 표시 전용이며 위치·차량번호 같은 증거 내용은 담지 않는다.
struct RecordingActivityAttributes: ActivityAttributes {
    enum Phase: String, Codable, Hashable, Sendable {
        case recording
        case saving
        case saved
        case failed
    }

    struct ContentState: Codable, Hashable, Sendable {
        var phase: Phase
        var startedAt: Date
    }
}
