import Foundation
import ProjectDescription

// iOS 18+: Control Widget이 지원하는 최소 버전 (잠금화면·제어 센터·액션 버튼 원터치 녹화)
let deploymentTargets: DeploymentTargets = .iOS("18.0")

var appResources: ResourceFileElements = [
    .glob(pattern: "Resources/**", excluding: ["Resources/Widgets/**", "Resources/LockedCapture/**", "Resources/Watch/**"])
]

// GoogleService-Info.plist는 로컬 개발 전용이며, 개인정보 처리방침("출시 빌드에는 분석 SDK 미수집")을
// 준수하기 위해 명시적 환경변수(PROVIKA_BUNDLE_FIREBASE=1)가 있을 때만 번들에 포함한다.
if ProcessInfo.processInfo.environment["PROVIKA_BUNDLE_FIREBASE"] == "1",
   FileManager.default.fileExists(atPath: "GoogleService-Info.plist") {
    appResources.resources.append(.glob(pattern: "GoogleService-Info.plist"))
}

let project = Project(
    name: "Provika",
    organizationName: "Provika",
    options: .options(
        defaultKnownRegions: ["en", "ko", "zh-Hans", "zh-Hant", "ja"],
        developmentRegion: "en"
    ),
    settings: .settings(
        base: [
            "DEVELOPMENT_TEAM": "M79H9K226Y",
            "MARKETING_VERSION": "2.2.0",
            "CURRENT_PROJECT_VERSION": "2026.12.31.1",
            "IPHONEOS_DEPLOYMENT_TARGET": "18.0",
            "SWIFT_VERSION": "5.9",
            "ENABLE_USER_SCRIPT_SANDBOXING": "YES",
            "GENERATE_INFOPLIST_FILE": "YES"
        ],
        configurations: [
            .debug(name: "Debug"),
            .release(name: "Release")
        ]
    ),
    targets: [
        .target(
            name: "Provika",
            destinations: .iOS,
            product: .app,
            bundleId: "com.bbdyno.app.provika",
            deploymentTargets: deploymentTargets,
            infoPlist: .extendingDefault(with: [
                "CFBundleDisplayName": "Provika",
                "CFBundleShortVersionString": "$(MARKETING_VERSION)",
                "CFBundleVersion": "$(CURRENT_PROJECT_VERSION)",
                "UILaunchScreen": [:],
                "UIApplicationSceneManifest": [
                    "UIApplicationSupportsMultipleScenes": false
                ],
                "UISupportedInterfaceOrientations": [
                    "UIInterfaceOrientationPortrait"
                ],
                "FIREBASE_ANALYTICS_COLLECTION_ENABLED": false,
                // 녹화 상태를 잠금 화면과 차량 화면에 보여 주는 실시간 현황.
                "NSSupportsLiveActivities": true,
                // English fallback. InfoPlist.xcstrings supplies all five supported locales at runtime.
                "NSCameraUsageDescription": "Provika uses the camera to record traffic violation evidence videos.",
                "NSMicrophoneUsageDescription": "Provika records audio for evidence integrity.",
                "NSLocationWhenInUseUsageDescription": "Provika records GPS coordinates for evidence credibility.",
                "NSPhotoLibraryAddUsageDescription": "Provika can save recorded videos to your photo library."
            ]),
            sources: [
                "Sources/App/**",
                "Sources/Core/**",
                "Sources/Features/**",
                "Sources/Shared/**",
                "Sources/RemoteControl/**"
            ],
            resources: appResources,
            dependencies: [
                .target(name: "ProvikaWidgets"),
                .target(name: "ProvikaLockedCapture"),
                .target(name: "ProvikaWatch"),
                .external(name: "FirebaseAnalytics")
            ]
        ),
        .target(
            name: "ProvikaWidgets",
            destinations: .iOS,
            product: .appExtension,
            bundleId: "com.bbdyno.app.provika.widgets",
            deploymentTargets: deploymentTargets,
            infoPlist: .extendingDefault(with: [
                "CFBundleDisplayName": "Provika Widgets",
                "CFBundleShortVersionString": "$(MARKETING_VERSION)",
                "CFBundleVersion": "$(CURRENT_PROJECT_VERSION)",
                "NSExtension": [
                    "NSExtensionPointIdentifier": "com.apple.widgetkit-extension"
                ]
            ]),
            sources: [
                "Sources/Widgets/**",
                "Sources/Shared/**"
            ],
            resources: [
                "Resources/Widgets/**"
            ],
            dependencies: []
        ),
        .target(
            name: "ProvikaLockedCapture",
            destinations: .iOS,
            product: .extensionKitExtension,
            bundleId: "com.bbdyno.app.provika.locked-capture",
            deploymentTargets: deploymentTargets,
            infoPlist: .extendingDefault(with: [
                "CFBundleDisplayName": "Provika Camera",
                "CFBundleShortVersionString": "$(MARKETING_VERSION)",
                "CFBundleVersion": "$(CURRENT_PROJECT_VERSION)",
                "UISupportedInterfaceOrientations": [
                    "UIInterfaceOrientationPortrait"
                ],
                "EXAppExtensionAttributes": [
                    "EXExtensionPointIdentifier": "com.apple.securecapture"
                ],
                "NSCameraUsageDescription": "Provika uses the camera to create a pending capture for import after unlock.",
                "NSMicrophoneUsageDescription": "Provika records audio with locked-screen videos for import after unlock."
            ]),
            sources: [
                "Sources/LockedCaptureExtension/**",
                "Sources/Shared/Intents/ProvikaCameraCaptureIntent.swift",
                "Sources/Shared/Launch/**",
                "Sources/Core/LockedCapture/LockedCapturePolicies.swift"
            ],
            resources: [
                "Resources/LockedCapture/**"
            ],
            dependencies: []
        ),
        // 워치 리모컨. 녹화·서명은 하지 않고, 폰 앱에 시작·정지 명령만 보낸다.
        // watchOS 11: 이중 탭(handGestureShortcut)으로 기본 버튼을 누를 수 있는 최소 버전.
        .target(
            name: "ProvikaWatch",
            destinations: [.appleWatch],
            product: .app,
            bundleId: "com.bbdyno.app.provika.watchkitapp",
            deploymentTargets: .watchOS("11.0"),
            infoPlist: .extendingDefault(with: [
                "CFBundleDisplayName": "Provika",
                "CFBundleShortVersionString": "$(MARKETING_VERSION)",
                "CFBundleVersion": "$(CURRENT_PROJECT_VERSION)",
                "WKApplication": true,
                "WKCompanionAppBundleIdentifier": "com.bbdyno.app.provika"
            ]),
            sources: [
                "Sources/Watch/**",
                "Sources/RemoteControl/**"
            ],
            resources: [
                "Resources/Watch/**"
            ],
            dependencies: []
        ),
        .target(
            name: "ProvikaTests",
            destinations: .iOS,
            product: .unitTests,
            bundleId: "com.bbdyno.app.provika.tests",
            deploymentTargets: deploymentTargets,
            infoPlist: .default,
            sources: ["Tests/**"],
            dependencies: [.target(name: "Provika")]
        )
    ],
    resourceSynthesizers: [
        .strings(),
        .assets(),
        .fonts()
    ]
)
