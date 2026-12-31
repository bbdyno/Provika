//
//  GalleryViewModel.swift
//  Provika
//
//  Created by bbdyno on 4/16/26.
//

import AVFoundation
import SwiftData
import SwiftUI
import UIKit

@Observable
final class GalleryViewModel {
    enum KindFilter: Equatable {
        case all
        case photos
        case videos
    }

    /// 목록이 비었을 때 사용자에게 알려 줄 이유.
    enum EmptyReason: Equatable {
        case noRecords
        case noneOnDate
        case noMatches

        static func resolve(hasAnyRecord: Bool, isSearching: Bool, hasKindFilter: Bool) -> EmptyReason {
            guard hasAnyRecord else { return .noRecords }
            return isSearching || hasKindFilter ? .noMatches : .noneOnDate
        }

        var systemImage: String {
            switch self {
            case .noRecords: "video.slash"
            case .noneOnDate: "calendar"
            case .noMatches: "magnifyingglass"
            }
        }

        var title: String {
            switch self {
            case .noRecords: ProvikaStrings.Localizable.Gallery.Empty.title
            case .noneOnDate: ProvikaStrings.Localizable.Gallery.Empty.dateTitle
            case .noMatches: ProvikaStrings.Localizable.Gallery.Empty.searchTitle
            }
        }

        var message: String {
            switch self {
            case .noRecords: ProvikaStrings.Localizable.Gallery.Empty.message
            case .noneOnDate: ProvikaStrings.Localizable.Gallery.Empty.dateMessage
            case .noMatches: ProvikaStrings.Localizable.Gallery.Empty.searchMessage
            }
        }
    }

    /// 목록의 맨 앞이 바뀐 이유가 새 촬영인지. 최신 항목을 지워 앞이 바뀐 경우는 새 촬영이 아니다.
    static func isNewArrival(newest: Date?, previousNewest: Date?) -> Bool {
        guard let newest else { return false }
        guard let previousNewest else { return true }
        return newest > previousNewest
    }

    @ObservationIgnored private var isReconciling = false
    // 검증에 실패한 패키지를 탭을 열 때마다 다시 해시하지 않도록 이번 실행 동안 기억한다.
    @ObservationIgnored private var rejectedPackageNames: Set<String> = []

    var selectedDate = Date()
    var recordingDates: Set<String> = []

    func loadRecordingDates(recordings: [Recording]) {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        recordingDates = Set(recordings.map { formatter.string(from: $0.createdAt) })
    }

    func recordedCalendarDays(
        from records: [EvidenceRecord],
        calendar: Calendar = .current
    ) -> Set<EvidenceCalendarDay> {
        Set(records.map { EvidenceCalendarDay(date: $0.capturedAt, calendar: calendar) })
    }

    func recordings(for date: Date, from allRecordings: [Recording]) -> [Recording] {
        let calendar = Calendar.current
        return allRecordings.filter { calendar.isDate($0.createdAt, inSameDayAs: date) }
            .sorted { $0.createdAt > $1.createdAt }
    }

    func filterEvidenceRecords(
        _ allRecords: [EvidenceRecord],
        allDates: Bool,
        selectedDate: Date,
        kindFilter: KindFilter,
        unreportedOnly: Bool,
        searchQuery: String,
        assistSearchTokens: [String: String] = [:]
    ) -> [EvidenceRecord] {
        let calendar = Calendar.current
        let trimmedQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedSearch = trimmedQuery.isEmpty
            ? ""
            : CommittedTextTransformPolicy.transform(trimmedQuery, markedText: false).searchToken
        let compactPlateQuery = LicensePlateDetector.normalizePlateText(normalizedSearch).lowercased()

        return allRecords.filter { record in
            if !allDates, !calendar.isDate(record.capturedAt, inSameDayAs: selectedDate) {
                return false
            }
            if unreportedOnly && record.isReported {
                return false
            }
            switch kindFilter {
            case .all:
                break
            case .photos:
                if record.evidenceKind != .photoEvidence { return false }
            case .videos:
                if record.evidenceKind == .photoEvidence { return false }
            }
            if !normalizedSearch.isEmpty {
                let idToken = CommittedTextTransformPolicy.transform(record.id, markedText: false).searchToken
                let noteToken = CommittedTextTransformPolicy.transform(record.userNote ?? "", markedText: false).searchToken
                let hashToken = CommittedTextTransformPolicy.transform(record.contentHash ?? "", markedText: false).searchToken
                let assistKey = EvidenceAssistStore.packageKey(forRecordID: record.id)
                let assistToken = assistSearchTokens[assistKey] ?? ""

                let matchedBasic = idToken.contains(normalizedSearch)
                    || noteToken.contains(normalizedSearch)
                    || hashToken.contains(normalizedSearch)
                    || assistToken.contains(normalizedSearch)
                let matchedCompactPlate = !compactPlateQuery.isEmpty && assistToken.contains(compactPlateQuery)
                if !matchedBasic && !matchedCompactPlate {
                    return false
                }
            }
            return true
        }
        .sorted { $0.capturedAt > $1.capturedAt }
    }

