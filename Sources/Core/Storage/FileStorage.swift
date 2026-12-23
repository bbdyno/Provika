//
//  FileStorage.swift
//  Provika
//
//  Created by bbdyno on 4/16/26.
//

import Foundation
import os

enum FileStorage {
    private static let logger = Logger(subsystem: "com.bbdyno.app.provika", category: "FileStorage")

    static var recordingsDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let url = docs.appendingPathComponent("Recordings", isDirectory: true)
        return ensureDirectoryExcludedFromBackup(url)
    }

    static var photoEvidencePackageRoot: URL {
        let applicationSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let url = applicationSupport.appendingPathComponent("PhotoEvidencePackages", isDirectory: true)
        return ensureDirectoryExcludedFromBackup(url)
    }

    static var videoEvidencePackageRoot: URL {
        let applicationSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let url = applicationSupport.appendingPathComponent("VideoEvidencePackages", isDirectory: true)
        return ensureDirectoryExcludedFromBackup(url)
    }

    static var assistRoot: URL {
        let applicationSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let url = applicationSupport.appendingPathComponent("EvidenceAssist", isDirectory: true)
        return ensureDirectoryExcludedFromBackup(url)
    }

    static var thumbnailsRoot: URL {
        let applicationSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let url = applicationSupport.appendingPathComponent("EvidenceThumbnails", isDirectory: true)
        return ensureDirectoryExcludedFromBackup(url)
    }

    static var lockedCaptureQuarantineRoot: URL {
        let applicationSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let url = applicationSupport.appendingPathComponent("LockedCaptureQuarantine", isDirectory: true)
        return ensureDirectoryExcludedFromBackup(url)
    }

    @discardableResult
    static func ensureDirectoryExcludedFromBackup(_ url: URL, fileManager: FileManager = .default) -> URL {
        if !fileManager.fileExists(atPath: url.path) {
            try? fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        }
        applyBackupExclusion(to: url)
        return url
    }

    static func applyBackupExclusion(to url: URL) {
        var mutableURL = url
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        try? mutableURL.setResourceValues(resourceValues)
    }

    static func directoryForDate(_ date: Date) -> URL {
        let dir = recordingsDirectory.appendingPathComponent(date.folderName, isDirectory: true)
        return ensureDirectoryExcludedFromBackup(dir)
    }

    static func generateFileURL(for date: Date, extension ext: String) -> URL {
        let dir = directoryForDate(date)
        let counter = nextCounter(in: dir, prefix: date.fileNamePrefix)
        let fileName = "\(date.fileNamePrefix)_\(String(format: "%03d", counter)).\(ext)"
        return dir.appendingPathComponent(fileName)
    }

    static func totalStorageUsed(roots: [URL]? = nil) -> Int64 {
        let targetRoots = roots ?? [
            recordingsDirectory,
            photoEvidencePackageRoot,
            videoEvidencePackageRoot,
            assistRoot
        ]

        var total: Int64 = 0
        for root in targetRoots {
            guard FileManager.default.fileExists(atPath: root.path),
                  let enumerator = FileManager.default.enumerator(
                      at: root,
                      includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
                      options: [.skipsHiddenFiles]
                  ) else { continue }

            for case let fileURL as URL in enumerator {
                if let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                   values.isRegularFile == true,
                   let size = values.fileSize {
                    total += Int64(size)
                }
            }
        }
        return total
    }

    /// iOS 앱 업데이트·재설치 시 컨테이너 UUID가 회전해도 저장된 상대 마커를 현재 컨테이너 기준으로 복원한다.
    static func resolveMediaURL(
        storedPath: String,
        recordingsRoot: URL? = nil,
        photoPackagesRoot: URL? = nil,
        videoPackagesRoot: URL? = nil,
        assistDirectory: URL? = nil,
        thumbnailsDirectory: URL? = nil,
        fileManager: FileManager = .default
    ) -> URL {
        guard !storedPath.isEmpty else { return URL(fileURLWithPath: storedPath) }
        if fileManager.fileExists(atPath: storedPath) {
            return URL(fileURLWithPath: storedPath)
        }

        let markers: [(String, () -> URL)] = [
            ("/Documents/Recordings/", { recordingsRoot ?? recordingsDirectory }),
            ("/Application Support/PhotoEvidencePackages/", { photoPackagesRoot ?? photoEvidencePackageRoot }),
            ("/Application Support/VideoEvidencePackages/", { videoPackagesRoot ?? videoEvidencePackageRoot }),
            ("/Application Support/EvidenceAssist/", { assistDirectory ?? assistRoot }),
            ("/Application Support/EvidenceThumbnails/", { thumbnailsDirectory ?? thumbnailsRoot })
        ]

        for (marker, rootProvider) in markers {
            if let range = storedPath.range(of: marker, options: .backwards) {
                let suffix = String(storedPath[range.upperBound...])
                let components = suffix.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
                guard !components.isEmpty,
                      !components.contains(".."),
                      !components.contains(".") else {
                    break
                }
                var resolved = rootProvider()
                for component in components {
                    resolved.appendPathComponent(component)
                }
                return resolved
            }
        }

        return URL(fileURLWithPath: storedPath)
    }

    static func deleteRecording(videoURL: URL, sidecarURL: URL) {
        try? FileManager.default.removeItem(at: videoURL)
        try? FileManager.default.removeItem(at: sidecarURL)
        logger.info("녹화 파일 삭제: \(videoURL.lastPathComponent)")
    }

    private static func nextCounter(in directory: URL, prefix: String) -> Int {
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        ) else { return 1 }

        let existing = contents
            .map(\.lastPathComponent)
            .filter { $0.hasPrefix(prefix) }
            .compactMap { name -> Int? in
                let parts = name.split(separator: "_")
                guard parts.count >= 3 else { return nil }
                let counterPart = parts[2].split(separator: ".").first ?? ""
                return Int(counterPart)
            }

        return (existing.max() ?? 0) + 1
    }
}
