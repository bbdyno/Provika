//
//  CaptureService.swift
//  Provika
//
//  Created by bbdyno on 4/16/26.
//

import AVFoundation
import CoreLocation
import ImageIO
import UIKit
import os

enum PhotoCaptureErrorV2: Error, Equatable {
    case unavailable
    case busy
    case noFileData
    case malformedFileData
    case captureFailed
}

/// 정지한 영상이 증거로 저장되기까지의 상태. 워치·실시간 현황도 이 값을 따른다.
enum VideoSealState: Equatable, Sendable {
    case idle
    case sealing
    case saved
    case failed(VideoRecordingFailure)
}

enum VideoRecordingFailure: Error, Equatable, Sendable {
    /// 녹화를 시작하지 못했다. 남은 영상은 없다.
    case couldNotStart
    /// 봉인하지 못했지만 원본은 남아 있다.
    case originalKept
    /// 프레임이 한 장도 기록되지 않았다.
    case nothingRecorded
}

@Observable
final class CaptureService: NSObject {

    let session = AVCaptureSession()
    var isSessionRunning = false
    var isRecording = false
    var preRollSeconds: Int = 0
    var currentZoomFactor: CGFloat = 1.0
    var minZoomFactor: CGFloat = 1.0
    var maxZoomFactor: CGFloat = 5.0
    // UI 1.0x에 해당하는 디바이스 zoomFactor — 가상 카메라(triple/dualWide)에서는 2.0.
    // 실제 사용자 노출 배율 = device.videoZoomFactor / displayZoomDivisor
    var displayZoomDivisor: CGFloat = 1.0

    var currentDisplayZoom: CGFloat { currentZoomFactor / displayZoomDivisor }
    var minDisplayZoom: CGFloat { minZoomFactor / displayZoomDivisor }
    var maxDisplayZoom: CGFloat { maxZoomFactor / displayZoomDivisor }
    var recordingStartTime: Date?
    var elapsedTime: TimeInterval = 0

    // Evidence V2 영상 봉인 완료 콜백: (패키지 디렉터리 URL, 검증된 VideoEvidenceClaimV2)
    var onVideoEvidenceCaptured: ((URL, VideoEvidenceClaimV2) -> Void)?
    // 봉인 상태가 바뀔 때 메인 스레드에서 불린다.
    var onSealStateChanged: ((VideoSealState) -> Void)?
    // 비차단 온디바이스 Vision/모션 샘플링 훅: (원본 클린 CVPixelBuffer, PTS 초, 녹화 내 오프셋 초?, 녹화 중 여부)
    var onVideoFrameForVision: ((CVPixelBuffer, TimeInterval, Double?, Bool) -> Void)?
    // 레거시 콜백 호환 슬롯
    var onRecordingFinished: ((URL, URL, TimeInterval, String) -> Void)?
    var onPhotoCaptured: ((Result<PhotoEvidenceCaptureResultV2, PhotoCaptureErrorV2>) -> Void)?

    // 위치 데이터는 LocationManager에서 직접 읽는다 (VM 폴링 제거)
    weak var locationManager: LocationManager?

    private var videoDeviceInput: AVCaptureDeviceInput?
    private var audioDeviceInput: AVCaptureDeviceInput?
    // 다른 클라이언트(통화·Siri·CarPlay)가 마이크를 가져가 오디오 입력만 떼어 둔 상태.
    private var audioInputSuspended = false
    private var didActivateAudioSession = false
    private var isConfigured = false
    private var pendingQualityReconfigure = false
    // 사용자가 세션을 켜 둔 상태인지. 런타임 오류·인터럽션 뒤 재시작 여부를 이 값으로 판단한다.
    private var wantsSessionRunning = false
    private var lastRuntimeErrorRestart: Date?
    private var sessionEventObservers: [NSObjectProtocol] = []
    private var videoDataOutput: AVCaptureVideoDataOutput?
    private var audioDataOutput: AVCaptureAudioDataOutput?
    private var photoOutput: AVCapturePhotoOutput?
    private let photoStateLock = NSLock()
    private var photoCaptureInFlight = false
    private var pendingPhotoCapture: ((Result<PhotoEvidenceCaptureResultV2, PhotoCaptureErrorV2>) -> Void)?
    private var pendingPhotoCaptureTime: Date?
    private var pendingPhotoLocation: CLLocation?

    private let sessionQueue = DispatchQueue(label: "com.bbdyno.app.provika.capture")
    private let writerQueue = DispatchQueue(label: "com.bbdyno.app.provika.writer")
    private let logger = Logger(subsystem: "com.bbdyno.app.provika", category: "Capture")

    private let videoWriter = VideoWriter()
    private let overlayRenderer = OverlayRenderer()
    let preRecordBuffer = PreRecordBuffer()

    private var cachedDeviceInfo = OverlayRenderer.DeviceInfo(model: "iPhone", appVersion: "1.0.0")
    private var cachedDeviceModelName = "iPhone"
    private var cachedSystemVersion = "iOS 18.0"
    private var currentQuality: SettingsViewModel.VideoQuality = .hd1080p30
    private var configuredQuality: SettingsViewModel.VideoQuality?
    private var currentDetailBoost: Bool = false
    private var configuredDetailBoost: Bool?
    private var currentCodec: SettingsViewModel.VideoCodec = .hevc
    private var overlayVisibility = OverlayVisibility()
    private var manualFocusOverrideActive = false
    private(set) var lastFlushedPreRollDuration: TimeInterval = 0

