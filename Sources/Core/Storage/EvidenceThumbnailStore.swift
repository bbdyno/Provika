import AVFoundation
import Foundation
import ImageIO
import UIKit

/// 서명된 증거 패키지 디렉터리 바깥(`FileStorage.thumbnailsRoot`)에 파생 썸네일을 캐싱한다.
enum EvidenceThumbnailStore {
    static func thumbnailURL(forRecordID recordID: String, root: URL = FileStorage.thumbnailsRoot) -> URL {
        let safeName = recordID
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: "..", with: "_")
        return root.appendingPathComponent("\(safeName).thumbnail.jpg", isDirectory: false)
    }

    static func cachedThumbnailData(forRecordID recordID: String, root: URL = FileStorage.thumbnailsRoot) -> Data? {
        let url = thumbnailURL(forRecordID: recordID, root: root)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try? Data(contentsOf: url)
    }

    @discardableResult
    static func cachePhotoThumbnail(
        from photoURL: URL,
        forRecordID recordID: String,
        root: URL = FileStorage.thumbnailsRoot
    ) -> Data? {
        guard let source = CGImageSourceCreateWithURL(photoURL as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 480
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        guard let data = UIImage(cgImage: cgImage).jpegData(compressionQuality: 0.78) else {
            return nil
        }
        saveThumbnailData(data, forRecordID: recordID, root: root)
        return data
    }

    @discardableResult
    static func cacheVideoThumbnail(
        from videoURL: URL,
        forRecordID recordID: String,
        root: URL = FileStorage.thumbnailsRoot
    ) async -> Data? {
        guard FileManager.default.fileExists(atPath: videoURL.path) else { return nil }
        let asset = AVURLAsset(url: videoURL)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 480)
        do {
            let (cgImage, _) = try await generator.image(at: .zero)
            guard let data = UIImage(cgImage: cgImage).jpegData(compressionQuality: 0.78) else {
                return nil
            }
            saveThumbnailData(data, forRecordID: recordID, root: root)
            return data
        } catch {
            return nil
        }
    }

    static func saveThumbnailData(_ data: Data, forRecordID recordID: String, root: URL = FileStorage.thumbnailsRoot) {
        let dir = FileStorage.ensureDirectoryExcludedFromBackup(root)
        let destination = thumbnailURL(forRecordID: recordID, root: dir)
        try? data.write(to: destination, options: [.atomic])
        FileStorage.applyBackupExclusion(to: destination)
    }

    static func resolveMediaURL(for record: EvidenceRecord) -> URL? {
        switch record.evidenceKind {
        case .photoEvidence:
            guard let packagePath = record.packagePath else { return nil }
            let packageURL = FileStorage.resolveMediaURL(storedPath: packagePath)
            if let claimData = try? Data(contentsOf: packageURL.appendingPathComponent("claim.json")),
               let claim = try? JSONDecoder().decode(PhotoEvidenceClaimV2.self, from: claimData) {
                return packageURL.appendingPathComponent(claim.media.fileName)
            }
            return packageURL.appendingPathComponent("original.jpg")
        case .videoEvidence:
            guard let packagePath = record.packagePath else { return nil }
            let packageURL = FileStorage.resolveMediaURL(storedPath: packagePath)
            if let claimData = try? Data(contentsOf: packageURL.appendingPathComponent("claim.json")),
               let claim = try? JSONDecoder().decode(VideoEvidenceClaimV2.self, from: claimData) {
                return packageURL.appendingPathComponent(claim.media.fileName)
            }
            let mp4 = packageURL.appendingPathComponent(VideoEvidenceMediaContract.mp4FileName)
            if FileManager.default.fileExists(atPath: mp4.path) { return mp4 }
            return packageURL.appendingPathComponent(VideoEvidenceMediaContract.quickTimeFileName)
        case .videoRecording, .unknown:
            guard let legacyMediaPath = record.legacyMediaPath else { return nil }
            return FileStorage.resolveMediaURL(storedPath: legacyMediaPath)
        }
    }
}
