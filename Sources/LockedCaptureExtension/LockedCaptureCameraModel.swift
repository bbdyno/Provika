import AVFoundation
import Foundation
import os

// 잠금 상태 촬영용 캡처 세션.
// 여기서 만든 미디어는 봉인 전 인계분이다. 최종 패키지 생성은 잠금 해제 후 부모 앱만 수행한다.
@Observable
final class LockedCaptureCameraModel: NSObject {
    enum Status: Equatable {
        case ready
        case recording
        case saved
        case failed
        case cameraUnavailable
    }

    private static let externalAudioOutputs: Set<AVAudioSession.Port> = [
        .carAudio,
        .bluetoothA2DP,
        .bluetoothLE,
        .airPlay,
        .headphones,
        .usbAudio
    ]

    let session = AVCaptureSession()
    private(set) var status: Status = .ready
    private(set) var isRecording = false
    private(set) var isPhotoInFlight = false
    private(set) var hasSavedCapture = false
    private(set) var recordingElapsedSeconds: Int = 0

    private let sessionContentURL: URL
    private let photoOutput = AVCapturePhotoOutput()
    private let movieOutput = AVCaptureMovieFileOutput()
    private let sessionQueue = DispatchQueue(label: "com.bbdyno.app.provika.locked-capture")
    private let logger = Logger(subsystem: "com.bbdyno.app.provika.locked-capture", category: "Capture")

    private var configured = false
    private var photoCapturedAt: Date?
    private var recordingStartDates: [URL: Date] = [:]
    private var activeRecordingURL: URL?
    private var isStoppingRecording = false
    private var pendingSessionStop = false
    private var didActivateAudioSession = false
    private var elapsedTimer: Timer?

    init(sessionContentURL: URL) {
        self.sessionContentURL = sessionContentURL
    }

    deinit {
        elapsedTimer?.invalidate()
    }

    func start() {
        Task { [weak self] in
            guard let self else { return }
            let videoGranted = await Self.requestPermissionIfNeeded(for: .video)
            guard videoGranted else {
                self.publish(status: .cameraUnavailable)
                return
            }
            _ = await Self.requestPermissionIfNeeded(for: .audio)

            self.sessionQueue.async { [weak self] in
                guard let self else { return }
                self.pendingSessionStop = false
                if !self.configured {
                    self.configured = self.configure()
                }
                guard self.configured else {
                    self.publish(status: .cameraUnavailable)
                    return
                }
                self.configureAudioSessionForCarPlayCoexistence()
                if !self.session.isRunning {
                    self.session.startRunning()
                }
            }
        }
    }

