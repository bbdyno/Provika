//
//  CameraViewModel.swift
//  Provika
//
//  Created by bbdyno on 4/16/26.
//

import AVFoundation
import ImageIO
import SwiftData
import UIKit
import os

@Observable
@MainActor
final class CameraViewModel {
    static let lowStorageThresholdBytes: Int64 = 512 * 1024 * 1024
    static let oledDimmingTimeoutSeconds: TimeInterval = 30.0
    static let autoStopDurationSeconds: TimeInterval = 15.0

    var isFlashOn = false
    var cameraPermissionGranted = false

    // 스마트 블랙박스 UX 상태
    var keepScreenOnEnabled = SettingsViewModel.currentKeepScreenOn()
    var oledDimmingEnabled = SettingsViewModel.currentOledDimming()
    var detailBoostEnabled = SettingsViewModel.currentDetailBoost()
    var autoPlateDetectionEnabled = SettingsViewModel.currentAutoPlateDetection()
    var autoViolationRecordingEnabled = SettingsViewModel.currentAutoViolationRecording()
    var impactSensitivity = SettingsViewModel.currentImpactSensitivity()

    var isOledDimmed = false
    var isLowStorage = false
    var isThermalThrottled = false
    var liveDetectedPlate: String?
    var bookmarkFeedbackVisible = false
    var sentinelTriggerBanner: String?
    private(set) var sealState: VideoSealState = .idle

    let captureService = CaptureService()
    let autoSentinelService = AutoSentinelService()

    // captureService가 @Observable이므로 SwiftUI는 아래 computed 프로퍼티 의존성을 그대로 추적한다.
    var isRecording: Bool { captureService.isRecording }
    var elapsedTime: TimeInterval { captureService.elapsedTime }
    var preRollSeconds: Int { captureService.preRollSeconds }

    private let logger = Logger(subsystem: "com.bbdyno.app.provika", category: "CameraVM")
    private var locationManager: LocationManager?
    private var modelContext: ModelContext?
    private var isConfigured = false
    private var isTabSessionActive = false
    private var isCameraScreenActive = false
    private var lastUserInteractionAt = Date()
    private var pendingBookmarks: [EvidenceAssistMetadata.Bookmark] = []
    @ObservationIgnored
    private nonisolated(unsafe) var dashcamMonitorTimer: Timer?
    private var plateClearTask: Task<Void, Never>?
    private var bookmarkFeedbackTask: Task<Void, Never>?
    private var sentinelBannerTask: Task<Void, Never>?
    private var autoStopRecordingTask: Task<Void, Never>?
    private var sealStateResetTask: Task<Void, Never>?
    @ObservationIgnored private let recordingActivity = RecordingActivityController()
    @ObservationIgnored
    private nonisolated(unsafe) var settingsObserver: NSObjectProtocol?

    private(set) var photoEvidenceCoordinator: PhotoEvidenceVerticalSliceCoordinator?
    private(set) var activeAppPhysicalCaptureControl: ActiveAppPhysicalCaptureControl?

    deinit {
        if let settingsObserver {
            NotificationCenter.default.removeObserver(settingsObserver)
        }
        dashcamMonitorTimer?.invalidate()
    }

