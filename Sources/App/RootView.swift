//
//  RootView.swift
//  Provika
//
//  Created by bbdyno on 4/16/26.
//

import SwiftUI
import UIKit

enum AppTab: Int {
    case camera, gallery, settings
}

struct RootView: View {
    @Environment(PendingLaunchAction.self) private var pendingLaunchAction
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase
    @State private var selectedTab: AppTab
    @State private var lockedCaptureImportCoordinator: LockedCaptureImportCoordinator?
    @State private var didRunStartupMaintenance = false

    init() {
        #if DEBUG
        switch ScreenshotFixtures.requestedScreen {
        case .gallery, .detail:
            _selectedTab = State(initialValue: .gallery)
        case .settings:
            _selectedTab = State(initialValue: .settings)
        case .camera, .none:
            _selectedTab = State(initialValue: .camera)
        }
        #else
        _selectedTab = State(initialValue: .camera)
        #endif
    }

    private func runStartupMaintenanceIfNeeded() {
        guard !didRunStartupMaintenance else { return }
        didRunStartupMaintenance = true
        _ = try? LegacyRecordingMigration().execute(in: modelContext)
        _ = AutoDeleteService().runIfNeeded(in: modelContext)
        RecordingActivityController.endLeftoverActivities()
        // 지난 실행에서 봉인하지 못한 녹화를 이어서 봉인한다.
        Task { await PendingVideoRecoveryStore.shared.recoverAll(in: modelContext) }
    }

    private func startLockedCaptureImport() {
        guard lockedCaptureImportCoordinator == nil else { return }
        let coordinator = LockedCaptureImportCoordinator(
            dependencies: LockedCaptureEvidenceSealer(modelContext: modelContext).dependencies
        )
        lockedCaptureImportCoordinator = coordinator
        coordinator.startObserving()
    }

    private func installRemoteTabSwitchHook() {
        RemoteCaptureControl.shared.activateCameraTabIfPossible = {
            guard UIApplication.shared.applicationState != .background else { return false }
            if selectedTab != .camera {
                selectedTab = .camera
            }
            return true
        }
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            CameraView(isActiveTab: selectedTab == .camera)
                .tabItem {
                    Label(
                        ProvikaStrings.Localizable.Tab.camera,
                        systemImage: "camera.fill"
                    )
                }
                .tag(AppTab.camera)
                .accessibilityLabel(ProvikaStrings.Localizable.Tab.camera)

            GalleryView(isActiveTab: selectedTab == .gallery)
                .tabItem {
                    Label(
                        ProvikaStrings.Localizable.Tab.gallery,
                        systemImage: "photo.on.rectangle"
                    )
                }
                .tag(AppTab.gallery)
                .accessibilityLabel(ProvikaStrings.Localizable.Tab.gallery)

            SettingsView()
                .tabItem {
                    Label(
                        ProvikaStrings.Localizable.Tab.settings,
                        systemImage: "gearshape.fill"
                    )
                }
                .tag(AppTab.settings)
                .accessibilityLabel(ProvikaStrings.Localizable.Tab.settings)
        }
        .tint(.red)
        // 위젯·액션 버튼에서 고유 티켓으로 촬영 요청이 들어오면 카메라 탭으로 전환한다.
        .onChange(of: pendingLaunchAction.ticket) { _, ticket in
            pendingLaunchAction.purgeIfExpired()
            if ticket != nil, pendingLaunchAction.request != nil {
                selectedTab = .camera
            }
        }
        .onAppear {
            pendingLaunchAction.purgeIfExpired()
            if pendingLaunchAction.request != nil {
                selectedTab = .camera
            }
            runStartupMaintenanceIfNeeded()
            startLockedCaptureImport()
            installRemoteTabSwitchHook()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                lockedCaptureImportCoordinator?.retryPendingImports()
            }
        }
        .onContinueUserActivity("com.bbdyno.app.provika.unlock-seal") { _ in
            lockedCaptureImportCoordinator?.retryPendingImports()
            selectedTab = .gallery
        }
    }
}