    private static let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }()

    private var recordingTimer: Timer?
    private weak var previewLayer: AVCaptureVideoPreviewLayer?
    // 캡처 파이프라인은 항상 포트레이트(90°) 고정. 방향 처리는 OverlayRenderer에서 CoreImage로 수행.
    // 녹화 시작 전에는 현재 기기 방향을 따라가며(가로 거치대 선녹화 지원), 녹화 중에는 시작 시점 방향으로 고정된다.
    private var currentPreviewOrientation: CGImagePropertyOrientation = .up
    private var recordingOrientation: CGImagePropertyOrientation = .up
    private var latestVideoDimensions = CMVideoDimensions(width: 1080, height: 1920)
    private var recordedVideoDimensions = CMVideoDimensions(width: 1080, height: 1920)
    private var activeRecordingID: UUID?
    // 앞 영상 파일을 닫는 동안 들어온 시작 요청은 파일이 닫힌 뒤에 처리한다. 둘이 같은 기록기를 쓴다.
    private var isClosingFile = false
    private var startRequestedWhileClosing = false
    private var isRecordingPassthrough = false

    override init() {
        super.init()
        videoWriter.onFailure = { [weak self] in
            // 저장 공간 부족 등으로 더 쓸 수 없으면 멈추고, 여기까지 기록된 부분을 봉인한다.
            DispatchQueue.main.async { self?.stopRecording() }
        }
        preRecordBuffer.onBufferedSecondsChanged = { [weak self] seconds in
            DispatchQueue.main.async {
                self?.preRollSeconds = seconds
            }
        }
    }

    deinit {
        sessionEventObservers.forEach(NotificationCenter.default.removeObserver)
        UIDevice.current.endGeneratingDeviceOrientationNotifications()
    }

    func attachPreviewLayer(_ previewLayer: AVCaptureVideoPreviewLayer) {
        self.previewLayer = previewLayer
        lockPreviewToPortrait()
    }

    func configureSession() {
        let deviceName = UIDevice.current.name
        let deviceModel = UIDevice.current.model
        let sysVersion = "iOS \(UIDevice.current.systemVersion)"
        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"

        cachedDeviceInfo = OverlayRenderer.DeviceInfo(model: deviceName, appVersion: appVersion)
        cachedDeviceModelName = deviceModel
        cachedSystemVersion = sysVersion

        startObservingOrientationChangesIfNeeded()
        refreshPreviewOrientationFromDevice()
        startObservingSessionEventsIfNeeded()

        let quality = SettingsViewModel.currentVideoQuality()
        let codec = SettingsViewModel.currentVideoCodec()
        let preRecordSeconds = SettingsViewModel.currentPreRecordDuration().rawValue
        let visibility = SettingsViewModel.currentOverlayVisibility()
        let detailBoost = SettingsViewModel.currentDetailBoost()

        applyLiveSettings(
            quality: quality,
            detailBoost: detailBoost,
            codec: codec,
            preRecordSeconds: preRecordSeconds,
            visibility: visibility
        )

        sessionQueue.async { [weak self] in
            guard let self else { return }
            if !self.isConfigured {
                self.setupSession()
            } else if (self.configuredQuality != self.currentQuality || self.configuredDetailBoost != self.currentDetailBoost),
                      !self.isRecording {
                self.applyVideoQualityOnSessionQueue(self.currentQuality, detailBoost: self.currentDetailBoost)
            }
            self.syncAudioInputOnSessionQueue(forRecording: self.isRecording)
        }
    }

    func startSession() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            wantsSessionRunning = true
            if !isConfigured {
                setupSession()
            }
            syncAudioInputOnSessionQueue(forRecording: isRecording)
            guard !session.isRunning else { return }
            session.startRunning()
            publishSessionRunningState()
            logger.info("캡처 세션 시작")
        }
    }

    func stopSession() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.wantsSessionRunning = false
            if self.session.isRunning {
                self.session.stopRunning()
            }
            if !self.isRecording {
                // 오디오 세션을 비활성화하기 전에 AVCaptureDeviceInput(audio)을 먼저 분리해
                // 다음 탭 복귀 시 CoreAudio 입력 유닛이 무효 상태로 남지 않게 한다.
                self.detachAudioInputIfAttached()
                self.preRecordBuffer.clear(invalidateEncoder: true)
                self.writerQueue.async { [weak self] in
                    self?.overlayRenderer.invalidateCaches()
                }
            }
            self.deactivateAudioSessionOnStopIfAppropriate()
            self.publishSessionRunningState()
            self.logger.info("캡처 세션 중지")
        }
    }

    func startRecording() {
        guard !isRecording else { return }
        guard !isClosingFile else {
            startRequestedWhileClosing = true
            return
        }

        let deviceOrientation = UIDevice.current.orientation.isValidInterfaceOrientation
            ? UIDevice.current.orientation
            : .portrait
        let orientation = imageOrientation(for: deviceOrientation)
        let startLocation = locationManager?.currentLocation

        // 마이크 권한이 미결정 상태이면 먼저 요청하고, 거부되어도 영상 전용 녹화로 끊김 없이 진행한다.
        let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        if micStatus == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
                self?.beginRecordingPipeline(orientation: orientation, startLocation: startLocation)
            }
        } else {
            beginRecordingPipeline(orientation: orientation, startLocation: startLocation)
        }
    }

    private func beginRecordingPipeline(
        orientation: CGImagePropertyOrientation,
        startLocation: CLLocation?
    ) {
        sessionQueue.async { [weak self] in
            guard let self, !self.isRecording else { return }
            // 선녹화가 꺼져 있어 지연 연결 상태였던 마이크 입력을 녹화 시작 시점에 활성화한다.
            self.syncAudioInputOnSessionQueue(forRecording: true)
            let micAuth = Self.mapMicrophoneAuthorization(AVCaptureDevice.authorizationStatus(for: .audio))
            let hasAudioInput = (self.audioDeviceInput != nil)
                && self.session.inputs.contains(where: { $0 == self.audioDeviceInput })
                && !self.audioInputSuspended

            self.writerQueue.async { [weak self] in
                guard let self, !self.isRecording else { return }
                self.recordingOrientation = orientation
                self.currentPreviewOrientation = orientation

                let now = Date()
                let clockNow = CMClockGetTime(self.session.synchronizationClock ?? CMClockGetHostTimeClock())
                let recordingID = UUID()
                let staging = VideoRecordingStaging(root: FileStorage.videoEvidencePackageRoot)
                let stagedVideoURL = staging.mediaURL(recordingID)
                // 파일을 만들기 전에 등록해, 시작 직후 도는 복구가 이 파일을 건드리지 않게 한다.
                ActiveVideoRecordings.insert(recordingID)
                let recordingDimensions = self.rotatedDimensions(of: self.latestVideoDimensions, for: orientation)
                self.recordedVideoDimensions = recordingDimensions
                let avCodec: AVVideoCodecType = (self.currentCodec == .h264) ? .h264 : .hevc

                do {
                    var startedWithPassthrough = false
                    var flushedSpan: TimeInterval = 0
                    if self.preRecordBuffer.isEnabled {
                        let flushed = self.preRecordBuffer.flush()
                        if !flushed.video.isEmpty,
                           flushed.orientation == orientation,
                           flushed.dimensions.width == recordingDimensions.width,
                           flushed.dimensions.height == recordingDimensions.height,
                           let formatDescription = flushed.formatDescription {
                            try self.videoWriter.startWritingPassthrough(
                                to: stagedVideoURL,
                                videoFormatDescription: formatDescription,
                                includeAudio: hasAudioInput
                            )
                            self.videoWriter.appendPreRecordedBuffers(
                                video: flushed.video,
                                audio: flushed.audio
                            )
                            if let first = flushed.video.first, let last = flushed.video.last {
                                let firstSec = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(first))
                                let lastSec = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(last))
                                if firstSec.isFinite, lastSec.isFinite, lastSec >= firstSec {
                                    flushedSpan = lastSec - firstSec
                                }
                            }
                            startedWithPassthrough = true
                        }
                    } else {
                        self.preRecordBuffer.clear()
                    }
                    self.lastFlushedPreRollDuration = flushedSpan

                    if !startedWithPassthrough {
                        try self.videoWriter.startWriting(
                            to: stagedVideoURL,
                            width: Int(recordingDimensions.width),
                            height: Int(recordingDimensions.height),
                            codec: avCodec,
                            includeAudio: hasAudioInput
                        )
                    }

                    // 선녹화가 들어간 영상은 버튼을 누른 때보다 먼저 시작한다. 촬영 시각은 첫 프레임을 따른다.
                    let firstFrameDate = self.videoWriter.startTime.flatMap {
                        VideoCaptureStartClock.firstFrameDate(
                            now: now,
                            clockNow: clockNow,
                            firstFrameTime: $0,
                            maximumLead: 120
                        )
                    } ?? now.addingTimeInterval(-flushedSpan)
                    let metadata = VideoEvidenceCaptureMetadataV2.current(
                        deviceModel: self.cachedDeviceModelName,
                        systemVersion: self.cachedSystemVersion
                    )
                    try staging.writeJournal(
                        VideoRecordingJournal(
                            captureStartedAtUTC: Self.isoFormatter.string(from: firstFrameDate),
                            microphoneAuthorization: micAuth,
                            location: Self.makeClaimLocation(from: startLocation),
                            appVersion: metadata.appVersion,
                            appBuild: metadata.appBuild,
                            deviceModel: metadata.deviceModel,
                            systemVersion: metadata.systemVersion
                        ),
                        id: recordingID
                    )

                    self.activeRecordingID = recordingID
                    self.isRecordingPassthrough = startedWithPassthrough
                    self.recordingStartTime = now
                    self.elapsedTime = 0
                    self.isRecording = true

                    DispatchQueue.main.async { [weak self] in
                        self?.startTimer()
                    }
                    self.logger.info("녹화 시작: \(stagedVideoURL.lastPathComponent), passthrough=\(startedWithPassthrough)")
                } catch {
                    self.isRecordingPassthrough = false
                    self.logger.error("녹화 시작 실패: \(error.localizedDescription)")
                    let writer = self.videoWriter
                    Task.detached {
                        _ = await writer.finishWriting()
                        staging.remove(recordingID)
                        ActiveVideoRecordings.remove(recordingID)
                    }
                    self.publishSealState(.failed(.couldNotStart))
                    self.afterRecordingCleanup()
                }
            }
        }
    }

    func stopRecording() {
        startRequestedWhileClosing = false
        guard isRecording else { return }
        isClosingFile = true
        let finalDuration = elapsedTime
        isRecording = false
        publishSealState(.sealing)

        // 화면을 벗어나며 멈춘 경우에도 해시·서명을 마칠 시간을 요청한다. 모자라면 다음 실행 때 복구한다.
        let backgroundTask = BackgroundSealingTask()
        backgroundTask.begin()

        DispatchQueue.main.async { [weak self] in
            self?.stopTimer()
            self?.refreshPreviewOrientationFromDevice()
        }

        Task.detached(priority: .userInitiated) { [weak self] in
            defer { backgroundTask.end() }
            guard let self else { return }
            let recordingID: UUID? = await withCheckedContinuation { continuation in
                self.writerQueue.async {
                    self.isRecordingPassthrough = false
                    let id = self.activeRecordingID
                    self.activeRecordingID = nil
                    continuation.resume(returning: id)
                }
            }
            let finished = await self.videoWriter.finishWriting() != nil
            await MainActor.run {
                self.isClosingFile = false
                if self.startRequestedWhileClosing {
                    self.startRequestedWhileClosing = false
                    self.startRecording()
                }
            }
            guard let recordingID else {
                self.publishSealState(.failed(.nothingRecorded))
                self.afterRecordingCleanup()
                return
            }
            let staging = VideoRecordingStaging(root: FileStorage.videoEvidencePackageRoot)
            if !finished {
                self.logger.error("비디오 파일을 정상적으로 닫지 못함. 기록된 부분으로 봉인을 시도한다")
            }
            guard staging.hasMedia(recordingID) else {
                staging.remove(recordingID)
                ActiveVideoRecordings.remove(recordingID)
                self.publishSealState(.failed(.nothingRecorded))
                self.afterRecordingCleanup()
                return
            }

            let sealed = await VideoRecordingSealer(staging: staging).seal(recordingID)
            // 실패를 알리기 전에 풀어 둬야 복구 목록에 바로 나타난다.
            ActiveVideoRecordings.remove(recordingID)
            switch sealed {
            case let .success(output):
                await MainActor.run {
                    self.onVideoEvidenceCaptured?(output.packageDirectory, output.claim)
                    self.onRecordingFinished?(
                        output.packageDirectory.appendingPathComponent(output.claim.media.fileName),
                        output.packageDirectory.appendingPathComponent("claim.json"),
                        finalDuration,
                        output.claim.media.sha256
                    )
                }
                self.publishSealState(.saved)
            case let .failure(error):
                self.logger.error("영상 증거 V2 봉인 실패: \(String(describing: error))")
                self.publishSealState(.failed(.originalKept))
            }

            self.afterRecordingCleanup()
        }
    }

    private func publishSealState(_ state: VideoSealState) {
        DispatchQueue.main.async { [weak self] in self?.onSealStateChanged?(state) }
    }

    private func afterRecordingCleanup() {
        DispatchQueue.main.async { [weak self] in
            // 봉인하는 사이 새 녹화가 시작됐으면 그 녹화의 시각을 지우지 않는다.
            guard self?.isRecording == false else { return }
            self?.recordingStartTime = nil
            self?.elapsedTime = 0
        }
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.pendingQualityReconfigure {
                self.pendingQualityReconfigure = false
                self.applyVideoQualityOnSessionQueue(self.currentQuality, detailBoost: self.currentDetailBoost)
            }
            // 선녹화가 꺼져 있으면 녹화 종료 후 마이크 입력을 분리해 CarPlay·외부 오디오 간섭을 원천 차단한다.
            self.syncAudioInputOnSessionQueue(forRecording: false)
        }
    }

    /// Captures original JPEG bytes from the same AVCaptureSession used for video without altering video outputs.
    func capturePhoto(completion: ((Result<PhotoEvidenceCaptureResultV2, PhotoCaptureErrorV2>) -> Void)? = nil) {
        photoStateLock.lock()
        let accepted = !photoCaptureInFlight
        if accepted { photoCaptureInFlight = true }
        photoStateLock.unlock()
        guard accepted else {
            completion?(.failure(.busy))
            return
        }

        let callback = completion ?? onPhotoCaptured
        let captureTime = Date()
        let snapshotLocation = locationManager?.currentLocation
        sessionQueue.async { [weak self] in
            guard let self, let photoOutput = self.photoOutput, self.session.isRunning else {
                self?.finishPhotoCapture(.failure(.unavailable), callback: callback)
                return
            }
            self.pendingPhotoCapture = callback
            self.pendingPhotoCaptureTime = captureTime
            self.pendingPhotoLocation = snapshotLocation
            let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
            photoOutput.capturePhoto(with: settings, delegate: self)
        }
    }

    /// Captures a shutter-time location snapshot, then publishes only a verifier-approved evidence package.
    func capturePhotoEvidence(
        using pipeline: PhotoEvidenceCapturePipelineV2,
        completion: @escaping (PhotoEvidenceCapturePipelineResultV2) -> Void
    ) {
        let locationSnapshot = locationManager?.currentLocation
        capturePhoto { result in
            switch result {
            case let .success(photo):
                pipeline.capture(photo, location: locationSnapshot, completion: completion)
            case .failure(.busy):
                completion(.failure(.busy))
            case .failure:
                completion(.failure(.captureFailed))
            }
        }
    }

    func startSessionRefreshingConfiguration() {
        let deviceName = UIDevice.current.name
        let deviceModel = UIDevice.current.model
        let sysVersion = "iOS \(UIDevice.current.systemVersion)"
        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"

        cachedDeviceInfo = OverlayRenderer.DeviceInfo(model: deviceName, appVersion: appVersion)
        cachedDeviceModelName = deviceModel
        cachedSystemVersion = sysVersion

        startObservingOrientationChangesIfNeeded()
        refreshPreviewOrientationFromDevice()
        startObservingSessionEventsIfNeeded()

        let quality = SettingsViewModel.currentVideoQuality()
        let codec = SettingsViewModel.currentVideoCodec()
        let preRecordSeconds = SettingsViewModel.currentPreRecordDuration().rawValue
        let visibility = SettingsViewModel.currentOverlayVisibility()
        let detailBoost = SettingsViewModel.currentDetailBoost()

        applyLiveSettings(
            quality: quality,
            detailBoost: detailBoost,
            codec: codec,
            preRecordSeconds: preRecordSeconds,
            visibility: visibility
        )

        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.wantsSessionRunning = true
            if !self.isConfigured {
                self.setupSession()
            } else {
                if (self.configuredQuality != quality || self.configuredDetailBoost != detailBoost),
                   !self.isRecording {
                    self.applyVideoQualityOnSessionQueue(quality, detailBoost: detailBoost)
                }
                self.syncAudioInputOnSessionQueue(forRecording: self.isRecording)
            }
            if !self.session.isRunning {
                self.session.startRunning()
                self.logger.info("캡처 세션 시작")
            }
            self.publishSessionRunningState()
        }
    }

    func setZoom(_ factor: CGFloat) {
        let clamped = min(max(factor, minZoomFactor), maxZoomFactor)
        DispatchQueue.main.async {
            self.currentZoomFactor = clamped
        }
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoDeviceInput?.device else { return }
            do {
                try device.lockForConfiguration()
                device.ramp(toVideoZoomFactor: clamped, withRate: 8.0)
                device.unlockForConfiguration()
            } catch {
                self.logger.error("줌 설정 실패: \(error.localizedDescription)")
            }
        }
    }

    func setDisplayZoom(_ display: CGFloat) {
        setZoom(display * displayZoomDivisor)
    }

    func focusAndExpose(at point: CGPoint) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoDeviceInput?.device else { return }
            do {
                try device.lockForConfiguration()
                self.manualFocusOverrideActive = true

                if device.isFocusPointOfInterestSupported && device.isFocusModeSupported(.autoFocus) {
                    device.focusPointOfInterest = point
                    device.focusMode = .autoFocus
                }

                if device.isExposurePointOfInterestSupported && device.isExposureModeSupported(.autoExpose) {
                    device.exposurePointOfInterest = point
                    device.exposureMode = .autoExpose
                }

                device.unlockForConfiguration()

                self.sessionQueue.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                    self?.manualFocusOverrideActive = false
                    self?.resetFocusAndExposure(device: device)
                }
            } catch {
                self.logger.error("포커스/노출 설정 실패: \(error.localizedDescription)")
            }
        }
    }

    func toggleFlash(completion: ((Bool) -> Void)? = nil) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoDeviceInput?.device, device.hasTorch else {
                DispatchQueue.main.async { completion?(false) }
                return
            }
            var isOn = false
            do {
                try device.lockForConfiguration()
                device.torchMode = device.torchMode == .on ? .off : .on
                isOn = (device.torchMode == .on)
                device.unlockForConfiguration()
            } catch {
                self.logger.error("플래시 토글 실패: \(error.localizedDescription)")
            }
            DispatchQueue.main.async { completion?(isOn) }
        }
    }

    // MARK: - Settings Live Sync

    private func handleSettingsDidChange() {
        let quality = SettingsViewModel.currentVideoQuality()
        let codec = SettingsViewModel.currentVideoCodec()
        let preRecordSeconds = SettingsViewModel.currentPreRecordDuration().rawValue
        let visibility = SettingsViewModel.currentOverlayVisibility()
        let detailBoost = SettingsViewModel.currentDetailBoost()

        applyLiveSettings(
            quality: quality,
            detailBoost: detailBoost,
            codec: codec,
            preRecordSeconds: preRecordSeconds,
            visibility: visibility
        )

        if preRecordSeconds > 0, AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
                self?.sessionQueue.async {
                    guard let self else { return }
                    self.syncAudioInputOnSessionQueue(forRecording: self.isRecording)
                }
            }
        }

        sessionQueue.async { [weak self] in
            guard let self, self.isConfigured else { return }
            if self.configuredQuality != quality || self.configuredDetailBoost != detailBoost {
                if self.isRecording {
                    self.pendingQualityReconfigure = true
                } else {
                    self.applyVideoQualityOnSessionQueue(quality, detailBoost: detailBoost)
                }
            }
            self.syncAudioInputOnSessionQueue(forRecording: self.isRecording)
        }
    }

    private func applyLiveSettings(
        quality: SettingsViewModel.VideoQuality,
        detailBoost: Bool,
        codec: SettingsViewModel.VideoCodec,
        preRecordSeconds: Int,
        visibility: OverlayVisibility
    ) {
        let avCodec: AVVideoCodecType = (codec == .h264) ? .h264 : .hevc
        let fps = detailBoost ? 60 : quality.targetFrameRate
        // sessionQueue에서 즉시 preRecordBuffer.isEnabled를 일관되게 읽도록 스레드 안전 메서드는 동기 반영한다.
        preRecordBuffer.updateConfiguration(codec: avCodec, frameRate: fps)
        preRecordBuffer.updateDuration(TimeInterval(preRecordSeconds))
        writerQueue.async { [weak self] in
            guard let self else { return }
            self.currentQuality = quality
            self.currentDetailBoost = detailBoost
            self.currentCodec = codec
            self.overlayVisibility = visibility
        }
    }

    // MARK: - Private Session Setup

    private func selectBackCameraDevice() -> AVCaptureDevice? {
        if let triple = AVCaptureDevice.default(.builtInTripleCamera, for: .video, position: .back) {
            return triple
        }
        if let dualWide = AVCaptureDevice.default(.builtInDualWideCamera, for: .video, position: .back) {
            return dualWide
        }
        return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
    }

    private func setupSession() {
        guard !isConfigured else { return }
        // 자동 구성을 끄고 필요할 때만 직접 CarPlay 친화적인 오디오 세션을 활성화한다.
        session.automaticallyConfiguresApplicationAudioSession = false

        session.beginConfiguration()

        for input in session.inputs {
            session.removeInput(input)
        }
        for output in session.outputs {
            session.removeOutput(output)
        }

        session.sessionPreset = .hd1920x1080

        guard let videoDevice = selectBackCameraDevice() else {
            logger.error("후면 카메라를 찾을 수 없음")
            session.commitConfiguration()
            return
        }

        let divisor: CGFloat = {
            switch videoDevice.deviceType {
            case .builtInTripleCamera, .builtInDualWideCamera:
                return videoDevice.virtualDeviceSwitchOverVideoZoomFactors.first?.doubleValue ?? 2.0
            default:
                return 1.0
            }
        }()

        do {
            let videoInput = try AVCaptureDeviceInput(device: videoDevice)
            if session.canAddInput(videoInput) {
                session.addInput(videoInput)
                videoDeviceInput = videoInput
            }
        } catch {
            logger.error("비디오 입력 추가 실패: \(error.localizedDescription)")
            session.commitConfiguration()
            return
        }

        do {
            try videoDevice.lockForConfiguration()
            videoDevice.videoZoomFactor = max(divisor, videoDevice.minAvailableVideoZoomFactor)
            videoDevice.unlockForConfiguration()
        } catch {
            logger.warning("초기 줌 설정 실패: \(error.localizedDescription)")
        }

        let vOutput = AVCaptureVideoDataOutput()
        vOutput.setSampleBufferDelegate(self, queue: writerQueue)
        vOutput.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ]
        vOutput.alwaysDiscardsLateVideoFrames = true

        if session.canAddOutput(vOutput) {
            session.addOutput(vOutput)
            videoDataOutput = vOutput
        }

        if let connection = vOutput.connection(with: .video),
           connection.isVideoRotationAngleSupported(90) {
            connection.videoRotationAngle = 90
        }

        let aOutput = AVCaptureAudioDataOutput()
        aOutput.setSampleBufferDelegate(self, queue: writerQueue)
        if session.canAddOutput(aOutput) {
            session.addOutput(aOutput)
            audioDataOutput = aOutput
        }

        let pOutput = AVCapturePhotoOutput()
        if session.canAddOutput(pOutput) {
            session.addOutput(pOutput)
            photoOutput = pOutput
        } else {
            photoOutput = nil
            logger.error("사진 출력 추가 실패")
        }

        if let connection = vOutput.connection(with: .video),
           connection.isVideoStabilizationSupported {
            connection.preferredVideoStabilizationMode = .cinematic
        }

        if let device = videoDeviceInput?.device {
            do {
                try device.lockForConfiguration()
                if device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusMode = .continuousAutoFocus
                }
                if device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposureMode = .continuousAutoExposure
                }
                device.unlockForConfiguration()
            } catch {
                logger.warning("자동 포커스/노출 설정 실패: \(error.localizedDescription)")
            }
        }

        session.commitConfiguration()
        isConfigured = true

        let targetQuality = SettingsViewModel.currentVideoQuality()
        let targetDetailBoost = SettingsViewModel.currentDetailBoost()
        applyVideoQualityOnSessionQueue(targetQuality, detailBoost: targetDetailBoost)

        // 선녹화가 켜져 있을 때만 오디오 입력을 즉시 붙이고, 꺼져 있으면 프리뷰 중 마이크와 오디오 세션을 건드리지 않는다.
        if preRecordBuffer.isEnabled, AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
                self?.sessionQueue.async {
                    guard let self else { return }
                    self.syncAudioInputOnSessionQueue(forRecording: self.isRecording)
                }
            }
        } else {
            syncAudioInputOnSessionQueue(forRecording: isRecording)
        }

        DispatchQueue.main.async { [weak self] in
            guard let self, let device = videoDeviceInput?.device else { return }
            self.displayZoomDivisor = divisor
            self.minZoomFactor = device.minAvailableVideoZoomFactor
            self.maxZoomFactor = min(device.maxAvailableVideoZoomFactor, divisor * 5.0)
            self.currentZoomFactor = device.videoZoomFactor
            self.lockPreviewToPortrait()
        }
        logger.info("캡처 세션 구성 완료")
    }

    private func applyVideoQualityOnSessionQueue(
        _ quality: SettingsViewModel.VideoQuality,
        detailBoost: Bool
    ) {
        guard let device = videoDeviceInput?.device else { return }

        session.beginConfiguration()
        if detailBoost {
            // Layer 1 미세 동작/번호판 디테일 부스트: 60fps 포맷을 우선 선택하고 야간 번호판 하이라이트 클리핑을 억제한다.
            if quality == .uhd4K30, session.canSetSessionPreset(.hd4K3840x2160) {
                session.sessionPreset = .hd4K3840x2160
                configureFrameRate(on: device, targetFPS: 60, targetWidth: 3840, targetHeight: 2160, fallbackTo30: true)
            } else {
                if session.canSetSessionPreset(.hd1920x1080) {
                    session.sessionPreset = .hd1920x1080
                }
                configureFrameRate(on: device, targetFPS: 60, targetWidth: 1920, targetHeight: 1080, fallbackTo30: true)
            }
        } else {
            switch quality {
            case .uhd4K30:
                if session.canSetSessionPreset(.hd4K3840x2160) {
                    session.sessionPreset = .hd4K3840x2160
                } else if session.canSetSessionPreset(.hd1920x1080) {
                    session.sessionPreset = .hd1920x1080
                }
                configureFrameRate(on: device, targetFPS: 30, targetWidth: nil, targetHeight: nil, fallbackTo30: false)
            case .hd1080p60:
                if session.canSetSessionPreset(.hd1920x1080) {
                    session.sessionPreset = .hd1920x1080
                }
                configureFrameRate(on: device, targetFPS: 60, targetWidth: 1920, targetHeight: 1080, fallbackTo30: true)
            case .hd1080p30:
                if session.canSetSessionPreset(.hd1920x1080) {
                    session.sessionPreset = .hd1920x1080
                }
                configureFrameRate(on: device, targetFPS: 30, targetWidth: nil, targetHeight: nil, fallbackTo30: false)
            }
        }

        if let vOutput = videoDataOutput,
           let connection = vOutput.connection(with: .video),
           connection.isVideoRotationAngleSupported(90) {
            connection.videoRotationAngle = 90
        }
        session.commitConfiguration()
        applyDetailBoostOpticsOnDevice(device, enabled: detailBoost)
        configuredQuality = quality
        configuredDetailBoost = detailBoost

        writerQueue.async { [weak self] in
            self?.overlayRenderer.invalidateCaches()
            self?.preRecordBuffer.clear(invalidateEncoder: true)
        }
    }

    private func applyDetailBoostOpticsOnDevice(_ device: AVCaptureDevice, enabled: Bool) {
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }

            let desiredBias: Float = enabled ? -0.35 : 0.0
            let clampedBias = min(max(desiredBias, device.minExposureTargetBias), device.maxExposureTargetBias)
            device.setExposureTargetBias(clampedBias, completionHandler: nil)

            if !manualFocusOverrideActive {
                let targetPOI = enabled ? CGPoint(x: 0.5, y: 0.58) : CGPoint(x: 0.5, y: 0.5)
                if device.isFocusPointOfInterestSupported && device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusPointOfInterest = targetPOI
                    device.focusMode = .continuousAutoFocus
                }
                if device.isExposurePointOfInterestSupported && device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposurePointOfInterest = targetPOI
                    device.exposureMode = .continuousAutoExposure
                }
            }
        } catch {
            logger.warning("디테일 부스트 노출/초점 바이어스 설정 실패: \(error.localizedDescription)")
        }
    }

    private func configureFrameRate(
        on device: AVCaptureDevice,
        targetFPS: Int,
        targetWidth: Int32?,
        targetHeight: Int32?,
        fallbackTo30: Bool
    ) {
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }

            if let targetWidth, let targetHeight, targetFPS >= 60 {
                let currentSubType = CMFormatDescriptionGetMediaSubType(device.activeFormat.formatDescription)
                let matchingFormats = device.formats.filter { format in
                    let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
                    let supportsFPS = format.videoSupportedFrameRateRanges.contains {
                        $0.maxFrameRate >= Double(targetFPS) - 0.1
                    }
                    return dims.width == targetWidth && dims.height == targetHeight && supportsFPS
                }
                if let preferred = matchingFormats.first(where: {
                    CMFormatDescriptionGetMediaSubType($0.formatDescription) == currentSubType
                }) ?? matchingFormats.first {
                    device.activeFormat = preferred
                }
            }

            let desiredFPS = Double(targetFPS)
            if device.activeFormat.videoSupportedFrameRateRanges.contains(where: {
                $0.minFrameRate <= desiredFPS && $0.maxFrameRate >= desiredFPS - 0.1
            }) {
                let duration = CMTime(value: 1, timescale: CMTimeScale(targetFPS))
                device.activeVideoMinFrameDuration = duration
                device.activeVideoMaxFrameDuration = duration
            } else if fallbackTo30,
                      device.activeFormat.videoSupportedFrameRateRanges.contains(where: {
                          $0.minFrameRate <= 30.0 && $0.maxFrameRate >= 29.9
                      }) {
                let duration = CMTime(value: 1, timescale: 30)
                device.activeVideoMinFrameDuration = duration
                device.activeVideoMaxFrameDuration = duration
            }
        } catch {
            logger.warning("프레임률 구성 실패: \(error.localizedDescription)")
        }
    }

    // MARK: - 오디오 세션·지연 마이크 연결·인터럽션 복구

    /// 선녹화 또는 실제 녹화가 필요할 때만 오디오 입력과 CarPlay 공존형 `AVAudioSession`을 활성화한다.
    private func syncAudioInputOnSessionQueue(forRecording recordingIntent: Bool) {
        let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        let needsAudio = CaptureSessionRecoveryPolicy.shouldActivateAudioCapture(
            isRecording: recordingIntent || isRecording,
            preRecordEnabled: preRecordBuffer.isEnabled,
            microphoneAuthorization: micStatus
        )

        if needsAudio {
            guard !audioInputSuspended else { return }
            configureAudioSessionAndActivate()
            attachAudioInputIfNeeded()
        } else if !isRecording && !recordingIntent {
            detachAudioInputIfAttached()
            deactivateAudioSessionOnStopIfAppropriate()
        }
    }

    private func attachAudioInputIfNeeded() {
        if let existing = audioDeviceInput, session.inputs.contains(existing) {
            return
        }
        guard let audioDevice = AVCaptureDevice.default(for: .audio) else { return }
        do {
            let input = try AVCaptureDeviceInput(device: audioDevice)
            session.beginConfiguration()
            if session.canAddInput(input) {
                session.addInput(input)
                audioDeviceInput = input
                audioInputSuspended = false
                logger.info("지연 오디오 입력 연결 완료")
            }
            session.commitConfiguration()
        } catch {
            logger.warning("지연 오디오 입력 연결 실패: \(error.localizedDescription)")
        }
    }

    private func detachAudioInputIfAttached() {
        guard let existing = audioDeviceInput, session.inputs.contains(existing) else { return }
        session.beginConfiguration()
        session.removeInput(existing)
        session.commitConfiguration()
        audioDeviceInput = nil
        audioInputSuspended = false
        logger.info("유휴 상태에서 오디오 입력 분리")
    }

    // 차량·다른 앱의 오디오와 공존하도록 섞임을 허용한다.
    // CarPlay 연결 시 `.defaultToSpeaker`를 빼고 `.default` 모드를 쓰며, `setActive(true)` 전에 내장 마이크를 먼저 지정한다.
    private func configureAudioSessionAndActivate() {
        let audioSession = AVAudioSession.sharedInstance()
        let outputs = audioSession.currentRoute.outputs.map(\.portType)
        let options = CaptureSessionRecoveryPolicy.audioSessionOptions(currentOutputs: outputs)
        let mode = CaptureSessionRecoveryPolicy.audioSessionMode(currentOutputs: outputs)

        do {
            try audioSession.setCategory(.playAndRecord, mode: mode, options: options)
            applyPreferredMicrophone()
            if !didActivateAudioSession {
                try audioSession.setActive(true)
                didActivateAudioSession = true
            }
            applyPreferredMicrophone()
        } catch {
            logger.warning("오디오 세션 구성 실패: \(error.localizedDescription)")
        }
    }

    private func deactivateAudioSessionOnStopIfAppropriate() {
        let audioSession = AVAudioSession.sharedInstance()
        guard CaptureSessionRecoveryPolicy.shouldDeactivateAudioSessionOnStop(
            didActivateAudioSession: didActivateAudioSession,
            isOtherAudioPlaying: audioSession.isOtherAudioPlaying,
            secondaryAudioShouldBeSilencedHint: audioSession.secondaryAudioShouldBeSilencedHint
        ) else {
            return
        }
        do {
            try audioSession.setActive(false, options: [.notifyOthersOnDeactivation])
            didActivateAudioSession = false
        } catch {
            // 녹화 종료 직후 리소스가 아직 해제 중일 수 있으므로 조용히 넘긴다.
            didActivateAudioSession = false
        }
    }

    private func applyPreferredMicrophone() {
        let audioSession = AVAudioSession.sharedInstance()
        let available = audioSession.availableInputs ?? []
        guard CaptureSessionRecoveryPolicy.shouldPreferBuiltInMicrophone(
            currentInputs: audioSession.currentRoute.inputs.map(\.portType),
            availableInputs: available.map(\.portType)
        ), let builtInMic = available.first(where: { $0.portType == .builtInMic }) else { return }
        do {
            try audioSession.setPreferredInput(builtInMic)
            logger.info("오디오 입력을 내장 마이크로 전환")
        } catch {
            logger.warning("내장 마이크 전환 실패: \(error.localizedDescription)")
        }
    }

    private func startObservingSessionEventsIfNeeded() {
        guard sessionEventObservers.isEmpty else { return }
        let center = NotificationCenter.default
        sessionEventObservers = [
            center.addObserver(
                forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: nil
            ) { [weak self] in self?.handleSessionInterruption($0) },
            center.addObserver(
                forName: AVCaptureSession.interruptionEndedNotification, object: session, queue: nil
            ) { [weak self] _ in self?.recoverSession(reason: "인터럽션 종료") },
            center.addObserver(
                forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil
            ) { [weak self] in self?.handleSessionRuntimeError($0) },
            center.addObserver(
                forName: AVAudioSession.interruptionNotification, object: nil, queue: nil
            ) { [weak self] in self?.handleAudioSessionInterruption($0) },
            center.addObserver(
                forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil
            ) { [weak self] in self?.handleAudioRouteChange($0) },
            center.addObserver(
                forName: UIApplication.didBecomeActiveNotification, object: nil, queue: nil
            ) { [weak self] _ in self?.recoverSession(reason: "앱 활성화") },
            center.addObserver(
                forName: UIDevice.orientationDidChangeNotification, object: nil, queue: nil
            ) { [weak self] _ in self?.refreshPreviewOrientationFromDevice() },
            center.addObserver(
                forName: .provikaSettingsDidChange, object: nil, queue: nil
            ) { [weak self] _ in self?.handleSettingsDidChange() }
        ]
    }

    private func handleSessionInterruption(_ notification: Notification) {
        let rawReason = notification.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int
        let reason = rawReason.flatMap(AVCaptureSession.InterruptionReason.init(rawValue:))
        logger.warning("캡처 세션 인터럽션: reason=\(rawReason ?? -1)")

        sessionQueue.async { [weak self] in
            guard let self else { return }
            if CaptureSessionRecoveryPolicy.response(to: reason) == .suspendAudioInput {
                suspendAudioInput()
            }
            publishSessionRunningState()
        }
    }

    private func handleSessionRuntimeError(_ notification: Notification) {
        let error = notification.userInfo?[AVCaptureSessionErrorKey] as? AVError
        logger.error("캡처 세션 런타임 오류: \(error?.localizedDescription ?? "unknown")")

        sessionQueue.async { [weak self] in
            guard let self else { return }
            defer { publishSessionRunningState() }
            guard wantsSessionRunning, !session.isRunning else { return }
            let now = Date()
            guard CaptureSessionRecoveryPolicy.shouldRestartAfterRuntimeError(
                lastRestart: lastRuntimeErrorRestart, now: now
            ) else { return }
            lastRuntimeErrorRestart = now
            if error?.code == .mediaServicesWereReset {
                didActivateAudioSession = false
                syncAudioInputOnSessionQueue(forRecording: isRecording)
            }
            session.startRunning()
            logger.info("런타임 오류 후 캡처 세션 재시작")
        }
    }

    private func handleAudioSessionInterruption(_ notification: Notification) {
        guard let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              AVAudioSession.InterruptionType(rawValue: rawType) == .ended else { return }
        recoverSession(reason: "오디오 인터럽션 종료")
    }

    private func handleAudioRouteChange(_ notification: Notification) {
        let rawReason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
        let reason = rawReason.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
        guard CaptureSessionRecoveryPolicy.shouldReapplyPreferredInput(after: reason) else { return }
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.didActivateAudioSession {
                self.configureAudioSessionAndActivate()
            } else {
                self.applyPreferredMicrophone()
            }
        }
    }

    private func suspendAudioInput() {
        guard let audioDeviceInput, session.inputs.contains(audioDeviceInput) else { return }
        session.beginConfiguration()
        session.removeInput(audioDeviceInput)
        session.commitConfiguration()
        audioInputSuspended = true
        logger.warning("오디오 입력 일시 분리 — 영상만 계속 캡처")
        if wantsSessionRunning, !session.isRunning {
            session.startRunning()
        }
    }

    private func restoreAudioInputIfNeeded() {
        guard audioInputSuspended else { return }
        audioInputSuspended = false
        syncAudioInputOnSessionQueue(forRecording: isRecording)
    }

    private func recoverSession(reason: String) {
        sessionQueue.async { [weak self] in
            guard let self, wantsSessionRunning else { return }
            restoreAudioInputIfNeeded()
            if !session.isRunning {
                session.startRunning()
                logger.info("캡처 세션 재개: \(reason)")
            }
            publishSessionRunningState()
        }
    }

    private func publishSessionRunningState() {
        let running = session.isRunning
        DispatchQueue.main.async { [weak self] in
            self?.isSessionRunning = running
        }
    }

    private func startObservingOrientationChangesIfNeeded() {
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
    }

    private func refreshPreviewOrientationFromDevice() {
        let deviceOrientation = UIDevice.current.orientation
        guard deviceOrientation.isValidInterfaceOrientation else { return }
        let mapped = imageOrientation(for: deviceOrientation)
        writerQueue.async { [weak self] in
            guard let self else { return }
            self.currentPreviewOrientation = mapped
            if !self.isRecording {
                self.preRecordBuffer.updateOrientationIfIdle(mapped)
            }
        }
    }

    private func lockPreviewToPortrait() {
        guard let connection = previewLayer?.connection,
              connection.isVideoRotationAngleSupported(90) else { return }
        if connection.videoRotationAngle != 90 {
            connection.videoRotationAngle = 90
        }
    }

    private func imageOrientation(for orientation: UIDeviceOrientation) -> CGImagePropertyOrientation {
        switch orientation {
        case .portrait:
            return .up
        case .portraitUpsideDown:
            return .down
        case .landscapeLeft:
            return .right
        case .landscapeRight:
            return .left
        default:
            return .up
        }
    }

    private func rotatedDimensions(
        of base: CMVideoDimensions,
        for orientation: CGImagePropertyOrientation
    ) -> CMVideoDimensions {
        let width = base.width > 0 ? base.width : 1080
        let height = base.height > 0 ? base.height : 1920
        let swapWH = (orientation == .left || orientation == .right
            || orientation == .leftMirrored || orientation == .rightMirrored)
        return swapWH
            ? CMVideoDimensions(width: height, height: width)
            : CMVideoDimensions(width: width, height: height)
    }

    private func resetFocusAndExposure(device: AVCaptureDevice) {
        let boost = currentDetailBoost
        let targetPOI = boost ? CGPoint(x: 0.5, y: 0.58) : CGPoint(x: 0.5, y: 0.5)
        do {
            try device.lockForConfiguration()
            if device.isFocusModeSupported(.continuousAutoFocus) {
                if device.isFocusPointOfInterestSupported {
                    device.focusPointOfInterest = targetPOI
                }
                device.focusMode = .continuousAutoFocus
            }
            if device.isExposureModeSupported(.continuousAutoExposure) {
                if device.isExposurePointOfInterestSupported {
                    device.exposurePointOfInterest = targetPOI
                }
                device.exposureMode = .continuousAutoExposure
            }
            device.unlockForConfiguration()
        } catch {
            logger.warning("포커스/노출 리셋 실패: \(error.localizedDescription)")
        }
    }

    private func startTimer() {
        recordingTimer?.invalidate()
        recordingTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self, let start = recordingStartTime else { return }
            self.elapsedTime = Date().timeIntervalSince(start)
        }
    }

    private func stopTimer() {
        recordingTimer?.invalidate()
        recordingTimer = nil
    }

    static func mapMicrophoneAuthorization(_ status: AVAuthorizationStatus) -> VideoMicrophoneAuthorization {
        switch status {
        case .authorized: return .authorized
        case .denied: return .denied
        case .restricted: return .restricted
        case .notDetermined: return .notDetermined
        @unknown default: return .denied
        }
    }

    static func makeClaimLocation(from location: CLLocation?) -> PhotoEvidenceClaimV2.Location? {
        guard let location, location.horizontalAccuracy >= 0 else { return nil }
        return PhotoEvidenceClaimV2.Location(
            lat: location.coordinate.latitude,
            lng: location.coordinate.longitude,
            horizontalAccuracyMeters: location.horizontalAccuracy,
            altitudeMeters: location.verticalAccuracy >= 0 ? location.altitude : nil,
            verticalAccuracyMeters: location.verticalAccuracy >= 0 ? location.verticalAccuracy : nil,
            headingDegrees: location.course >= 0 ? location.course : nil,
            speedMetersPerSecond: location.speed >= 0 ? location.speed : nil
        )
    }
}

