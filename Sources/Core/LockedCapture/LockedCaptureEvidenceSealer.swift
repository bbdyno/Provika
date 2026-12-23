//
//  LockedCaptureEvidenceSealer.swift
//  Provika
//

import AVFoundation
import Foundation
import ImageIO
import SwiftData
import UIKit
import os

// 잠금 카메라 확장이 넘긴 서명 전 촬영분을 부모 앱의 Evidence V2 경로(사진 V2 / 영상 V2)로 봉인한다.
// 파일 읽기·해시·파이프라인 검증은 백그라운드에서 수행하고, ModelContext 조회·저장만 MainActor에서 수행한다.
@MainActor
struct LockedCaptureEvidenceSealer {
    enum SealError: Error {
        case missingCaptureTime
        case unsupportedMediaType
        case malformedPhoto
        case photoPipeline(PhotoEvidenceCapturePipelineErrorV2)
        case videoPipeline(VideoEvidenceCapturePipelineErrorV2)
        case existingPackageMismatch
        case missingVideoTrack
    }

    nonisolated static let photoMediaType = "image/jpeg"
    nonisolated static let videoMediaType = "video/quicktime"
    nonisolated static let quarantineMaxAge: TimeInterval = 14 * 24 * 60 * 60
    nonisolated static let quarantineMaxTotalBytes: Int64 = 256 * 1024 * 1024

    let modelContext: ModelContext
    var photoPackageRoot: URL = FileStorage.photoEvidencePackageRoot
    var videoPackageRoot: URL = FileStorage.videoEvidencePackageRoot

    private static let logger = Logger(subsystem: "com.bbdyno.app.provika", category: "LockedCaptureSeal")

