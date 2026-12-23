import Foundation
import SwiftData
import os

/// 설정된 자동 삭제 정책에 따라 신고되지 않은 오래된 증거 항목을 `EvidenceDataSafety` 경계를 통해 정리한다.
struct AutoDeleteService {
    private let safety: EvidenceDataSafety
    private let defaults: UserDefaults
    private let logger = Logger(subsystem: "com.bbdyno.app.provika", category: "AutoDelete")

    init(
        clock: @escaping EvidenceDataSafety.Clock = Date.init,
        fileSystem: EvidenceDataSafetyFileSystem = FileManager.default,
        defaults: UserDefaults = .standard
    ) {
        self.safety = EvidenceDataSafety(fileSystem: fileSystem, clock: clock)
        self.defaults = defaults
    }

    @MainActor
    @discardableResult
    func runIfNeeded(in context: ModelContext) -> Int {
        let rawPolicy = defaults.integer(forKey: "autoDeletePolicy")
        guard let policy = SettingsViewModel.AutoDeletePolicy(rawValue: rawPolicy),
              policy != .off else {
            return 0
        }
        return run(policyDays: policy.rawValue, in: context)
    }

    @MainActor
    @discardableResult
    func run(policyDays: Int, in context: ModelContext) -> Int {
        guard policyDays > 0 else { return 0 }
        let retention = EvidenceDataSafety.RetentionPolicy(
            maximumAge: TimeInterval(policyDays) * 24 * 60 * 60
        )

        var deletedCount = 0

        if let records = try? context.fetch(FetchDescriptor<EvidenceRecord>()) {
            for record in records where !record.isReported {
                switch safety.retentionDecision(createdAt: record.capturedAt, policy: retention) {
                case .delete:
                    Self.deleteEvidenceRecord(record, in: context, safety: safety)
                    deletedCount += 1
                case .retain, .rejectFutureTimestamp:
                    continue
                }
            }
        }

        if let recordings = try? context.fetch(FetchDescriptor<Recording>()) {
            for recording in recordings where !recording.isReported {
                switch safety.retentionDecision(createdAt: recording.createdAt, policy: retention) {
                case .delete:
                    Self.deleteLegacyRecordingFiles(
                        mediaURL: recording.fileURL,
                        metadataURL: recording.sidecarURL,
                        rowID: recording.id,
                        safety: safety
                    )
                    context.delete(recording)
                    deletedCount += 1
                case .retain, .rejectFutureTimestamp:
                    continue
                }
            }
        }

        if deletedCount > 0 {
            try? context.save()
            logger.info("자동 삭제 완료: \(deletedCount)건")
        }
        return deletedCount
    }

    @MainActor
    static func deleteEvidenceRecord(
        _ record: EvidenceRecord,
        in context: ModelContext,
        safety: EvidenceDataSafety = EvidenceDataSafety()
    ) {
        if let packagePath = record.packagePath, !packagePath.isEmpty {
            let packageURL = FileStorage.resolveMediaURL(storedPath: packagePath)
            let parentRoot = packageURL.deletingLastPathComponent()
            if FileManager.default.fileExists(atPath: parentRoot.path),
               let manifest = try? EvidenceDataSafety.DeletionManifest.complete(
                   root: parentRoot,
                   locations: [.evidencePackage: packageURL],
                   persistenceRowIdentifier: record.id
               ) {
                _ = try? safety.delete(manifest)
            }
        }

        let thumbURL = EvidenceThumbnailStore.thumbnailURL(forRecordID: record.id)
        let thumbRoot = thumbURL.deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: thumbRoot.path),
           let thumbManifest = try? EvidenceDataSafety.DeletionManifest.complete(
               root: thumbRoot,
               locations: [.thumbnail: thumbURL],
               persistenceRowIdentifier: record.id
           ) {
            _ = try? safety.delete(thumbManifest)
        }

        let assistKey = EvidenceAssistStore.packageKey(forRecordID: record.id)
        let assistMetaURL = EvidenceAssistStore.metadataURL(forKey: assistKey)
        let assistClipURL = EvidenceAssistStore.highlightVideoURL(forKey: assistKey)
        let assistRoot = FileStorage.assistRoot
        if FileManager.default.fileExists(atPath: assistRoot.path),
           let assistManifest = try? EvidenceDataSafety.DeletionManifest.complete(
               root: assistRoot,
               locations: [
                   .metadata: assistMetaURL,
                   .export: assistClipURL
               ],
               persistenceRowIdentifier: record.id
           ) {
            _ = try? safety.delete(assistManifest)
        }

        if let legacyMedia = record.legacyMediaPath, !legacyMedia.isEmpty {
            let mediaURL = FileStorage.resolveMediaURL(storedPath: legacyMedia)
            let metadataURL = record.legacyMetadataPath.map { FileStorage.resolveMediaURL(storedPath: $0) }
            deleteLegacyRecordingFiles(
                mediaURL: mediaURL,
                metadataURL: metadataURL,
                rowID: record.id,
                safety: safety
            )
        }

        if let sourceID = record.legacySourceIdentifier {
            var descriptor = FetchDescriptor<Recording>(predicate: #Predicate { $0.id == sourceID })
            descriptor.fetchLimit = 1
            if let linked = try? context.fetch(descriptor).first {
                deleteLegacyRecordingFiles(
                    mediaURL: linked.fileURL,
                    metadataURL: linked.sidecarURL,
                    rowID: linked.id,
                    safety: safety
                )
                context.delete(linked)
            }
        }

        context.delete(record)
    }

    private static func deleteLegacyRecordingFiles(
        mediaURL: URL,
        metadataURL: URL?,
        rowID: String,
        safety: EvidenceDataSafety
    ) {
        let recordingsRoot = FileStorage.recordingsDirectory
        var locations: [EvidenceDataSafety.ArtifactFamily: URL] = [.video: mediaURL]
        if let metadataURL, metadataURL.standardizedFileURL != mediaURL.standardizedFileURL {
            locations[.metadata] = metadataURL
        }

        if FileManager.default.fileExists(atPath: recordingsRoot.path),
           let manifest = try? EvidenceDataSafety.DeletionManifest.complete(
               root: recordingsRoot,
               locations: locations,
               persistenceRowIdentifier: rowID
           ),
           (try? safety.delete(manifest)) != nil {
            return
        }

        // 테스트용 임시 경로(/tmp 등)일 때는 직접 상위 폴더를 루트로 검증해 안전 삭제한다.
        let fallbackRoot = mediaURL.deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: fallbackRoot.path),
           let manifest = try? EvidenceDataSafety.DeletionManifest.complete(
               root: fallbackRoot,
               locations: locations,
               persistenceRowIdentifier: rowID
           ) {
            _ = try? safety.delete(manifest)
        }
    }
}
