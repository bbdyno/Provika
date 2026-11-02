//
//  CameraViewModel.swift
//  Provika
//
//  Created by bbdyno on 4/16/26.
//

import AVFoundation
import SwiftData
import UIKit
import os

@Observable
@MainActor
final class CameraViewModel {

    var isFlashOn = false
    var cameraPermissionGranted = false

    let captureService = CaptureService()

    // captureService가 @Observable이므로 SwiftUI는 아래 computed 프로퍼티 의존성을 그대로 추적한다.
    var isRecording: Bool { captureService.isRecording }
    var elapsedTime: TimeInterval { captureService.elapsedTime }

    private let logger = Logger(subsystem: "com.bbdyno.app.provika", category: "CameraVM")
    private var locationManager: LocationManager?
    private var modelContext: ModelContext?
    private(set) var photoEvidenceCoordinator: PhotoEvidenceVerticalSliceCoordinator?
    private(set) var activeAppPhysicalCaptureControl: ActiveAppPhysicalCaptureControl?

    func configure(locationManager: LocationManager, modelContext: ModelContext, photoEvidencePackageRoot: URL) {
        self.locationManager = locationManager
        self.modelContext = modelContext
        captureService.locationManager = locationManager

        captureService.onRecordingFinished = { [weak self] videoURL, sidecarURL, duration, hash in
            self?.saveRecording(videoURL: videoURL, sidecarURL: sidecarURL, duration: duration, hash: hash)
        }
        photoEvidenceCoordinator = PhotoEvidenceVerticalSliceCoordinator(
            captureService: captureService,
            modelContext: modelContext,
            packageRoot: photoEvidencePackageRoot
        )
        let physicalControl = ActiveAppPhysicalCaptureControl(
            isBusy: { [weak self] in self?.photoEvidenceCoordinator?.state == .capturing },
            capturePhoto: { [weak self] in self?.capturePhotoDirect() },
            startVideo: { [weak self] in self?.startRecording() },
            stopVideo: { [weak self] in self?.stopRecording() }
        )
        activeAppPhysicalCaptureControl = physicalControl
        ActiveAppPhysicalCaptureControl.register(physicalControl, for: captureService.session)
        // Siri 정지 인텐트·워치 리모컨도 화면 버튼과 같은 명령 경로를 탄다.
        RemoteCaptureControl.shared.attach(.init(
            start: { [weak physicalControl] source in physicalControl?.performRemoteVideoStart(from: source) ?? false },
            stop: { [weak physicalControl] source in physicalControl?.performRemoteVideoStop(from: source) ?? false }
        ))
    }

    // 리모컨이 보는 카메라 상태. 화면이 떠 있고 세션이 돌 때만 명령을 받는다.
    func remoteSnapshot(isActive: Bool) -> RemoteCaptureSnapshot {
        guard isActive, cameraPermissionGranted, captureService.isSessionRunning else { return .unavailable }
        return RemoteCaptureSnapshot(
            available: true,
            recording: isRecording,
            startedAt: isRecording ? captureService.recordingStartTime : nil
        )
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
                }
            }
        default:
            cameraPermissionGranted = false
        }
    }

    func toggleRecording() {
        activeAppPhysicalCaptureControl?.performOnScreenVideoToggle()
    }

    func capturePhotoEvidence() {
        activeAppPhysicalCaptureControl?.performOnScreenPhoto()
    }

    // 외부 트리거로 열렸을 때 캡처 세션이 실제로 돌기 시작할 때까지 기다린다.
    func waitUntilSessionRunning(timeout: Duration = .seconds(5)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !captureService.isSessionRunning {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return true
    }

    func perform(_ action: QuickLaunchAction) {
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
        let newFactor = initialZoom * scale
        captureService.setDisplayZoom(newFactor)
    }

    func handleTapFocus(at point: CGPoint) {
        captureService.focusAndExpose(at: point)
    }

    func toggleFlash() {
        isFlashOn = captureService.toggleFlash()
    }

    func onAppear() {
        // App Store screenshot automation renders the real SwiftUI surface while
        // skipping the simulator-only camera startup timeout. Production launches
        // never include this argument and continue through the normal permission path.
        if ProcessInfo.processInfo.arguments.contains("-ProvikaScreenshotMode") {
            cameraPermissionGranted = true
            return
        }
        checkCameraPermission()
    }

    func onDisappear() {
        if isRecording {
            stopRecording()
        }
        captureService.stopSession()
    }

    private func startRecording() {
        let generator = UIImpactFeedbackGenerator(style: .heavy)
        generator.impactOccurred()
        captureService.startRecording()
    }

    private func capturePhotoDirect() {
        photoEvidenceCoordinator?.capturePhotoEvidence()
    }

    private func stopRecording() {
        let generator = UIImpactFeedbackGenerator(style: .heavy)
        generator.impactOccurred()
        captureService.stopRecording()
    }

    private func setupCamera() {
        captureService.configureSession()
        captureService.startSession()
    }

    private func saveRecording(videoURL: URL, sidecarURL: URL, duration: TimeInterval, hash: String) {
        guard let modelContext else { return }

        let loc = locationManager?.currentLocation
        let startDate = captureService.recordingStartTime ?? Date()

        let recording = Recording(
            id: videoURL.deletingPathExtension().lastPathComponent,
            createdAt: startDate,
            duration: duration,
            fileURL: videoURL,
            sidecarURL: sidecarURL,
            fileHash: hash,
            startLatitude: loc?.coordinate.latitude,
            startLongitude: loc?.coordinate.longitude
        )

        modelContext.insert(recording)
        logger.info("녹화 저장 완료: \(recording.id)")
    }
}