    /// 디스크에는 검증된 패키지가 존재하지만 SwiftData 인덱스에 누락된 항목 및 레거시 녹화본을 복구한다.
    /// 해시 계산은 영상 크기만큼 오래 걸리므로 화면 밖에서 하고, 결과만 메인에서 넣는다.
    @MainActor
    func reconcileStorageIfNeeded(
        in context: ModelContext,
        photoRoot: URL = FileStorage.photoEvidencePackageRoot,
        videoRoot: URL = FileStorage.videoEvidencePackageRoot
    ) async {
        guard !isReconciling else { return }
        isReconciling = true
        defer { isReconciling = false }

        _ = try? LegacyRecordingMigration().execute(in: context)

        let existingRecords = (try? context.fetch(FetchDescriptor<EvidenceRecord>())) ?? []
        let knownIDs = Set(existingRecords.map(\.id))
        let rejected = rejectedPackageNames

        let scan = await Task.detached(priority: .utility) {
            Self.scanMissingPackages(photoRoot: photoRoot, videoRoot: videoRoot, knownIDs: knownIDs, rejected: rejected)
        }.value
        rejectedPackageNames.formUnion(scan.rejected)

        for (directory, claim) in scan.photos {
            EvidenceRecordIndexer.insertIfMissing(photoClaim: claim, packageDirectory: directory, in: context)
        }
        for (directory, claim) in scan.videos {
            EvidenceRecordIndexer.insertIfMissing(videoClaim: claim, packageDirectory: directory, in: context)
        }
        if !scan.photos.isEmpty || !scan.videos.isEmpty {
            try? context.save()
        }
    }

    private struct PackageScan: Sendable {
        var photos: [(URL, PhotoEvidenceClaimV2)] = []
        var videos: [(URL, VideoEvidenceClaimV2)] = []
        var rejected: Set<String> = []
    }

    private static func scanMissingPackages(
        photoRoot: URL,
        videoRoot: URL,
        knownIDs: Set<String>,
        rejected: Set<String>
    ) -> PackageScan {
        let fm = FileManager.default
        var scan = PackageScan()

        func directories(in root: URL) -> [URL] {
            let contents = (try? fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )) ?? []
            return contents.filter {
                (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                    && !rejected.contains($0.lastPathComponent)
            }
        }

        let photoVerifier = PhotoEvidencePackageVerifierV2(fileManager: fm)
        for dir in directories(in: photoRoot) {
            guard let data = try? Data(contentsOf: dir.appendingPathComponent("claim.json")),
                  let claim = try? JSONDecoder().decode(PhotoEvidenceClaimV2.self, from: data) else { continue }
            guard !knownIDs.contains(EvidenceRecordIndexer.photoRecordID(claim.packageID)) else { continue }
            if photoVerifier.verify(packageDirectory: dir) == .valid {
                scan.photos.append((dir, claim))
            } else {
                scan.rejected.insert(dir.lastPathComponent)
            }
        }

        let videoVerifier = VideoEvidencePackageVerifierV2(fileManager: fm)
        for dir in directories(in: videoRoot) {
            guard let data = try? Data(contentsOf: dir.appendingPathComponent("claim.json")),
                  let claim = try? JSONDecoder().decode(VideoEvidenceClaimV2.self, from: data) else { continue }
            guard !knownIDs.contains(EvidenceRecordIndexer.videoRecordID(claim.packageID)) else { continue }
            if videoVerifier.verify(packageDirectory: dir) == .valid {
                scan.videos.append((dir, claim))
            } else {
                scan.rejected.insert(dir.lastPathComponent)
            }
        }
        return scan
    }