/// 정지 뒤 봉인이 끝날 때까지 백그라운드 실행 시간을 붙잡아 둔다.
private final class BackgroundSealingTask: @unchecked Sendable {
    private let lock = NSLock()
    private var identifier: UIBackgroundTaskIdentifier = .invalid

    func begin() {
        let started = UIApplication.shared.beginBackgroundTask(withName: "provika.seal-video") { [weak self] in
            self?.end()
        }
        lock.lock()
        identifier = started
        lock.unlock()
    }

    func end() {
        lock.lock()
        let current = identifier
        identifier = .invalid
        lock.unlock()
        guard current != .invalid else { return }
        UIApplication.shared.endBackgroundTask(current)
    }
}

// MARK: - AVCapturePhotoCaptureDelegate

extension CaptureService: AVCapturePhotoCaptureDelegate {
    func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishProcessingPhoto photo: AVCapturePhoto,
        error: Error?
    ) {
        let callback = pendingPhotoCapture
        let capturedAt = pendingPhotoCaptureTime ?? Date()
        let capturedLocation = pendingPhotoLocation
        pendingPhotoCapture = nil
        pendingPhotoCaptureTime = nil
        pendingPhotoLocation = nil

        guard error == nil else {
            finishPhotoCapture(.failure(.captureFailed), callback: callback)
            return
        }
        guard let rawFileData = photo.fileDataRepresentation() else {
            finishPhotoCapture(.failure(.noFileData), callback: callback)
            return
        }

        let visibilitySnapshot = SettingsViewModel.currentOverlayVisibility()
        let deviceSnapshot = cachedDeviceInfo
        var finalData = rawFileData
        var finalWidth: Int?
        var finalHeight: Int?

        if visibilitySnapshot.isAnyEnabled,
           let burned = overlayRenderer.renderPhotoJPEG(
               fileData: rawFileData,
               location: capturedLocation,
               deviceInfo: deviceSnapshot,
               timestamp: capturedAt,
               visibility: visibilitySnapshot
           ) {
            finalData = burned.data
            finalWidth = burned.width
            finalHeight = burned.height
        }

        if finalWidth == nil || finalHeight == nil {
            guard let source = CGImageSourceCreateWithData(finalData as CFData, nil),
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
                  let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
                  width > 0, height > 0 else {
                finishPhotoCapture(.failure(.malformedFileData), callback: callback)
                return
            }
            finalWidth = width
            finalHeight = height
        }

        guard let width = finalWidth, let height = finalHeight, width > 0, height > 0 else {
            finishPhotoCapture(.failure(.malformedFileData), callback: callback)
            return
        }

        finishPhotoCapture(
            .success(.init(
                fileData: finalData,
                pixelWidth: width,
                pixelHeight: height,
                mediaType: "image/jpeg",
                capturedAt: capturedAt
            )),
            callback: callback
        )
    }

    private func finishPhotoCapture(
        _ result: Result<PhotoEvidenceCaptureResultV2, PhotoCaptureErrorV2>,
        callback: ((Result<PhotoEvidenceCaptureResultV2, PhotoCaptureErrorV2>) -> Void)?
    ) {
        photoStateLock.lock()
        photoCaptureInFlight = false
        photoStateLock.unlock()
        DispatchQueue.main.async { callback?(result) }
    }
}