    func stop() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            // 녹화 중이거나 stopRecording() 종료 콜백을 기다리는 중이면 didFinishRecordingTo까지 세션을 유지해 잘림을 방지한다.
            if self.movieOutput.isRecording || self.isStoppingRecording {
                self.pendingSessionStop = true
                if self.movieOutput.isRecording, !self.isStoppingRecording {
                    self.isStoppingRecording = true
                    self.requestStopRecordingWithExpiringActivity()
                }
                return
            }
            self.stopRunningSessionOnQueue()
        }
    }

    func capturePhoto() {
        sessionQueue.async { [weak self] in
            guard let self, self.configured, self.session.isRunning, self.photoCapturedAt == nil else { return }
            self.photoCapturedAt = Date()
            self.publishPhotoFlight(true)
            let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
            self.photoOutput.capturePhoto(with: settings, delegate: self)
        }
    }

    func toggleRecording() {
        sessionQueue.async { [weak self] in
            guard let self, self.configured, self.session.isRunning else { return }
            if self.isStoppingRecording {
                return
            }
            if self.movieOutput.isRecording {
                self.isStoppingRecording = true
                self.requestStopRecordingWithExpiringActivity()
                return
            }
            // 숨김 이름으로 녹화해 두면 부모 앱의 가져오기가 완성 전 파일을 보지 않는다.
            let url = self.sessionContentURL.appendingPathComponent(".recording-\(UUID().uuidString).mov")
            let startedAt = Date()
            self.recordingStartDates[url] = startedAt
            self.activeRecordingURL = url
            self.movieOutput.startRecording(to: url, recordingDelegate: self)
        }
    }

    // MARK: - Private

    private static func requestPermissionIfNeeded(for mediaType: AVMediaType) async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: mediaType) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: mediaType)
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    private func configure() -> Bool {
        guard let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let cameraInput = try? AVCaptureDeviceInput(device: camera) else {
            return false
        }

        // 자동 오디오 구성을 끄고 CarPlay·블루투스 음악과 섞이는 세션을 직접 설정한다.
        session.automaticallyConfiguresApplicationAudioSession = false

        session.beginConfiguration()
        defer { session.commitConfiguration() }
        session.sessionPreset = .hd1920x1080

        guard session.canAddInput(cameraInput) else { return false }
        session.addInput(cameraInput)

        // 마이크를 쓸 수 없으면 소리 없이 영상만 남긴다.
        if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
           let microphone = AVCaptureDevice.default(for: .audio),
           let microphoneInput = try? AVCaptureDeviceInput(device: microphone),
           session.canAddInput(microphoneInput) {
            session.addInput(microphoneInput)
        }

        guard session.canAddOutput(photoOutput), session.canAddOutput(movieOutput) else { return false }
        session.addOutput(photoOutput)
        session.addOutput(movieOutput)
        // 인계 한도를 넘는 파일은 부모 앱이 받지 않으므로 그 전에 녹화를 끝낸다.
        movieOutput.maxRecordedFileSize = Int64(LockedCapturePendingHandoffWriter.maximumBytes)

        for output in [photoOutput, movieOutput] as [AVCaptureOutput] {
            if let connection = output.connection(with: .video), connection.isVideoRotationAngleSupported(90) {
                connection.videoRotationAngle = 90
            }
        }
        if let connection = movieOutput.connection(with: .video),
           movieOutput.availableVideoCodecTypes.contains(.hevc) {
            movieOutput.setOutputSettings([AVVideoCodecKey: AVVideoCodecType.hevc], for: connection)
        }
        return true
    }

    private func configureAudioSessionForCarPlayCoexistence() {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
        let audioSession = AVAudioSession.sharedInstance()
        let outputs = audioSession.currentRoute.outputs.map(\.portType)
        var options: AVAudioSession.CategoryOptions = [.mixWithOthers, .allowBluetoothA2DP, .allowAirPlay]
        let hasExternalOutput = outputs.contains { Self.externalAudioOutputs.contains($0) }
        if !hasExternalOutput {
            options.insert(.defaultToSpeaker)
        }
        let mode: AVAudioSession.Mode = outputs.contains(.carAudio) ? .default : .videoRecording

        do {
            try audioSession.setCategory(.playAndRecord, mode: mode, options: options)
            applyPreferredBuiltInMicIfCarAudio(audioSession)
            if !didActivateAudioSession {
                try audioSession.setActive(true)
                didActivateAudioSession = true
            }
            applyPreferredBuiltInMicIfCarAudio(audioSession)
        } catch {
            logger.warning("잠금 캡처 오디오 세션 구성 실패: \(error.localizedDescription)")
        }
    }

    private func applyPreferredBuiltInMicIfCarAudio(_ audioSession: AVAudioSession) {
        let currentInputs = audioSession.currentRoute.inputs.map(\.portType)
        let available = audioSession.availableInputs ?? []
        guard currentInputs.contains(.carAudio),
              let builtInMic = available.first(where: { $0.portType == .builtInMic }) else {
            return
        }
        try? audioSession.setPreferredInput(builtInMic)
    }

    private func stopRunningSessionOnQueue() {
        if session.isRunning {
            session.stopRunning()
        }
        let audioSession = AVAudioSession.sharedInstance()
        if didActivateAudioSession,
           !(audioSession.isOtherAudioPlaying && !audioSession.secondaryAudioShouldBeSilencedHint) {
            try? audioSession.setActive(false, options: [.notifyOthersOnDeactivation])
            didActivateAudioSession = false
        }
    }

    private func requestStopRecordingWithExpiringActivity() {
        ProcessInfo.processInfo.performExpiringActivity(withReason: "ProvikaLockedCaptureStopDrain") { [weak self] expiring in
            guard !expiring else { return }
            self?.movieOutput.stopRecording()
        }
    }

    private func publish(status: Status, isRecording: Bool = false, markSaved: Bool = false) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.status = status
            self.isRecording = isRecording
            if markSaved {
                self.hasSavedCapture = true
            }
            if isRecording {
                self.startElapsedTimerOnMain()
            } else {
                self.stopElapsedTimerOnMain()
            }
        }
    }

    private func publishPhotoFlight(_ inFlight: Bool) {
        DispatchQueue.main.async { [weak self] in
            self?.isPhotoInFlight = inFlight
        }
    }

    private func startElapsedTimerOnMain() {
        guard elapsedTimer == nil else { return }
        recordingElapsedSeconds = 0
        elapsedTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            if let activeURL = self.activeRecordingURL, let start = self.recordingStartDates[activeURL] {
                self.recordingElapsedSeconds = max(0, Int(Date().timeIntervalSince(start)))
            } else {
                self.recordingElapsedSeconds += 1
            }
        }
    }

    private func stopElapsedTimerOnMain() {
        elapsedTimer?.invalidate()
        elapsedTimer = nil
        recordingElapsedSeconds = 0
    }
}