    /// 아직 검증 상태가 확정되지 않은(`.unverified`) 항목들을 백그라운드에서 실제 파일 기준으로 검증한다.
    @MainActor
    func verifyUnverifiedRecords(_ records: [EvidenceRecord], in context: ModelContext) async {
        struct Snapshot: Sendable {
            let id: String
            let kind: EvidenceKind
            let packagePath: String?
            let legacyMediaPath: String?
            let legacyMetadataPath: String?
        }

        let snapshots: [Snapshot] = records
            .filter { $0.verificationState == .unverified || $0.verificationState == .unknown }
            .map {
                Snapshot(
                    id: $0.id,
                    kind: $0.evidenceKind,
                    packagePath: $0.packagePath,
                    legacyMediaPath: $0.legacyMediaPath,
                    legacyMetadataPath: $0.legacyMetadataPath
                )
            }
        guard !snapshots.isEmpty else { return }

        let outcomes = await Task.detached(priority: .utility) { () -> [String: EvidenceVerificationState] in
            var map: [String: EvidenceVerificationState] = [:]
            let photoVerifier = PhotoEvidencePackageVerifierV2()
            let videoVerifier = VideoEvidencePackageVerifierV2()
            let legacyVerifier = EvidencePackageVerifier()

            for item in snapshots {
                let valid: Bool
                switch item.kind {
                case .photoEvidence:
                    if let path = item.packagePath {
                        valid = photoVerifier.verify(packageDirectory: FileStorage.resolveMediaURL(storedPath: path)) == .valid
                    } else {
                        valid = false
                    }
                case .videoEvidence:
                    if let path = item.packagePath {
                        valid = videoVerifier.verify(packageDirectory: FileStorage.resolveMediaURL(storedPath: path)) == .valid
                    } else {
                        valid = false
                    }
                case .videoRecording, .unknown:
                    if let mediaPath = item.legacyMediaPath, let metaPath = item.legacyMetadataPath {
                        valid = legacyVerifier.verify(
                            mediaURL: FileStorage.resolveMediaURL(storedPath: mediaPath),
                            metadataURL: FileStorage.resolveMediaURL(storedPath: metaPath)
                        ) == .verified
                    } else {
                        valid = false
                    }
                }
                map[item.id] = valid ? .verified : .failed
            }
            return map
        }.value

        var changed = false
        for record in records {
            if let state = outcomes[record.id], record.verificationStateRawValue != state.rawValue {
                record.verificationStateRawValue = state.rawValue
                record.updatedAt = Date()
                changed = true
            }
        }
        if changed {
            try? context.save()
        }
    }

    func generateThumbnail(for recording: Recording) async -> Data? {
        guard FileManager.default.fileExists(atPath: recording.fileURL.path) else { return nil }
        let asset = AVAsset(url: recording.fileURL)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 300, height: 300)

        do {
            let (cgImage, _) = try await generator.image(at: .zero)
            let uiImage = UIImage(cgImage: cgImage)
            return uiImage.jpegData(compressionQuality: 0.7)
        } catch {
            return nil
        }
    }

    func deleteRecording(_ recording: Recording, context: ModelContext) {
        FileStorage.deleteRecording(videoURL: recording.fileURL, sidecarURL: recording.sidecarURL)
        context.delete(recording)
    }

    func formattedDuration(_ duration: TimeInterval) -> String {
        let minutes = Int(duration) / 60
        let seconds = Int(duration) % 60
        return String(format: "%d:%02d", minutes, seconds)
    }
}
