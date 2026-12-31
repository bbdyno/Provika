//
//  CameraView.swift
//  Provika
//
//  Created by bbdyno on 4/16/26.
//

import SwiftUI

struct CameraView: View {
    @Environment(AppEnvironment.self) private var appEnvironment
    @Environment(PendingLaunchAction.self) private var pendingLaunchAction
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase
    @State private var viewModel = CameraViewModel()
    @State private var pinchStartZoom: CGFloat = 1.0
    @State private var launchRequestTask: Task<Void, Never>?

    private let zoomDialBottomPadding: CGFloat = 108

    let isActiveTab: Bool

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if viewModel.cameraPermissionGranted {
                cameraContent
            } else {
                permissionDeniedView
            }
        }
        .onAppear {
            viewModel.configure(
                locationManager: appEnvironment.locationManager,
                modelContext: modelContext,
                photoEvidencePackageRoot: photoEvidencePackageRoot
            )
            if isActiveTab {
                viewModel.onAppear()
                viewModel.updateScreenActivity(isActiveTab: isActiveTab, scenePhaseActive: scenePhase == .active)
                performLaunchRequestIfNeeded()
            }
        }
        .onChange(of: isActiveTab) { _, active in
            if active {
                viewModel.onAppear()
                viewModel.updateScreenActivity(isActiveTab: true, scenePhaseActive: scenePhase == .active)
                performLaunchRequestIfNeeded()
            } else {
                viewModel.onDisappear()
            }
        }
        .onChange(of: pendingLaunchAction.ticket) { _, ticket in
            if ticket != nil {
                performLaunchRequestIfNeeded()
            }
        }
        .onChange(of: viewModel.cameraPermissionGranted) { _, granted in
            if granted {
                performLaunchRequestIfNeeded()
            }
        }
        .onChange(of: viewModel.isRecording) { _, _ in
            viewModel.syncPhysicalCaptureRecordingState()
        }
        .onChange(of: scenePhase) { _, phase in
            viewModel.updateScreenActivity(isActiveTab: isActiveTab, scenePhaseActive: phase == .active)
            if phase == .background {
                viewModel.activeAppPhysicalCaptureControl?.applicationDidEnterBackground()
            }
        }
        .onChange(of: remoteSnapshot, initial: true) { _, snapshot in
            RemoteCaptureControl.shared.update(snapshot)
        }
        .onDisappear {
            if !isActiveTab {
                viewModel.onDisappear()
            }
            UIApplication.shared.isIdleTimerDisabled = false
            RemoteCaptureControl.shared.update(.unavailable)
        }
    }

    private var remoteSnapshot: RemoteCaptureSnapshot {
        viewModel.remoteSnapshot(isActive: isActiveTab && scenePhase != .background)
    }

    private func performLaunchRequestIfNeeded() {
        pendingLaunchAction.purgeIfExpired()
        guard pendingLaunchAction.request != nil else { return }
        guard isActiveTab else { return }
        guard viewModel.cameraPermissionGranted else { return }
        guard launchRequestTask == nil else { return }

        launchRequestTask = Task { @MainActor in
            defer { launchRequestTask = nil }
            let sessionReady = await viewModel.waitUntilSessionRunning()
            guard let request = pendingLaunchAction.consumeValidRequest() else { return }
            guard sessionReady else { return }
            viewModel.perform(QuickLaunchAction.resolve(request))
        }
    }

    private var cameraContent: some View {
        ZStack {
            CameraPreviewView(
                session: viewModel.captureService.session,
                onTapLocation: { point in
                    viewModel.handleTapFocus(at: point)
                },
                onPreviewLayerReady: { previewLayer in
                    viewModel.captureService.attachPreviewLayer(previewLayer)
                }
            )
            .ignoresSafeArea()
            .gesture(
                MagnifyGesture()
                    .onChanged { value in
                        viewModel.handlePinchZoom(
                            scale: value.magnification,
                            initialZoom: pinchStartZoom
                        )
                    }
                    .onEnded { _ in
                        pinchStartZoom = viewModel.captureService.currentDisplayZoom
                    }
            )
            .onAppear {
                pinchStartZoom = viewModel.captureService.currentDisplayZoom
            }
            #if DEBUG
            .overlay {
                if ScreenshotFixtures.isEnabled,
                   let data = ScreenshotFixtures.cameraPreviewData,
                   let image = UIImage(data: data) {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                }
            }
            #endif

            if viewModel.isRecording {
                RoundedRectangle(cornerRadius: 0)
                    .stroke(.red, lineWidth: 4)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }

            topStatusStack
        }
        .overlay(alignment: .bottom) {
            ZoomDialControl(
                zoomFactor: viewModel.captureService.currentDisplayZoom,
                minZoom: viewModel.captureService.minDisplayZoom,
                maxZoom: viewModel.captureService.maxDisplayZoom,
                onZoomChange: { factor in
                    viewModel.registerUserInteraction()
                    viewModel.captureService.setDisplayZoom(factor)
                }
            )
            .padding(.bottom, zoomDialBottomPadding)
        }
        .overlay(alignment: .bottom) {
            bottomControls
        }
        .overlay {
            if viewModel.isOledDimmed {
                oledSaverOverlay
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.3), value: viewModel.isOledDimmed)
    }

    private var topStatusStack: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if viewModel.isRecording {
                    RecordingIndicatorView(elapsedTime: viewModel.elapsedTime)
                } else if viewModel.preRollSeconds > 0 {
                    preRecordBadge
                }

                if viewModel.autoViolationRecordingEnabled && !viewModel.isRecording {
                    statusCapsule(
                        text: ProvikaStrings.Localizable.Camera.Sentinel.active,
                        systemImage: "shield.lefthalf.filled",
                        tint: .green
                    )
                }

                Spacer()

                if viewModel.detailBoostEnabled {
                    statusCapsule(
                        text: ProvikaStrings.Localizable.Camera.Enhance.preset,
                        systemImage: "sparkles",
                        tint: .yellow
                    )
                }
            }

            if viewModel.isLowStorage {
                warningBanner(
                    text: ProvikaStrings.Localizable.Camera.Storage.low,
                    systemImage: "externaldrive.badge.exclamationmark",
                    background: .red.opacity(0.88)
                )
            }

            sealStatus

            if viewModel.isThermalThrottled {
                warningBanner(
                    text: ProvikaStrings.Localizable.Camera.Thermal.throttled,
                    systemImage: "thermometer.high",
                    background: .orange.opacity(0.88)
                )
            }

            if let sentinelBanner = viewModel.sentinelTriggerBanner {
                warningBanner(
                    text: sentinelBanner,
                    systemImage: "exclamationmark.triangle.fill",
                    background: .red.opacity(0.9)
                )
            }

            if let plate = viewModel.liveDetectedPlate {
                statusCapsule(
                    text: ProvikaStrings.Localizable.Camera.Plate.detected(plate),
                    systemImage: "viewfinder",
                    tint: .cyan
                )
            }

            if viewModel.bookmarkFeedbackVisible {
                statusCapsule(
                    text: ProvikaStrings.Localizable.Camera.Bookmark.added,
                    systemImage: "bookmark.fill",
                    tint: .orange
                )
            }

            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }

    @ViewBuilder
    private var sealStatus: some View {
        switch viewModel.sealState {
        case .idle:
            EmptyView()
        case .sealing:
            statusCapsule(
                text: ProvikaStrings.Localizable.Camera.Seal.saving,
                systemImage: "lock.rotation",
                tint: .white
            )
        case .saved:
            statusCapsule(
                text: ProvikaStrings.Localizable.Camera.Seal.saved,
                systemImage: "checkmark.seal.fill",
                tint: .green
            )
        case let .failed(failure):
            Button { viewModel.clearSealState() } label: {
                warningBanner(
                    text: failure.message,
                    systemImage: "exclamationmark.octagon.fill",
                    background: .red.opacity(0.92)
                )
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("recordingFailureBanner")
        }
    }

    private func statusCapsule(text: String, systemImage: String, tint: Color) -> some View {
        HStack(spacing: 5) {
            Image(systemName: systemImage)
                .font(.caption2)
                .foregroundStyle(tint)
            Text(text)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(.black.opacity(0.65), in: Capsule())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(text)
        .accessibilityValue(text)
    }

    private func warningBanner(text: String, systemImage: String, background: Color) -> some View {
        HStack(spacing: 6) {
            Image(systemName: systemImage)
                .font(.caption)
            Text(text)
                .font(.caption.weight(.semibold))
                .lineLimit(3)
                .multilineTextAlignment(.leading)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(background, in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(text)
        .accessibilityValue(text)
    }

    private var preRecordBadge: some View {
        let label = ProvikaStrings.Localizable.Camera.Prerecord.indicator(viewModel.preRollSeconds)
        return HStack(spacing: 6) {
            Circle()
                .fill(.orange)
                .frame(width: 8, height: 8)
            Text(label)
                .font(.system(.caption, design: .monospaced).weight(.semibold))
                .foregroundStyle(.white)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.black.opacity(0.6), in: Capsule())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(label)
        .accessibilityValue(label)
        .accessibilityIdentifier("preRecordIndicator")
    }

    private var oledSaverOverlay: some View {
        ZStack {
            Color.black.opacity(0.88)
                .ignoresSafeArea()

            VStack(spacing: 12) {
                if viewModel.isRecording {
                    RecordingIndicatorView(elapsedTime: viewModel.elapsedTime)
                } else if viewModel.preRollSeconds > 0 {
                    preRecordBadge
                }
                Text(ProvikaStrings.Localizable.Camera.Dim.active)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.white.opacity(0.72))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
            }
        }
        .contentShape(Rectangle())
        // 첫 탭은 포커스나 하단 버튼을 건드리지 않고 화면만 즉시 깨운다.
        .onTapGesture {
            viewModel.registerUserInteraction()
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(ProvikaStrings.Localizable.Camera.Dim.active)
        .accessibilityIdentifier("oledDimmerOverlay")
    }

    private var bottomControls: some View {
        VStack(spacing: 0) {
            ZStack {
                recordButton

                if viewModel.isRecording {
                    HStack {
                        Spacer()
                        bookmarkButton
                    }
                    .padding(.horizontal, 40)
                }
            }
            .padding(.bottom, 16)

            HStack {
                photoEvidenceButton

                Spacer()

                Button(action: { viewModel.toggleFlash() }) {
                    Image(systemName: viewModel.isFlashOn ? "bolt.fill" : "bolt.slash")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(viewModel.isFlashOn ? .yellow : .white)
                        .frame(width: 48, height: 48)
                        .background(.black.opacity(0.56), in: Circle())
                        .overlay {
                            Circle()
                                .stroke(.white.opacity(0.18), lineWidth: 1)
                        }
                        .shadow(color: .black.opacity(0.28), radius: 6, y: 3)
                }
                .accessibilityLabel(ProvikaStrings.Localizable.Camera.Flash.Accessibility.label)
                .accessibilityHint(ProvikaStrings.Localizable.Camera.Flash.Accessibility.hint)
                .accessibilityValue(
                    viewModel.isFlashOn
                        ? ProvikaStrings.Localizable.Camera.Flash.Accessibility.on
                        : ProvikaStrings.Localizable.Camera.Flash.Accessibility.off
                )
                .accessibilityIdentifier("cameraFlashButton")
            }
            .padding(.horizontal, 40)
        }
        .padding(.bottom, 8)
    }

    private var bookmarkButton: some View {
        Button(action: { viewModel.addManualBookmark() }) {
            VStack(spacing: 3) {
                Image(systemName: "bookmark.circle.fill")
                    .font(.title2)
                Text(ProvikaStrings.Localizable.Camera.Bookmark.label)
                    .font(.caption2.weight(.semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(.orange)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .frame(minWidth: 68, minHeight: 50)
            .background(.black.opacity(0.56), in: Capsule())
            .overlay {
                Capsule()
                    .stroke(.white.opacity(0.18), lineWidth: 1)
            }
            .shadow(color: .black.opacity(0.28), radius: 6, y: 3)
        }
        .accessibilityLabel(ProvikaStrings.Localizable.Camera.Bookmark.label)
        .accessibilityValue(
            viewModel.bookmarkFeedbackVisible
                ? ProvikaStrings.Localizable.Camera.Bookmark.added
                : ProvikaStrings.Localizable.Camera.Bookmark.label
        )
        .accessibilityIdentifier("cameraBookmarkButton")
    }

    private var photoEvidencePackageRoot: URL { FileStorage.photoEvidencePackageRoot }

    private var photoEvidenceButton: some View {
        Button(action: { viewModel.capturePhotoEvidence() }) {
            VStack(spacing: 3) {
                if viewModel.photoEvidenceCoordinator?.state == .capturing {
                    ProgressView()
                        .tint(.white)
                } else {
                    Image(systemName: "camera.circle.fill")
                        .font(.title2)
                }
                Text(photoEvidenceFeedbackText)
                    .font(.caption2.weight(.semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .frame(minWidth: 76, minHeight: 50)
            .background(.black.opacity(0.56), in: Capsule())
            .overlay {
                Capsule()
                    .stroke(.white.opacity(0.18), lineWidth: 1)
            }
            .shadow(color: .black.opacity(0.28), radius: 6, y: 3)
        }
        .disabled(viewModel.photoEvidenceCoordinator?.state == .capturing)
        .accessibilityLabel(ProvikaStrings.Localizable.Camera.PhotoEvidence.Accessibility.label)
        .accessibilityHint(ProvikaStrings.Localizable.Camera.PhotoEvidence.Accessibility.hint)
        .accessibilityValue(photoEvidenceFeedbackText)
        .accessibilityIdentifier("capturePhotoEvidenceButton")
    }

    private var photoEvidenceFeedbackText: String {
        switch viewModel.photoEvidenceCoordinator?.state ?? .idle {
        case .idle: ProvikaStrings.Localizable.Camera.PhotoEvidence.idle
        case .capturing: ProvikaStrings.Localizable.Camera.PhotoEvidence.busy
        case .succeeded: ProvikaStrings.Localizable.Camera.PhotoEvidence.success
        case .failed: ProvikaStrings.Localizable.Camera.PhotoEvidence.failure
        }
    }

    private var recordButton: some View {
        Button(action: { viewModel.toggleRecording() }) {
            ZStack {
                Circle()
                    .stroke(.white, lineWidth: 4)
                    .frame(width: 72, height: 72)

                if viewModel.isRecording {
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
            viewModel.isRecording
                ? ProvikaStrings.Localizable.Camera.Record.stop
                : ProvikaStrings.Localizable.Camera.Record.start
        )
        .accessibilityHint(
            viewModel.isRecording
                ? ProvikaStrings.Localizable.Camera.Record.stop
                : ProvikaStrings.Localizable.Camera.Record.start
        )
        .accessibilityValue(
            viewModel.isRecording
                ? ProvikaStrings.Localizable.Camera.Recording.indicator
                : ProvikaStrings.Localizable.Camera.Record.start
        )
        .accessibilityIdentifier("recordVideoButton")
    }

    private var permissionDeniedView: some View {
        VStack(spacing: 16) {
            Image(systemName: "camera.slash")
                .font(.largeTitle)
                .foregroundStyle(.secondary)

            Text(ProvikaStrings.Localizable.Camera.Permission.Denied.title)
                .font(.title2)
                .foregroundStyle(.white)

            Text(ProvikaStrings.Localizable.Camera.Permission.Denied.message)
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 40)

            Button(ProvikaStrings.Localizable.Settings.title) {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
        }
    }
}

private extension VideoRecordingFailure {
    var message: String {
        switch self {
        case .couldNotStart: ProvikaStrings.Localizable.Camera.Seal.couldNotStart
        case .originalKept: ProvikaStrings.Localizable.Camera.Seal.originalKept
        case .nothingRecorded: ProvikaStrings.Localizable.Camera.Seal.nothingRecorded
        }
    }
}
