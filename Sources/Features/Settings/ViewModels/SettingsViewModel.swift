//
//  SettingsViewModel.swift
//  Provika
//
//  Created by bbdyno on 4/16/26.
//

import Foundation
import os

extension Notification.Name {
    static let provikaSettingsDidChange = Notification.Name("com.bbdyno.app.provika.settingsDidChange")
}

@Observable
final class SettingsViewModel {
    static func currentVideoQuality(in defaults: UserDefaults = .standard) -> VideoQuality {
        VideoQuality(rawValue: defaults.string(forKey: "videoQuality") ?? "") ?? .hd1080p30
    }

    static func currentVideoCodec(in defaults: UserDefaults = .standard) -> VideoCodec {
        VideoCodec(rawValue: defaults.string(forKey: "videoCodec") ?? "") ?? .hevc
    }

    static func currentPreRecordDuration(in defaults: UserDefaults = .standard) -> PreRecordDuration {
        guard defaults.object(forKey: "preRecordDuration") != nil else {
            return .seconds15
        }
        return PreRecordDuration(rawValue: defaults.integer(forKey: "preRecordDuration")) ?? .seconds15
    }

    static func currentOverlayVisibility(in defaults: UserDefaults = .standard) -> OverlayVisibility {
        OverlayVisibility(
            showTimestamp: defaults.object(forKey: "showTimestamp") as? Bool ?? true,
            showLocation: defaults.object(forKey: "showLocation") as? Bool ?? true,
            showDeviceInfo: defaults.object(forKey: "showDeviceInfo") as? Bool ?? true
        )
    }

