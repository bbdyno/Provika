//
//  ProvikaWatchApp.swift
//  ProvikaWatch
//

import SwiftUI

@main
struct ProvikaWatchApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var model = WatchRemoteModel.shared

    var body: some Scene {
        WindowGroup {
            RemoteCaptureView()
                .environment(model)
                .onAppear { model.activate() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                model.refresh()
            }
        }
    }
}
