//
//  RecordingActivityWidget.swift
//  ProvikaWidgets
//

import ActivityKit
import SwiftUI
import WidgetKit

// 녹화 상태 표시 전용. 차량 화면(iOS 26 이상)에서는 작은 크기로 나오고 버튼은 동작하지 않으므로 넣지 않는다.
struct RecordingActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RecordingActivityAttributes.self) { context in
            RecordingActivityView(state: context.state, isStale: context.isStale)
        } dynamicIsland: { context in
            let status = RecordingActivityStatus(state: context.state, isStale: context.isStale)
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: status.systemImage)
                        .font(.title2)
                        .foregroundStyle(status.tint)
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(status.title)
                        .font(.headline)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    RecordingElapsedText(state: context.state, isStale: context.isStale)
                }
            } compactLeading: {
                Image(systemName: status.systemImage)
                    .foregroundStyle(status.tint)
                    .accessibilityLabel(Text(status.title))
            } compactTrailing: {
                RecordingElapsedText(state: context.state, isStale: context.isStale)
                    .frame(maxWidth: 56)
            } minimal: {
                Image(systemName: status.systemImage)
                    .foregroundStyle(status.tint)
                    .accessibilityLabel(Text(status.title))
            }
        }
        .supplementalActivityFamilies([.small])
    }
}

private struct RecordingActivityStatus {
    let title: LocalizedStringKey
    let systemImage: String
    let tint: Color

    init(state: RecordingActivityAttributes.ContentState, isStale: Bool) {
        switch state.phase {
        case .recording where isStale, .saving where isStale:
            // 앱이 상태를 갱신하지 못하고 있다. 녹화 중이라고 계속 보여 주지 않는다.
            title = "widget.activity.unknown"
            systemImage = "questionmark.circle"
            tint = .orange
        case .recording:
            title = "widget.activity.recording"
            systemImage = "record.circle.fill"
            tint = .red
        case .saving:
            title = "widget.activity.saving"
            systemImage = "lock.rotation"
            tint = .primary
        case .saved:
            title = "widget.activity.saved"
            systemImage = "checkmark.seal.fill"
            tint = .green
        case .failed:
            title = "widget.activity.failed"
            systemImage = "exclamationmark.triangle.fill"
            tint = .orange
        }
    }
}

private struct RecordingElapsedText: View {
    let state: RecordingActivityAttributes.ContentState
    let isStale: Bool

    var body: some View {
        if state.phase == .recording, !isStale {
            Text(state.startedAt, style: .timer)
                .monospacedDigit()
                .multilineTextAlignment(.trailing)
                .foregroundStyle(.red)
        }
    }
}

private struct RecordingActivityView: View {
    @Environment(\.activityFamily) private var family

    let state: RecordingActivityAttributes.ContentState
    let isStale: Bool

    var body: some View {
        let status = RecordingActivityStatus(state: state, isStale: isStale)
        switch family {
        case .small:
            VStack(alignment: .leading, spacing: 4) {
                Label {
                    Text(status.title).font(.headline).lineLimit(2).minimumScaleFactor(0.7)
                } icon: {
                    Image(systemName: status.systemImage).foregroundStyle(status.tint)
                }
                RecordingElapsedText(state: state, isStale: isStale)
                    .font(.title2.weight(.semibold))
                    .multilineTextAlignment(.leading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .padding(12)
        default:
            HStack(spacing: 12) {
                Image(systemName: status.systemImage)
                    .font(.title)
                    .foregroundStyle(status.tint)
                Text(status.title)
                    .font(.headline)
                Spacer()
                RecordingElapsedText(state: state, isStale: isStale)
                    .font(.title2.weight(.semibold))
                    .frame(maxWidth: 110)
            }
            .padding(16)
        }
    }
}
