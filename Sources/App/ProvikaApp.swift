//
//  ProvikaApp.swift
//  Provika
//
//  Created by bbdyno on 4/16/26.
//

#if DEBUG
import FirebaseCore
#endif
import SwiftData
import SwiftUI

@main
struct ProvikaApp: App {
    @State private var appEnvironment = AppEnvironment()
    @State private var pendingLaunchAction = PendingLaunchAction.shared

    init() {
        #if DEBUG
        // 출시(Release) 빌드는 PrivacyInfo.xcprivacy 및 개인정보 처리방침과 일치하도록 분석 SDK를 절대 초기화하지 않는다.
        if Bundle.main.path(forResource: "GoogleService-Info", ofType: "plist") != nil {
            FirebaseApp.configure()
        }
        #endif
        // 앱 시작 직후 미완료·지연 승인(Ask to Buy) StoreKit 트랜잭션 관찰을 시작한다.
        TipStore.shared.startObservingTransactions()
        // 워치가 보낸 명령이 앱을 백그라운드로 깨운 경우에도 바로 응답할 수 있도록 실행 직후 연결한다.
        PhoneWatchBridge.shared.activate()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(appEnvironment)
                .environment(pendingLaunchAction)
                .onAppear {
                    appEnvironment.locationManager.requestAuthorization()
                }
        }
        // Register legacy and evidence-domain models together so existing
        // recordings remain readable while new evidence records are added.
        .modelContainer(for: [Recording.self, EvidenceProject.self, EvidenceRecord.self])
    }
}
