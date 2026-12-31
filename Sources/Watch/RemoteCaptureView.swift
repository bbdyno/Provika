//
//  RemoteCaptureView.swift
//  ProvikaWatch
//

import SwiftUI

struct RemoteCaptureView: View {
    @Environment(WatchRemoteModel.self) private var model

    private var isRecording: Bool { model.snapshot?.recording == true }

    var body: some View {
        VStack(spacing: 8) {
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
            // 이중 탭(Double Tap)을 지원하는 모델에서는 손가락 제스처로 이 주 버튼을 누를 수 있다.
            .handGestureShortcut(.primaryAction)
            .accessibilityLabel(isRecording ? Text("watch.action.stop") : Text("watch.action.start"))

            HStack(spacing: 10) {
                Button(action: model.capturePhotoAction) {
                    Image(systemName: "camera.fill")
                        .font(.caption)
                        .frame(maxWidth: .infinity)
                }
                .disabled(!model.canSend)
                .accessibilityLabel(Text("watch.action.photo"))

                Button(action: model.bookmarkAction) {
                    Image(systemName: "bookmark.fill")
                        .font(.caption)
                        .frame(maxWidth: .infinity)
                }
                .disabled(!model.canBookmark)
                .accessibilityLabel(Text("watch.action.bookmark"))
            }
            .controlSize(.mini)

            status
                .font(.footnote)
                .multilineTextAlignment(.center)
                .lineLimit(2)
        }
        .padding(.horizontal, 4)
    }

    @ViewBuilder
    private var status: some View {
        if model.isSending {
            Text("watch.status.sending")
                .foregroundStyle(.secondary)
        } else if let banner = model.transientBanner {
            switch banner {
            case .photoSaved:
                Text("watch.status.photoSaved")
                    .foregroundStyle(.green)
            case .bookmarked:
                Text("watch.status.bookmarked")
                    .foregroundStyle(.orange)
            }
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
    private func saveStatus(_ state: RemoteCaptureSaveState) -> some View {
        switch state {
        case .none:
            EmptyView()
        case .saving:
            Text("watch.status.saving")
                .foregroundStyle(.secondary)
        case .saved:
            Text("watch.status.saved")
                .foregroundStyle(.green)
        case .failed:
            Text("watch.status.saveFailed")
                .foregroundStyle(.yellow)
        }
    }

    @ViewBuilder
    private var connectedStatus: some View {
        if let snapshot = model.snapshot, !snapshot.recording, snapshot.saveState != .none {
            saveStatus(snapshot.saveState)
        } else if let snapshot = model.snapshot, snapshot.available {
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
            } else if snapshot.preRollSeconds > 0 {
                Text(
                    verbatim: String(
                        format: NSLocalizedString("watch.status.prerecord", comment: ""),
                        Int64(snapshot.preRollSeconds)
                    )
                )
                .foregroundStyle(.orange)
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