    private nonisolated static let utcFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }()

    var dependencies: LockedCaptureImportCoordinator.Dependencies {
        .init(
            protectedDataAvailable: { UIApplication.shared.isProtectedDataAvailable },
            verify: { mediaURL, handoff in await Self.verify(mediaURL, handoff) },
            persist: { mediaURL, handoff in try await seal(mediaURL, handoff) },
            quarantine: { directory, reason in try Self.quarantine(directory, reason: reason) }
        )
    }

    // MARK: - 검증 (백그라운드 파일 검사)

    /// 봉인 전에 미디어가 주장하는 형식 그대로 읽히는지 메인 스레드 바깥에서 확인한다. 촬영 시각이 없는 인계분은 받지 않는다.
    nonisolated static func verify(_ mediaURL: URL, _ handoff: LockedCaptureHandoff) async -> Bool? {
        guard handoff.capturedDate != nil else { return false }
        switch handoff.mediaType {
        case photoMediaType:
            return await Task.detached(priority: .userInitiated) {
                guard let data = try? Data(contentsOf: mediaURL) else { return false }
                return jpegDimensions(of: data) != nil
            }.value
        case videoMediaType:
            let asset = AVURLAsset(url: mediaURL)
            guard (try? await asset.load(.isPlayable)) == true else { return false }
            return ((try? await asset.loadTracks(withMediaType: .video)) ?? []).isEmpty == false
        default:
            return false
        }
    }

    // MARK: - 봉인

    func seal(_ mediaURL: URL, _ handoff: LockedCaptureHandoff) async throws {
        guard let capturedAt = handoff.capturedDate else { throw SealError.missingCaptureTime }
        switch handoff.mediaType {
        case Self.photoMediaType:
            try await sealPhoto(mediaURL, handoffID: handoff.handoffID, capturedAt: capturedAt)
        case Self.videoMediaType:
            try await sealVideo(mediaURL, handoffID: handoff.handoffID, startedAt: capturedAt)
        default:
            throw SealError.unsupportedMediaType
        }
    }

    private func sealPhoto(_ mediaURL: URL, handoffID: UUID, capturedAt: Date) async throws {
        let recordID = PhotoEvidenceVerticalSliceCoordinator.recordID(forPackageID: handoffID)
        var descriptor = FetchDescriptor<EvidenceRecord>(predicate: #Predicate { $0.id == recordID })
        descriptor.fetchLimit = 1
        guard try modelContext.fetchCount(descriptor) == 0 else { return }

        let root = photoPackageRoot
        let metadata = PhotoEvidenceCaptureMetadataV2.current()

        let prepared = try await Task.detached(priority: .userInitiated) { () throws -> (URL, PhotoEvidenceClaimV2) in
            let data = try Data(contentsOf: mediaURL)
            guard let dimensions = Self.jpegDimensions(of: data) else { throw SealError.malformedPhoto }
            let digest = HashCalculator.sha256(of: data)

            let packageDirectory = root.appendingPathComponent(handoffID.uuidString.lowercased(), isDirectory: true)
            if FileManager.default.fileExists(atPath: packageDirectory.path) {
                guard PhotoEvidencePackageVerifierV2().verify(packageDirectory: packageDirectory) == .valid,
                      let claimData = try? Data(contentsOf: packageDirectory.appendingPathComponent("claim.json")),
                      let claim = try? JSONDecoder().decode(PhotoEvidenceClaimV2.self, from: claimData),
                      claim.media.sha256 == digest else {
                    throw SealError.existingPackageMismatch
                }
                _ = EvidenceThumbnailStore.cachePhotoThumbnail(
                    from: packageDirectory.appendingPathComponent(claim.media.fileName),
                    forRecordID: recordID
                )
                return (packageDirectory, claim)
            }

            let pipeline = PhotoEvidenceCapturePipelineV2(
                rootDirectory: root,
                metadata: metadata,
                packageIDProvider: { handoffID }
            )
            let capture = PhotoEvidenceCaptureResultV2(
                fileData: data,
                pixelWidth: dimensions.width,
                pixelHeight: dimensions.height,
                mediaType: Self.photoMediaType,
                capturedAt: capturedAt
            )
            let outcome = await withCheckedContinuation { continuation in
                // 잠금 상태에서는 위치를 받지 못했으므로 좌표를 비워 둔다.
                pipeline.capture(capture, location: nil) { continuation.resume(returning: $0) }
            }
            switch outcome {
            case let .success(publishedDirectory, claim):
                _ = EvidenceThumbnailStore.cachePhotoThumbnail(
                    from: publishedDirectory.appendingPathComponent(claim.media.fileName),
                    forRecordID: recordID
                )
                return (publishedDirectory, claim)
            case let .failure(error):
                throw SealError.photoPipeline(error)
            }
        }.value

        try PhotoEvidenceVerticalSliceCoordinator.persistRecord(
            claim: prepared.1,
            packageDirectory: prepared.0,
            modelContext: modelContext
        )
    }

    private func sealVideo(_ mediaURL: URL, handoffID: UUID, startedAt: Date) async throws {
        let recordID = "video-package:\(handoffID.uuidString.lowercased())"
        var idDescriptor = FetchDescriptor<EvidenceRecord>(predicate: #Predicate { $0.id == recordID })
        idDescriptor.fetchLimit = 1
        guard try modelContext.fetchCount(idDescriptor) == 0 else { return }

        let hash = try await Task.detached(priority: .userInitiated) {
            try HashCalculator.sha256(of: mediaURL)
        }.value

        var hashDescriptor = FetchDescriptor<EvidenceRecord>(predicate: #Predicate { $0.contentHash == hash })
        hashDescriptor.fetchLimit = 1
        guard try modelContext.fetchCount(hashDescriptor) == 0 else { return }

        let root = videoPackageRoot
        let deviceModel = UIDevice.current.model
        let systemVersion = "iOS \(UIDevice.current.systemVersion)"
        let metadata = VideoEvidenceCaptureMetadataV2.current(
            deviceModel: deviceModel,
            systemVersion: systemVersion
        )
        let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)

        let prepared = try await Task.detached(priority: .userInitiated) { () async throws -> (URL, VideoEvidenceClaimV2, TimeInterval?) in
            let asset = AVURLAsset(url: mediaURL)
            let videoTracks = try await asset.loadTracks(withMediaType: .video)
            guard !videoTracks.isEmpty else { throw SealError.missingVideoTrack }
            let rawDuration = try await asset.load(.duration)
            let validDuration: TimeInterval? = (rawDuration.isNumeric && rawDuration.seconds >= 0)
                ? rawDuration.seconds
                : nil

            let packageDirectory = root.appendingPathComponent(handoffID.uuidString.lowercased(), isDirectory: true)
            if FileManager.default.fileExists(atPath: packageDirectory.path) {
                guard VideoEvidencePackageVerifierV2().verify(packageDirectory: packageDirectory) == .valid,
                      let claimData = try? Data(contentsOf: packageDirectory.appendingPathComponent("claim.json")),
                      let claim = try? JSONDecoder().decode(VideoEvidenceClaimV2.self, from: claimData),
                      claim.media.sha256 == hash else {
                    throw SealError.existingPackageMismatch
                }
                _ = await EvidenceThumbnailStore.cacheVideoThumbnail(
                    from: packageDirectory.appendingPathComponent(claim.media.fileName),
                    forRecordID: recordID
                )
                return (packageDirectory, claim, validDuration)
            }

            let hasAudioTrack = !((try? await asset.loadTracks(withMediaType: .audio)) ?? []).isEmpty
            let micAuth: VideoMicrophoneAuthorization = hasAudioTrack
                ? .authorized
                : CaptureService.mapMicrophoneAuthorization(micStatus)
            let silentDecision: VideoSilentRecordingDecision = hasAudioTrack
                ? .disallow
                : .allowWhenMicrophoneDenied
            let audioObservation = VideoAudioPermissionObservation(
                microphoneAuthorization: micAuth,
                silentRecordingDecision: silentDecision,
                audioIncluded: hasAudioTrack
            )

            let fileManager = FileManager.default
            _ = FileStorage.ensureDirectoryExcludedFromBackup(root, fileManager: fileManager)
            let stagingURL = root.appendingPathComponent(".locked-import-\(UUID().uuidString.lowercased()).mov")
            defer { try? fileManager.removeItem(at: stagingURL) }
            try fileManager.copyItem(at: mediaURL, to: stagingURL)

            let pipeline = VideoEvidenceCapturePipelineV2(
                rootDirectory: root,
                metadata: metadata,
                packageIDProvider: { handoffID }
            )
            let input = VideoEvidenceCaptureInputV2(
                stagedVideoURL: stagingURL,
                capturedAtUTC: Self.utcFormatter.string(from: startedAt),
                finalizedAtUTC: Self.utcFormatter.string(from: Date()),
                audioObservation: audioObservation,
                location: nil
            )

            switch pipeline.publish(input) {
            case let .completed(publishedDirectory, derivativeEligible):
                let claimData = try Data(contentsOf: publishedDirectory.appendingPathComponent("claim.json"))
                let claim = try JSONDecoder().decode(VideoEvidenceClaimV2.self, from: claimData)
                if derivativeEligible {
                    _ = await EvidenceThumbnailStore.cacheVideoThumbnail(
                        from: publishedDirectory.appendingPathComponent(claim.media.fileName),
                        forRecordID: recordID
                    )
                }
                return (publishedDirectory, claim, validDuration)
            case let .failed(error):
                throw SealError.videoPipeline(error)
            }
        }.value

        let record = EvidenceRecord(
            id: recordID,
            schemaVersion: 2,
            capturedAt: startedAt,
            evidenceKindRawValue: EvidenceKind.videoEvidence.rawValue,
            verificationStateRawValue: EvidenceVerificationState.verified.rawValue,
            packagePath: prepared.0.path,
            contentHash: prepared.1.media.sha256,
            duration: prepared.2
        )
        modelContext.insert(record)
        do {
            try modelContext.save()
            Self.logger.info("잠금 촬영 영상 V2 봉인 완료: \(recordID, privacy: .public)")
        } catch {
            modelContext.delete(record)
            throw error
        }
    }

    // MARK: - 관측 헬퍼

    nonisolated private static func jpegDimensions(of data: Data) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) == 1,
              CGImageSourceGetType(source) == "public.jpeg" as CFString,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0 else { return nil }
        return (width, height)
    }

    // MARK: - 격리 및 용량/기간 정리

    /// 받을 수 없는 인계분을 지우지 않고 앱 저장소의 격리 폴더(백업 제외)로 옮긴 뒤 보존 한도에 맞춰 정리한다.
    nonisolated static func quarantine(_ directory: URL, reason: String) throws {
        let fileManager = FileManager.default
        let root = FileStorage.lockedCaptureQuarantineRoot
        var destination = root.appendingPathComponent(directory.lastPathComponent, isDirectory: true)
        if fileManager.itemExists(at: destination) {
            destination = root.appendingPathComponent("\(directory.lastPathComponent)-\(UUID().uuidString)", isDirectory: true)
        }
        try fileManager.moveItem(at: directory, to: destination)
        pruneQuarantine(
            in: root,
            maxAge: quarantineMaxAge,
            maxTotalBytes: quarantineMaxTotalBytes,
            fileManager: fileManager
        )
        logger.warning("잠금 촬영 인계분 격리: \(reason, privacy: .public)")
    }

    nonisolated static func pruneQuarantine(
        in root: URL,
        maxAge: TimeInterval = quarantineMaxAge,
        maxTotalBytes: Int64 = quarantineMaxTotalBytes,
        now: Date = Date(),
        fileManager: FileManager = .default
    ) {
        guard let entries = try? fileManager.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.contentModificationDateKey, .creationDateKey],
            options: []
        ) else { return }

        struct QuarantineItem {
            let url: URL
            let date: Date
            let bytes: Int64
        }

        var remaining: [QuarantineItem] = []
        for entry in entries {
            let values = try? entry.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey])
            let timestamp = values?.contentModificationDate ?? values?.creationDate ?? .distantPast
            if timestamp <= now, now.timeIntervalSince(timestamp) > maxAge {
                try? fileManager.removeItem(at: entry)
                continue
            }
            let size = directoryByteSize(at: entry, fileManager: fileManager)
            remaining.append(QuarantineItem(url: entry, date: timestamp, bytes: size))
        }

        var totalBytes = remaining.reduce(Int64(0)) { $0 + $1.bytes }
        if totalBytes > maxTotalBytes {
            for item in remaining.sorted(by: { $0.date < $1.date }) {
                guard totalBytes > maxTotalBytes else { break }
                try? fileManager.removeItem(at: item.url)
                totalBytes -= item.bytes
            }
        }
    }

    nonisolated private static func directoryByteSize(at url: URL, fileManager: FileManager) -> Int64 {
        if let directSize = (try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])),
           directSize.isRegularFile == true,
           let size = directSize.fileSize {
            return Int64(size)
        }
        guard let enumerator = fileManager.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: []
        ) else { return 0 }
        var total: Int64 = 0
        for case let child as URL in enumerator {
            if let values = try? child.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
               values.isRegularFile == true,
               let size = values.fileSize {
                total += Int64(size)
            }
        }
        return total
    }
}