// MARK: - AVCaptureVideoDataOutputSampleBufferDelegate & AVCaptureAudioDataOutputSampleBufferDelegate

extension CaptureService: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        if output is AVCaptureVideoDataOutput {
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

            if !isRecording {
                latestVideoDimensions = CMVideoDimensions(
                    width: Int32(CVPixelBufferGetWidth(pixelBuffer)),
                    height: Int32(CVPixelBufferGetHeight(pixelBuffer))
                )
            }

            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            let ptsSeconds = CMTimeGetSeconds(pts)
            if ptsSeconds.isFinite {
                let recOffset: Double? = isRecording
                    ? max(0, lastFlushedPreRollDuration + elapsedTime)
                    : nil
                onVideoFrameForVision?(pixelBuffer, ptsSeconds, recOffset, isRecording)
            }

            let preRecordEnabled = preRecordBuffer.isEnabled
            guard isRecording || preRecordEnabled else { return }

            let orientation: CGImagePropertyOrientation = isRecording
                ? recordingOrientation
                : currentPreviewOrientation

            let currentLocation = locationManager?.currentLocation
            guard let renderedBuffer = overlayRenderer.render(
                pixelBuffer: pixelBuffer,
                location: currentLocation,
                deviceInfo: cachedDeviceInfo,
                orientation: orientation,
                visibility: overlayVisibility
            ) else { return }

            let presentationTime = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            if isRecording {
                if isRecordingPassthrough {
                    if let encoded = preRecordBuffer.encodeLiveFrame(
                        time: presentationTime,
                        renderedBuffer: renderedBuffer,
                        orientation: orientation
                    ) {
                        videoWriter.appendEncodedVideoBuffer(encoded)
                    }
                } else {
                    videoWriter.appendVideoBuffer(renderedBuffer, at: presentationTime)
                }
            } else {
                preRecordBuffer.appendVideo(
                    time: presentationTime,
                    renderedBuffer: renderedBuffer,
                    orientation: orientation
                )
            }
        } else if output is AVCaptureAudioDataOutput {
            if isRecording {
                videoWriter.appendAudioBuffer(sampleBuffer)
            } else if preRecordBuffer.isEnabled {
                preRecordBuffer.appendAudio(sampleBuffer: sampleBuffer)
            }
        }
    }
}