extension LockedCaptureCameraModel: AVCapturePhotoCaptureDelegate {
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        ProcessInfo.processInfo.performExpiringActivity(withReason: "ProvikaLockedCapturePhotoPublish") { [weak self] expiring in
            guard let self, !expiring else { return }
            self.sessionQueue.async { [weak self] in
                guard let self else { return }
                let capturedAt = self.photoCapturedAt
                self.photoCapturedAt = nil
                self.publishPhotoFlight(false)
                let keepRecording = self.movieOutput.isRecording
                // 카메라가 낸 원본 JPEG 바이트를 그대로 넘긴다. 다시 인코딩하지 않는다.
                guard error == nil, let capturedAt, let data = photo.fileDataRepresentation() else {
                    self.publish(status: .failed, isRecording: keepRecording)
                    return
                }
                do {
                    _ = try LockedCapturePendingHandoffWriter.publish(
                        mediaData: data,
                        fileExtension: "jpg",
                        mediaType: "image/jpeg",
                        capturedAt: capturedAt,
                        to: self.sessionContentURL
                    )
                    self.publish(status: keepRecording ? .recording : .saved, isRecording: keepRecording, markSaved: true)
                } catch {
                    self.logger.error("사진 인계 실패: \(error.localizedDescription)")
                    self.publish(status: .failed, isRecording: keepRecording)
                }
            }
        }
    }
}

extension LockedCaptureCameraModel: AVCaptureFileOutputRecordingDelegate {
    func fileOutput(_ output: AVCaptureFileOutput, didStartRecordingTo fileURL: URL, from connections: [AVCaptureConnection]) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.recordingStartDates[fileURL] == nil {
                self.recordingStartDates[fileURL] = Date()
            }
            self.activeRecordingURL = fileURL
            self.publish(status: .recording, isRecording: true)
        }
    }

    func fileOutput(
        _ output: AVCaptureFileOutput,
        didFinishRecordingTo outputFileURL: URL,
        from connections: [AVCaptureConnection],
        error: Error?
    ) {
        ProcessInfo.processInfo.performExpiringActivity(withReason: "ProvikaLockedCaptureVideoFinalize") { [weak self] expiring in
            guard let self else { return }
            self.sessionQueue.async { [weak self] in
                guard let self else { return }
                let startedAt = self.recordingStartDates.removeValue(forKey: outputFileURL)
                if self.activeRecordingURL == outputFileURL {
                    self.activeRecordingURL = nil
                }
                self.isStoppingRecording = false
                let shouldStopSession = self.pendingSessionStop
                self.pendingSessionStop = false

                defer {
                    if shouldStopSession {
                        self.stopRunningSessionOnQueue()
                    }
                }

                guard !expiring else {
                    try? FileManager.default.removeItem(at: outputFileURL)
                    self.publish(status: .failed)
                    return
                }

                // 용량 한도·인터럽션으로 끝났어도 파일이 온전히 닫혔으면 그대로 넘긴다.
                let finished = error == nil
                    || ((error as NSError?)?.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool) == true
                guard finished, let startedAt else {
                    try? FileManager.default.removeItem(at: outputFileURL)
                    self.publish(status: .failed)
                    return
                }
                do {
                    _ = try LockedCapturePendingHandoffWriter.publish(
                        mediaFileAt: outputFileURL,
                        fileExtension: "mov",
                        mediaType: "video/quicktime",
                        capturedAt: startedAt,
                        to: self.sessionContentURL
                    )
                    self.publish(status: .saved, markSaved: true)
                } catch {
                    self.logger.error("영상 인계 실패: \(error.localizedDescription)")
                    try? FileManager.default.removeItem(at: outputFileURL)
                    self.publish(status: .failed)
                }
            }
        }
    }
}