    static func currentKeepScreenOn(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: "keepScreenOn") as? Bool ?? true
    }

    static func currentOledDimming(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: "oledDimming") as? Bool ?? true
    }

    static func currentDetailBoost(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: "detailBoost") as? Bool ?? false
    }

    static func currentAutoPlateDetection(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: "autoPlateDetection") as? Bool ?? true
    }

    static func currentAutoViolationRecording(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: "autoViolationRecording") as? Bool ?? false
    }

    static func currentImpactSensitivity(in defaults: UserDefaults = .standard) -> ImpactSensitivity {
        ImpactSensitivity(rawValue: defaults.string(forKey: "impactSensitivity") ?? "") ?? .medium
    }

    // 녹화 설정
    var videoQuality: VideoQuality = SettingsViewModel.currentVideoQuality() {
        didSet {
            UserDefaults.standard.set(videoQuality.rawValue, forKey: "videoQuality")
            notifySettingsChanged()
        }
    }

    var codec: VideoCodec = SettingsViewModel.currentVideoCodec() {
        didSet {
            UserDefaults.standard.set(codec.rawValue, forKey: "videoCodec")
            notifySettingsChanged()
        }
    }

    var preRecordDuration: PreRecordDuration = SettingsViewModel.currentPreRecordDuration() {
        didSet {
            UserDefaults.standard.set(preRecordDuration.rawValue, forKey: "preRecordDuration")
            notifySettingsChanged()
        }
    }

    // 스마트 블랙박스 & 자동 감지 (Android 1:1 패리티)
    var keepScreenOn: Bool = SettingsViewModel.currentKeepScreenOn() {
        didSet {
            UserDefaults.standard.set(keepScreenOn, forKey: "keepScreenOn")
            notifySettingsChanged()
        }
    }

    var oledDimming: Bool = SettingsViewModel.currentOledDimming() {
        didSet {
            UserDefaults.standard.set(oledDimming, forKey: "oledDimming")
            notifySettingsChanged()
        }
    }

    var detailBoost: Bool = SettingsViewModel.currentDetailBoost() {
        didSet {
            UserDefaults.standard.set(detailBoost, forKey: "detailBoost")
            notifySettingsChanged()
        }
    }

    var autoPlateDetection: Bool = SettingsViewModel.currentAutoPlateDetection() {
        didSet {
            UserDefaults.standard.set(autoPlateDetection, forKey: "autoPlateDetection")
            notifySettingsChanged()
        }
    }

    var autoViolationRecording: Bool = SettingsViewModel.currentAutoViolationRecording() {
        didSet {
            UserDefaults.standard.set(autoViolationRecording, forKey: "autoViolationRecording")
            notifySettingsChanged()
        }
    }

    var impactSensitivity: ImpactSensitivity = SettingsViewModel.currentImpactSensitivity() {
        didSet {
            UserDefaults.standard.set(impactSensitivity.rawValue, forKey: "impactSensitivity")
            notifySettingsChanged()
        }
    }

    // 빠른 촬영 — 저장 프로퍼티로 두어 Picker 가 선택 변경을 바로 반영하게 한다.
    var quickLaunchAction = QuickLaunchAction.preferred() {
        didSet {
            UserDefaults.standard.set(quickLaunchAction.rawValue, forKey: QuickLaunchAction.defaultsKey)
            notifySettingsChanged()
        }
    }

    // 저장소 설정
    var autoDeletePolicy: AutoDeletePolicy = AutoDeletePolicy(
        rawValue: UserDefaults.standard.integer(forKey: "autoDeletePolicy")
    ) ?? .off {
        didSet {
            UserDefaults.standard.set(autoDeletePolicy.rawValue, forKey: "autoDeletePolicy")
            notifySettingsChanged()
        }
    }

    var storageUsedBytes: Int64 = 0

    var formattedStorageUsed: String {
        ByteCountFormatter.string(fromByteCount: storageUsedBytes, countStyle: .file)
    }

    // 오버레이 설정
    var showTimestamp: Bool = UserDefaults.standard.object(forKey: "showTimestamp") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(showTimestamp, forKey: "showTimestamp")
            notifySettingsChanged()
        }
    }

    var showLocation: Bool = UserDefaults.standard.object(forKey: "showLocation") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(showLocation, forKey: "showLocation")
            notifySettingsChanged()
        }
    }

    var showDeviceInfo: Bool = UserDefaults.standard.object(forKey: "showDeviceInfo") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(showDeviceInfo, forKey: "showDeviceInfo")
            notifySettingsChanged()
        }
    }

    // 보안
    var publicKeyPEM: String = ""
    var showRegenerateKeyAlert = false

    private let signatureService = SignatureService()
    private let logger = Logger(subsystem: "com.bbdyno.app.provika", category: "Settings")

    func refreshStorageUsed() {
        Task.detached(priority: .utility) { [weak self] in
            let total = FileStorage.totalStorageUsed()
            await MainActor.run {
                self?.storageUsedBytes = total
            }
        }
    }

    func loadPublicKey() {
        do {
            publicKeyPEM = try signatureService.publicKeyPEM()
        } catch {
            publicKeyPEM = ProvikaStrings.Localizable.Settings.PublicKey.loadFailure
            logger.error("공개키 로드 실패: \(error.localizedDescription)")
        }
    }

    func regenerateKey() {
        do {
            try signatureService.deleteKey()
            _ = try signatureService.getOrCreateKey()
            loadPublicKey()
            logger.info("서명 키 재생성 완료")
        } catch {
            logger.error("키 재생성 실패: \(error.localizedDescription)")
        }
    }

    var appVersion: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(version) (\(build))"
    }

    private func notifySettingsChanged() {
        NotificationCenter.default.post(name: .provikaSettingsDidChange, object: nil)
    }

    // MARK: - Enums

    enum VideoQuality: String, CaseIterable {
        case hd1080p30 = "1080p 30fps"
        case hd1080p60 = "1080p 60fps"
        case uhd4K30 = "4K 30fps"

        var targetFrameRate: Int {
            switch self {
            case .hd1080p60: return 60
            case .hd1080p30, .uhd4K30: return 30
            }
        }
    }

    enum VideoCodec: String, CaseIterable {
        case hevc = "HEVC"
        case h264 = "H.264"
    }

    enum ImpactSensitivity: String, CaseIterable, Codable, Sendable {
        case low
        case medium
        case high

        var displayName: String {
            switch self {
            case .low: return ProvikaStrings.Localizable.Settings.Sensitivity.low
            case .medium: return ProvikaStrings.Localizable.Settings.Sensitivity.medium
            case .high: return ProvikaStrings.Localizable.Settings.Sensitivity.high
            }
        }

        /// 사용자 가속도(`CMMotionManager.deviceMotion.userAcceleration`) 임계값 (단위: g).
        var accelerationThresholdG: Double {
            switch self {
            case .high: return 1.35
            case .medium: return 1.80
            case .low: return 2.35
            }
        }
    }

    enum PreRecordDuration: Int, CaseIterable {
        case off = 0
        case seconds5 = 5
        case seconds15 = 15
        case seconds30 = 30

        var displayName: String {
            switch self {
            case .off: return ProvikaStrings.Localizable.Settings.Value.off
            case .seconds5: return ProvikaStrings.Localizable.Settings.Value.seconds5
            case .seconds15: return ProvikaStrings.Localizable.Settings.Value.seconds15
            case .seconds30: return ProvikaStrings.Localizable.Settings.Value.seconds30
            }
        }
    }

    enum AutoDeletePolicy: Int, CaseIterable {
        case off = 0
        case days30 = 30
        case days90 = 90

        var displayName: String {
            switch self {
            case .off: return ProvikaStrings.Localizable.Settings.Value.off
            case .days30: return ProvikaStrings.Localizable.Settings.Value.days30
            case .days90: return ProvikaStrings.Localizable.Settings.Value.days90
            }
        }
    }
}