    func configure(locationManager: LocationManager, modelContext: ModelContext, photoEvidencePackageRoot: URL) {
        guard !isConfigured else { return }
        isConfigured = true

        self.locationManager = locationManager
        self.modelContext = modelContext
        captureService.locationManager = locationManager

        captureService.onVideoEvidenceCaptured = { [weak self] packageDirectory, claim in
            self?.persistVideoEvidenceRecord(packageDirectory: packageDirectory, claim: claim)
        }

        captureService.onSealStateChanged = { [weak self] state in
            MainActor.assumeIsolated { self?.handleSealStateChange(state) }
        }

        let sentinel = autoSentinelService
        captureService.onVideoFrameForVision = { pixelBuffer, pts, recOffset, recording in
            sentinel.sampleFrameNonBlocking(
                pixelBuffer,
                presentationTimestamp: pts,
                recordingOffsetSeconds: recOffset,
                isRecording: recording
            )
        }

        autoSentinelService.onPlateCandidateDetected = { [weak self] candidate in
            self?.handleDetectedPlateCandidate(candidate)
        }
        autoSentinelService.onAutoRecordingTriggered = { [weak self] reason in
            self?.handleAutoSentinelTrigger(reason)
        }
        autoSentinelService.onThermalThrottleChanged = { [weak self] throttled in
            self?.isThermalThrottled = throttled
        }

        let pipeline = PhotoEvidenceCapturePipelineV2(rootDirectory: photoEvidencePackageRoot)
        photoEvidenceCoordinator = PhotoEvidenceVerticalSliceCoordinator(
            capture: { [weak self] completion in
                guard let self else { return }
                self.captureService.capturePhotoEvidence(using: pipeline) { outcome in
                    Task { @MainActor [weak self] in
                        completion(outcome)
                        if case let .success(packageDirectory, claim) = outcome {
                            self?.persistPhotoAssistMetadataIfNeeded(packageDirectory: packageDirectory, claim: claim)
                        }
                    }
                }
            },
            persist: { claim, packageDirectory in
                try PhotoEvidenceVerticalSliceCoordinator.persistRecord(
                    claim: claim,
                    packageDirectory: packageDirectory,
                    modelContext: modelContext
                )
            }
        )

        let physicalControl = ActiveAppPhysicalCaptureControl(
            isBusy: { [weak self] in self?.photoEvidenceCoordinator?.state == .capturing },
            isRecordingConfirmed: { [weak self] in self?.isRecording == true },
            capturePhoto: { [weak self] in self?.capturePhotoDirect() },
            startVideo: { [weak self] in self?.startRecording() },
            stopVideo: { [weak self] in self?.stopRecording() }
        )
        activeAppPhysicalCaptureControl = physicalControl
        ActiveAppPhysicalCaptureControl.register(physicalControl, for: captureService.session)

        // Siri 정지 인텐트·워치 리모컨도 화면 버튼과 같은 명령 경로를 탄다.
        RemoteCaptureControl.shared.attach(.init(
            start: { [weak self, weak physicalControl] source in
                self?.cancelAutoStopOnManualInteraction()
                self?.registerUserInteraction()
                return physicalControl?.performRemoteVideoStart(from: source) ?? false
            },
            stop: { [weak self, weak physicalControl] source in
                self?.cancelAutoStopOnManualInteraction()
                self?.registerUserInteraction()
                return physicalControl?.performRemoteVideoStop(from: source) ?? false
            },
            capturePhoto: { [weak self, weak physicalControl] source in
                guard let self, let physicalControl else { return false }
                self.registerUserInteraction()
                guard physicalControl.performRemotePhoto(from: source) else { return false }
                return await self.waitForPhotoCaptureCompletion()
            },
            bookmark: { [weak self] _ in
                guard let self, self.isRecording else { return false }
                self.addHighlightBookmark(
                    kind: .watchRemote,
                    label: ProvikaStrings.Localizable.Camera.Bookmark.label
                )
                return true
            }
        ))

        settingsObserver = NotificationCenter.default.addObserver(
            forName: .provikaSettingsDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reloadDashcamSettings()
            }
        }
        reloadDashcamSettings()
    }

    func reloadDashcamSettings() {
        keepScreenOnEnabled = SettingsViewModel.currentKeepScreenOn()
        oledDimmingEnabled = SettingsViewModel.currentOledDimming()
        detailBoostEnabled = SettingsViewModel.currentDetailBoost()
        autoPlateDetectionEnabled = SettingsViewModel.currentAutoPlateDetection()
        autoViolationRecordingEnabled = SettingsViewModel.currentAutoViolationRecording()
        impactSensitivity = SettingsViewModel.currentImpactSensitivity()

        if !oledDimmingEnabled && isOledDimmed {
            isOledDimmed = false
        }
        if !autoPlateDetectionEnabled {
            liveDetectedPlate = nil
        }

        autoSentinelService.updateConfiguration(
            autoPlateDetection: autoPlateDetectionEnabled,
            autoViolationRecording: autoViolationRecordingEnabled,
            impactSensitivity: impactSensitivity,
            isMonitoringActive: isCameraScreenActive && cameraPermissionGranted
        )
        updateScreenIdleTimerPolicy()
        checkLowStorageSpace()
    }

    func registerUserInteraction() {
        lastUserInteractionAt = Date()
        if isOledDimmed {
            isOledDimmed = false
        }
    }

    func updateScreenActivity(isActiveTab: Bool, scenePhaseActive: Bool) {
        isCameraScreenActive = isActiveTab && scenePhaseActive
        if !isCameraScreenActive {
            isOledDimmed = false
        } else {
            lastUserInteractionAt = Date()
        }
        autoSentinelService.updateConfiguration(
            autoPlateDetection: autoPlateDetectionEnabled,
            autoViolationRecording: autoViolationRecordingEnabled,
            impactSensitivity: impactSensitivity,
            isMonitoringActive: isCameraScreenActive && cameraPermissionGranted
        )
        updateScreenIdleTimerPolicy()
    }

    func updateScreenIdleTimerPolicy() {
        let shouldKeepAwake = isCameraScreenActive
            && cameraPermissionGranted
            && (keepScreenOnEnabled || isRecording || autoViolationRecordingEnabled)
        UIApplication.shared.isIdleTimerDisabled = shouldKeepAwake
    }

    func checkLowStorageSpace() {
        let homeURL = URL(fileURLWithPath: NSHomeDirectory())
        if let values = try? homeURL.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let available = values.volumeAvailableCapacityForImportantUsage {
            isLowStorage = available < Self.lowStorageThresholdBytes
        }
    }

    func addManualBookmark() {
        registerUserInteraction()
        cancelAutoStopOnManualInteraction()
        guard isRecording else { return }
        let generator = UIImpactFeedbackGenerator(style: .medium)
        generator.impactOccurred()
        addHighlightBookmark(
            kind: .manual,
            label: ProvikaStrings.Localizable.Camera.Bookmark.label
        )
    }

    func addHighlightBookmark(
        kind: EvidenceAssistMetadata.Bookmark.Kind,
        label: String,
        explicitOffset: Double? = nil
    ) {
        let offset = explicitOffset ?? max(0, captureService.lastFlushedPreRollDuration + captureService.elapsedTime)
        pendingBookmarks.append(.init(offsetSeconds: offset, kind: kind, label: label))

        bookmarkFeedbackVisible = true
        bookmarkFeedbackTask?.cancel()
        bookmarkFeedbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.bookmarkFeedbackVisible = false
        }
    }

    func remoteSnapshot(isActive: Bool) -> RemoteCaptureSnapshot {
        guard isActive, cameraPermissionGranted, captureService.isSessionRunning else {
            var snapshot = RemoteCaptureSnapshot.unavailable
            snapshot.saveState = remoteSaveState
            return snapshot
        }
        return RemoteCaptureSnapshot(
            available: true,
            recording: isRecording,
            startedAt: isRecording ? captureService.recordingStartTime : nil,
            preRollSeconds: isRecording ? 0 : captureService.preRollSeconds,
            saveState: remoteSaveState
        )
    }

    var remoteSaveState: RemoteCaptureSaveState {
        switch sealState {
        case .idle: .none
        case .sealing: .saving
        case .saved: .saved
        case .failed: .failed
        }
    }

    /// 저장 완료 표시는 잠시 뒤 거두고, 실패는 사용자가 확인하거나 새로 녹화할 때까지 남긴다.
    func handleSealStateChange(_ state: VideoSealState) {
        // 이전 영상을 봉인하는 사이 새 녹화가 시작됐으면 성공 표시로 새 녹화 상태를 덮지 않는다.
        if isRecording, state == .saved { return }
        sealStateResetTask?.cancel()
        sealState = state
        RemoteCaptureControl.shared.updateSaveState(remoteSaveState)
        if !isRecording { recordingActivity.update(for: state) }

        switch state {
        case .saved:
            sealStateResetTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled else { return }
                self?.clearSealState()
            }
        case .failed:
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            // 시작하지 못한 경우 버튼 상태가 "녹화 중"에 머물지 않게 맞춘다.
            activeAppPhysicalCaptureControl?.syncRecordingState(isRecording)
            PendingVideoRecoveryStore.shared.refresh()
            checkLowStorageSpace()
        case .idle, .sealing:
            break
        }
    }

    func clearSealState() {
        sealStateResetTask?.cancel()
        sealState = .idle
        RemoteCaptureControl.shared.updateSaveState(.none)
    }

    func checkCameraPermission() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            cameraPermissionGranted = true
            setupCamera()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    self?.cameraPermissionGranted = granted
                    if granted {
                        self?.setupCamera()
                    }
                    self?.reloadDashcamSettings()
                }
            }
        default:
            cameraPermissionGranted = false
        }
    }

    func toggleRecording() {
        registerUserInteraction()
        cancelAutoStopOnManualInteraction()
        activeAppPhysicalCaptureControl?.performOnScreenVideoToggle()
    }

    func capturePhotoEvidence() {
        registerUserInteraction()
        activeAppPhysicalCaptureControl?.performOnScreenPhoto()
    }

    func syncPhysicalCaptureRecordingState() {
        if isRecording {
            clearSealState()
            recordingActivity.start(at: captureService.recordingStartTime ?? Date())
        }
        activeAppPhysicalCaptureControl?.syncRecordingState(isRecording)
        updateScreenIdleTimerPolicy()
    }

    func waitUntilSessionRunning(timeout: Duration = .seconds(5)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !captureService.isSessionRunning {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return true
    }

    private func waitForPhotoCaptureCompletion(timeout: Duration = .seconds(5)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while photoEvidenceCoordinator?.state == .capturing {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(40))
        }
        return photoEvidenceCoordinator?.state == .succeeded
    }

    func perform(_ action: QuickLaunchAction) {
        registerUserInteraction()
        switch action {
        case .startVideo:
            if !isRecording { toggleRecording() }
        case .capturePhoto:
            capturePhotoEvidence()
        case .openCamera:
            break
        }
    }

    func handlePinchZoom(scale: CGFloat, initialZoom: CGFloat) {
        registerUserInteraction()
        let newFactor = initialZoom * scale
        captureService.setDisplayZoom(newFactor)
    }

    func handleTapFocus(at point: CGPoint) {
        registerUserInteraction()
        captureService.focusAndExpose(at: point)
    }

    func toggleFlash() {
        registerUserInteraction()
        captureService.toggleFlash { [weak self] isOn in
            self?.isFlashOn = isOn
        }
    }

    func onAppear() {
        isCameraScreenActive = true
        lastUserInteractionAt = Date()
        startDashcamMonitorTimerIfNeeded()
        checkLowStorageSpace()

        if ProcessInfo.processInfo.arguments.contains("-ProvikaScreenshotMode") {
            cameraPermissionGranted = true
            updateScreenIdleTimerPolicy()
            return
        }

        // SwiftUI TabView에서 .onAppear와 .onChange(of: isActiveTab)이 동시에 호출될 때 중복 세션 재시작을 막는다.
        guard !isTabSessionActive else {
            reloadDashcamSettings()
            return
        }
        isTabSessionActive = true
        checkCameraPermission()
        reloadDashcamSettings()
    }

    func onDisappear() {
        isCameraScreenActive = false
        isOledDimmed = false
        isFlashOn = false
        autoStopRecordingTask?.cancel()
        autoStopRecordingTask = nil
        stopDashcamMonitorTimer()
        if isRecording {
            stopRecording()
        }
        activeAppPhysicalCaptureControl?.syncRecordingState(false)
        autoSentinelService.updateConfiguration(
            autoPlateDetection: autoPlateDetectionEnabled,
            autoViolationRecording: autoViolationRecordingEnabled,
            impactSensitivity: impactSensitivity,
            isMonitoringActive: false
        )
        UIApplication.shared.isIdleTimerDisabled = false
        guard isTabSessionActive else { return }
        isTabSessionActive = false
        captureService.stopSession()
    }

    // MARK: - Private

    private func startRecording() {
        pendingBookmarks.removeAll()
        autoSentinelService.beginRecordingCaptureSession()
        let generator = UIImpactFeedbackGenerator(style: .heavy)
        generator.impactOccurred()
        captureService.startRecording()
        updateScreenIdleTimerPolicy()
    }

    private func capturePhotoDirect() {
        photoEvidenceCoordinator?.capturePhotoEvidence()
    }

    private func stopRecording() {
        autoStopRecordingTask?.cancel()
        autoStopRecordingTask = nil
        let generator = UIImpactFeedbackGenerator(style: .heavy)
        generator.impactOccurred()
        captureService.stopRecording()
        updateScreenIdleTimerPolicy()
    }

    private func setupCamera() {
        captureService.startSessionRefreshingConfiguration()
        reloadDashcamSettings()
    }

    private func handleDetectedPlateCandidate(_ candidate: EvidenceAssistMetadata.PlateCandidate) {
        guard autoPlateDetectionEnabled else { return }
        liveDetectedPlate = candidate.text
        plateClearTask?.cancel()
        plateClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            self?.liveDetectedPlate = nil
        }
    }

    private func handleAutoSentinelTrigger(_ reason: AutoSentinelService.TriggerReason) {
        guard autoViolationRecordingEnabled,
              isCameraScreenActive,
              cameraPermissionGranted,
              captureService.isSessionRunning,
              !isRecording else {
            return
        }

        let reasonLabel: String
        let bookmarkKind: EvidenceAssistMetadata.Bookmark.Kind
        switch reason {
        case .impact:
            reasonLabel = ProvikaStrings.Localizable.Camera.Sentinel.Reason.impact
            bookmarkKind = .autoImpact
        case .motion:
            reasonLabel = ProvikaStrings.Localizable.Camera.Sentinel.Reason.motion
            bookmarkKind = .autoMotion
        }

        // 자동 녹화 시작 (선녹화 압축 버퍼가 함께 플러시된다)
        guard activeAppPhysicalCaptureControl?.performRemoteVideoStart(from: .onScreen) == true else {
            return
        }

        let preRollAnchor = Double(max(captureService.preRollSeconds, 0))
        addHighlightBookmark(
            kind: bookmarkKind,
            label: reasonLabel,
            explicitOffset: preRollAnchor
        )

        sentinelTriggerBanner = ProvikaStrings.Localizable.Camera.Sentinel.triggered(reasonLabel)
        sentinelBannerTask?.cancel()
        sentinelBannerTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            self?.sentinelTriggerBanner = nil
        }

        // 사용자가 수동으로 조작하지 않으면 15초 뒤 자동 정지 및 Evidence V2 봉인
        autoStopRecordingTask?.cancel()
        autoStopRecordingTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.autoStopDurationSeconds))
            guard let self, !Task.isCancelled, self.isRecording else { return }
            _ = self.activeAppPhysicalCaptureControl?.performRemoteVideoStop(from: .onScreen)
            self.autoStopRecordingTask = nil
        }
    }

    private func cancelAutoStopOnManualInteraction() {
        autoStopRecordingTask?.cancel()
        autoStopRecordingTask = nil
    }

    private func startDashcamMonitorTimerIfNeeded() {
        guard dashcamMonitorTimer == nil else { return }
        dashcamMonitorTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.evaluateDashcamIdleAndStorage()
            }
        }
    }

    private func stopDashcamMonitorTimer() {
        dashcamMonitorTimer?.invalidate()
        dashcamMonitorTimer = nil
    }

    private func evaluateDashcamIdleAndStorage() {
        guard isCameraScreenActive else { return }
        if oledDimmingEnabled,
           captureService.isSessionRunning,
           !isOledDimmed,
           Date().timeIntervalSince(lastUserInteractionAt) >= Self.oledDimmingTimeoutSeconds {
            isOledDimmed = true
        }
    }

    private func persistPhotoAssistMetadataIfNeeded(packageDirectory: URL, claim: PhotoEvidenceClaimV2) {
        guard autoPlateDetectionEnabled else { return }
        let mediaURL = packageDirectory.appendingPathComponent(claim.media.fileName)
        let key = EvidenceAssistStore.packageKey(forPackageID: claim.packageID)
        Task.detached(priority: .utility) {
            guard let source = CGImageSourceCreateWithURL(mediaURL as CFURL, nil),
                  let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                return
            }
            let plates = LicensePlateDetector.recognizePlates(in: cgImage)
            guard !plates.isEmpty else { return }
            let assist = EvidenceAssistMetadata(
                packageKey: key,
                plateCandidates: plates,
                bookmarks: [],
                primaryROI: plates.first?.boundingBox
            )
            try? EvidenceAssistStore.save(assist)
        }
    }

    private func persistVideoEvidenceRecord(packageDirectory: URL, claim: VideoEvidenceClaimV2) {
        let capturedBookmarks = pendingBookmarks.sorted { $0.offsetSeconds < $1.offsetSeconds }
        pendingBookmarks.removeAll()
        let drainedVision = autoSentinelService.drainCapturedPlateCandidates()

        let key = EvidenceAssistStore.packageKey(forPackageID: claim.packageID)
        if !capturedBookmarks.isEmpty || !drainedVision.candidates.isEmpty || drainedVision.primaryROI != nil {
            let assist = EvidenceAssistMetadata(
                packageKey: key,
                plateCandidates: drainedVision.candidates,
                bookmarks: capturedBookmarks,
                primaryROI: drainedVision.primaryROI
            )
            try? EvidenceAssistStore.save(assist)
        }

        checkLowStorageSpace()

        guard let modelContext else { return }
        guard let record = EvidenceRecordIndexer.insertIfMissing(
            videoClaim: claim,
            packageDirectory: packageDirectory,
            in: modelContext
        ) else { return }
        do {
            try modelContext.save()
            logger.info("영상 증거 V2 저장 완료: \(record.id, privacy: .public)")
        } catch {
            modelContext.delete(record)
            logger.error("영상 증거 V2 DB 저장 실패: \(error.localizedDescription)")
        }
    }
}
