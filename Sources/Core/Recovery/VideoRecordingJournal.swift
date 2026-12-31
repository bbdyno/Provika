import Foundation
import os

/// 녹화를 시작할 때 원본 옆에 남기는 임시 기록.
///
/// 앱이 강제 종료되거나 봉인이 실패하면 이 기록으로 다시 봉인한다. 시각·위치를 나중에 추측하지 않도록
/// 촬영 당시 관측한 값을 그대로 적어 둔다. 증거 패키지에는 들어가지 않으며 봉인이 끝나면 지운다.
struct VideoRecordingJournal: Codable, Equatable, Sendable {
    /// 영상 첫 프레임의 기기 시각.
    let captureStartedAtUTC: String
    let microphoneAuthorization: VideoMicrophoneAuthorization
    let location: PhotoEvidenceClaimV2.Location?
    let appVersion: String
    let appBuild: String
    let deviceModel: String
    let systemVersion: String

    var metadata: VideoEvidenceCaptureMetadataV2 {
        .init(appVersion: appVersion, appBuild: appBuild, deviceModel: deviceModel, systemVersion: systemVersion)
    }
}

/// 봉인 전 원본(`.recording-<식별자>.mov`)과 기록 파일의 위치·수명을 다룬다.
/// 이름이 점으로 시작하므로 갤러리·패키지 검사에는 보이지 않는다.
struct VideoRecordingStaging: Sendable {
    static let prefix = ".recording-"

    let root: URL

    func mediaURL(_ id: UUID) -> URL {
        root.appendingPathComponent("\(Self.prefix)\(id.uuidString.lowercased()).mov", isDirectory: false)
    }

    func journalURL(_ id: UUID) -> URL {
        root.appendingPathComponent("\(Self.prefix)\(id.uuidString.lowercased()).json", isDirectory: false)
    }

    func writeJournal(_ journal: VideoRecordingJournal, id: UUID) throws {
        try JSONEncoder().encode(journal).write(to: journalURL(id), options: .atomic)
    }

    func journal(_ id: UUID) -> VideoRecordingJournal? {
        guard let data = try? Data(contentsOf: journalURL(id)) else { return nil }
        return try? JSONDecoder().decode(VideoRecordingJournal.self, from: data)
    }

    func hasMedia(_ id: UUID) -> Bool { byteCount(id) > 0 }

    func byteCount(_ id: UUID) -> Int64 {
        let attributes = try? FileManager.default.attributesOfItem(atPath: mediaURL(id).path)
        return (attributes?[.size] as? NSNumber)?.int64Value ?? 0
    }

    func remove(_ id: UUID) {
        try? FileManager.default.removeItem(at: mediaURL(id))
        try? FileManager.default.removeItem(at: journalURL(id))
    }

    /// 봉인되지 않고 남은 원본의 식별자. 지금 녹화·봉인 중인 것은 제외한다.
    func pendingIDs() -> [UUID] {
        restoreOriginalsFromAbandonedPackageStaging()
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        var pending: [UUID] = []
        for name in names where name.hasPrefix(Self.prefix) {
            let url = URL(fileURLWithPath: name)
            let stem = url.deletingPathExtension().lastPathComponent
            guard let id = UUID(uuidString: String(stem.dropFirst(Self.prefix.count))),
                  !ActiveVideoRecordings.contains(id) else { continue }
            switch url.pathExtension {
            case "mov":
                // 프레임이 한 장도 기록되지 않은 빈 파일은 보존할 원본이 없다.
                if hasMedia(id) { pending.append(id) } else { remove(id) }
            case "json":
                // 봉인까지 끝났지만 기록 파일만 남은 경우.
                if !FileManager.default.fileExists(atPath: mediaURL(id).path) { remove(id) }
            default:
                break
            }
        }
        return pending.sorted { $0.uuidString < $1.uuidString }
    }

    /// 해시·서명 도중 앱이 종료되면 원본이 패키지 준비 폴더 안에 남는다. 기록 파일이 있는 것만 제자리로 돌린다.
    private func restoreOriginalsFromAbandonedPackageStaging() {
        let fileManager = FileManager.default
        let names = (try? fileManager.contentsOfDirectory(atPath: root.path)) ?? []
        for name in names where name.hasPrefix(".") {
            guard let marker = name.range(of: ".video-staging-"),
                  let id = UUID(uuidString: String(name[name.index(after: name.startIndex)..<marker.lowerBound])),
                  !ActiveVideoRecordings.contains(id),
                  journal(id) != nil else { continue }
            let directory = root.appendingPathComponent(name, isDirectory: true)
            let original = directory.appendingPathComponent(VideoEvidenceMediaContract.nativeFileName)
            guard fileManager.fileExists(atPath: original.path),
                  !fileManager.fileExists(atPath: mediaURL(id).path),
                  (try? fileManager.moveItem(at: original, to: mediaURL(id))) != nil else { continue }
            try? fileManager.removeItem(at: directory)
        }
    }
}

/// 이번 실행에서 녹화 중이거나 봉인 중인 원본. 복구가 살아 있는 파일을 건드리지 않게 한다.
enum ActiveVideoRecordings {
    private static let ids = OSAllocatedUnfairLock<Set<UUID>>(initialState: [])

    static func insert(_ id: UUID) { ids.withLock { _ = $0.insert(id) } }
    static func remove(_ id: UUID) { ids.withLock { _ = $0.remove(id) } }
    static func contains(_ id: UUID) -> Bool { ids.withLock { $0.contains(id) } }
}
