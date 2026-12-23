import AVFoundation
import AVKit
import LockedCameraCapture
import SwiftUI
import UIKit

struct LockedCaptureView: View {
    private let captureSession: LockedCameraCaptureSession
    @State private var camera: LockedCaptureCameraModel

    init(session: LockedCameraCaptureSession) {
        self.captureSession = session
        _camera = State(initialValue: LockedCaptureCameraModel(sessionContentURL: session.sessionContentURL))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if camera.status == .cameraUnavailable {
                Text("locked.status.cameraUnavailable", bundle: .main)
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 40)
            } else {
                LockedCapturePreview(session: camera.session)
                    .ignoresSafeArea()
                    // 볼륨·카메라 컨트롤 버튼은 앱과 같이 영상 시작/정지로 쓴다.
                    .onCameraCaptureEvent { event in
                        if event.phase == .ended {
                            camera.toggleRecording()
                        }
                    }

                if camera.isRecording {
                    Rectangle()
                        .stroke(.red, lineWidth: 4)
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                }

                VStack(spacing: 12) {
                    statusHeader
                        .padding(.top, 12)

                    Spacer()

                    if camera.hasSavedCapture && !camera.isRecording {
                        openMainAppButton
                            .padding(.horizontal, 24)
                    }

                    Text("locked.notice.sealAfterUnlock", bundle: .main)
                        .font(.caption)
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 10))
                        .padding(.horizontal, 24)

                    controls
                }
            }
        }
        .onAppear { camera.start() }
        .onDisappear { camera.stop() }
    }

    private var statusHeader: some View {
        HStack(spacing: 8) {
            if camera.isRecording {
                Circle()
                    .fill(.red)
                    .frame(width: 8, height: 8)
            }
            Text(statusKey, bundle: .main)
                .font(.footnote.weight(.semibold))
            if camera.isRecording {
                Text(verbatim: formattedElapsed)
                    .font(.system(.footnote, design: .monospaced).weight(.semibold))
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.black.opacity(0.55), in: Capsule())
    }

    private var openMainAppButton: some View {
        Button {
            Task {
                try? await captureSession.openApplication(
                    for: NSUserActivity(activityType: "com.bbdyno.app.provika.unlock-seal")
                )
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "lock.open.fill")
                Text("locked.status.saved", bundle: .main)
                Image(systemName: "arrow.up.forward.app.fill")
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.red.opacity(0.88), in: Capsule())
        }
        .accessibilityLabel(Text("locked.status.saved", bundle: .main))
        .accessibilityIdentifier("lockedCaptureOpenAppButton")
    }

    private var controls: some View {
        ZStack {
            recordButton

            HStack {
                Button(action: { camera.capturePhoto() }) {
                    Image(systemName: "camera.circle.fill")
                        .font(.system(size: 44))
                        .foregroundStyle(camera.isPhotoInFlight ? .gray : .white)
                        .frame(width: 64, height: 64)
                }
                .disabled(camera.isPhotoInFlight)
                .accessibilityLabel(Text("locked.photo.label", bundle: .main))
                .accessibilityIdentifier("lockedCapturePhotoButton")

                Spacer()
            }
            .padding(.horizontal, 40)
        }
        .padding(.bottom, 24)
    }

    private var recordButton: some View {
        Button(action: { camera.toggleRecording() }) {
            ZStack {
                Circle()
                    .stroke(.white, lineWidth: 4)
                    .frame(width: 72, height: 72)

                if camera.isRecording {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(.red)
                        .frame(width: 30, height: 30)
                } else {
                    Circle()
                        .fill(.red)
                        .frame(width: 60, height: 60)
                }
            }
        }
        .accessibilityLabel(
            Text(camera.isRecording ? "locked.record.stop" : "locked.record.start", bundle: .main)
        )
        .accessibilityIdentifier("lockedCaptureRecordButton")
    }

    private var formattedElapsed: String {
        let minutes = camera.recordingElapsedSeconds / 60
        let seconds = camera.recordingElapsedSeconds % 60
        return String(format: "%02d:%02d", minutes, seconds)
    }

    private var statusKey: LocalizedStringKey {
        switch camera.status {
        case .ready: "locked.status.ready"
        case .recording: "locked.status.recording"
        case .saved: "locked.status.saved"
        case .failed: "locked.status.failed"
        case .cameraUnavailable: "locked.status.cameraUnavailable"
        }
    }
}

private struct LockedCapturePreview: UIViewRepresentable {
    let session: AVCaptureSession

    func makeUIView(context: Context) -> PreviewUIView {
        let view = PreviewUIView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        view.lockPortraitRotationIfSupported()
        return view
    }

    func updateUIView(_ uiView: PreviewUIView, context: Context) {
        if uiView.previewLayer.session !== session {
            uiView.previewLayer.session = session
        }
        uiView.lockPortraitRotationIfSupported()
    }

    final class PreviewUIView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }

        override func layoutSubviews() {
            super.layoutSubviews()
            lockPortraitRotationIfSupported()
        }

        func lockPortraitRotationIfSupported() {
            guard let connection = previewLayer.connection,
                  connection.isVideoRotationAngleSupported(90) else { return }
            if connection.videoRotationAngle != 90 {
                connection.videoRotationAngle = 90
            }
        }
    }
}
