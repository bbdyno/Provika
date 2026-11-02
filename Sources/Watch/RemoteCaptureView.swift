//
//  RemoteCaptureView.swift
//  ProvikaWatch
//

import SwiftUI

// 화면을 오래 보지 않아도 되도록 버튼 하나와 상태 한 줄만 둔다.
struct RemoteCaptureView: View {
    @Environment(WatchRemoteModel.self) private var model

    private var isRecording: Bool { model.snapshot?.recording == true }

    var body: some View {
        VStack(spacing: 10) {
            Button(action: model.primaryAction) {
                ZStack {
                    Circle()
                        .stroke(.white, lineWidth: 4)
                        .frame(width: 86, height: 86)

                    if model.isSending {
                        ProgressView()
                    } else if isRecording {
                        RoundedRectangle(cornerRadius: 8)
                            .fill(.red)
                            .frame(width: 34, height: 34)
                    } else {
                        Circle()
                            .fill(model.canSend ? .red : .gray)
                            .frame(width: 72, height: 72)
                    }
                }
            }
            .buttonStyle(.plain)
            .disabled(!model.canSend)
            // 이중 탭을 지원하는 모델에서는 손가락을 맞부딪혀 이 버튼을 누를 수 있다.
            .handGestureShortcut(.primaryAction)
            .accessibilityLabel(isRecording ? Text("watch.action.stop") : Text("watch.action.start"))

            status
                .font(.footnote)
                .multilineTextAlignment(.center)
                .lineLimit(3)
        }
        .padding(.horizontal, 4)
    }

    @ViewBuilder
    private var status: some View {
        if model.isSending {
            Text("watch.status.sending")
                .foregroundStyle(.secondary)
        } else if model.lastRequestFailed {
            Text("watch.status.failed")
                .foregroundStyle(.yellow)
        } else {
            switch model.link {
            case .connecting:
                Text("watch.status.connecting")
                    .foregroundStyle(.secondary)
            case .phoneUnreachable:
                Text("watch.status.unreachable")
                    .foregroundStyle(.secondary)
            case .connected:
                connectedStatus
            }
        }
    }

    @ViewBuilder
    private var connectedStatus: some View {
        if let snapshot = model.snapshot, snapshot.available {
            if snapshot.recording {
                HStack(spacing: 4) {
                    Circle()
                        .fill(.red)
                        .frame(width: 8, height: 8)
                    Text("watch.status.recording")
                    if let startedAt = snapshot.startedAt {
                        Text(startedAt, style: .timer)
                            .monospacedDigit()
                    }
                }
                .foregroundStyle(.red)
            } else {
                Text("watch.status.ready")
            }
        } else if model.snapshot == nil {
            Text("watch.status.connecting")
                .foregroundStyle(.secondary)
        } else {
            Text("watch.status.openCamera")
                .foregroundStyle(.secondary)
        }
    }
}
