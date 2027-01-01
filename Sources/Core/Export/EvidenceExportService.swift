import Foundation

/// 사진 V2·영상 V2·레거시 V1 증거 패키지를 독립 검증한 뒤 스트리밍 방식으로 `.zip`(`EvidencePackage/...` + `Evidence Report.pdf`)을 생성한다.
/// 대용량 영상 파일도 힙 메모리에 적재하지 않고 `SafeEvidenceZIPExporter`를 통해 64KB 청크로 스트리밍한다.
final class EvidenceExportService {
    enum FailureReason: String, Error, Equatable, Sendable {
        case verificationFailed = "verification-failed"
        case destinationExists = "destination-exists"
        case invalidFrozenPackage = "invalid-frozen-package"
        case exportWriteFailed = "export-write-failed"
    }

    enum Outcome: Equatable, Sendable {
        case success(URL)
        case failed(FailureReason)
    }

    private let photoVerifier: PhotoEvidencePackageVerifierV2
    private let videoVerifier: VideoEvidencePackageVerifierV2
    private let legacyVerifier: EvidencePackageVerifier
    private let zipExporter: SafeEvidenceZIPExporter
    private let fileManager: FileManager

    init(
        photoVerifier: PhotoEvidencePackageVerifierV2 = .init(),
        videoVerifier: VideoEvidencePackageVerifierV2 = .init(),
        legacyVerifier: EvidencePackageVerifier = .init(),
        zipExporter: SafeEvidenceZIPExporter = .init(),
        fileManager: FileManager = .default
    ) {
        self.photoVerifier = photoVerifier
        self.videoVerifier = videoVerifier
        self.legacyVerifier = legacyVerifier
        self.zipExporter = zipExporter
        self.fileManager = fileManager
    }

    /// 원본 미디어를 다시 인코딩하지 않고 바이트 그대로 복사한다.
    /// 패키지 안의 파일을 공유 시트에 직접 넘기지 않으며, 받는 쪽에서 구분되도록 기록 식별자를 파일 이름으로 쓴다.
    static func copyOriginalMedia(
        mediaURL: URL,
        destinationDirectory: URL,
        baseName: String
    ) throws -> URL {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
        let destination = destinationDirectory
            .appendingPathComponent(baseName)
            .appendingPathExtension(mediaURL.pathExtension)
        // 이미 있는 목적지는 덮어쓰지 않는다. `copyItem` 이 오류를 던진다.
        try fileManager.copyItem(at: mediaURL, to: destination)
        return destination
    }

    func exportPhotoPackage(
        packageDirectory: URL,
        destination: URL,
        reportLanguage: EvidenceReportLanguage = .current()
    ) -> Outcome {
        guard !fileManager.fileExists(atPath: destination.path) else {
            return .failed(.destinationExists)
        }
        guard photoVerifier.verify(packageDirectory: packageDirectory) == .valid else {
            return .failed(.verificationFailed)
        }

        let staging = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).photo-export-\(UUID().uuidString)", isDirectory: true)
        defer { try? fileManager.removeItem(at: staging) }

        do {
            let claimURL = packageDirectory.appendingPathComponent("claim.json")
            let signatureURL = packageDirectory.appendingPathComponent("signature.json")
            guard isRegularFile(claimURL), isRegularFile(signatureURL) else {
                return .failed(.invalidFrozenPackage)
            }
            let claimData = try Data(contentsOf: claimURL)
            let claim = try JSONDecoder().decode(PhotoEvidenceClaimV2.self, from: claimData)
            guard safeArtifactName(claim.media.fileName) else {
                return .failed(.invalidFrozenPackage)
            }
            let mediaURL = packageDirectory.appendingPathComponent(claim.media.fileName)
            guard isRegularFile(mediaURL) else {
                return .failed(.invalidFrozenPackage)
            }

            try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)
            let reportURL = staging.appendingPathComponent("Evidence Report.pdf")
            try EvidencePDFReportGenerator.write(claim: claim, language: reportLanguage, to: reportURL)

            let entries: [SafeEvidenceZIPExporter.Entry] = [
                .init(name: "EvidencePackage/\(claim.media.fileName)", sourceURL: mediaURL),
                .init(name: "EvidencePackage/claim.json", sourceURL: claimURL),
                .init(name: "EvidencePackage/signature.json", sourceURL: signatureURL),
                .init(name: "Evidence Report.pdf", sourceURL: reportURL)
            ]
            let stagedArchive = staging.appendingPathComponent("archive.zip")
            try zipExporter.write(entries: entries, to: stagedArchive)
            try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fileManager.moveItem(at: stagedArchive, to: destination)
            return .success(destination)
        } catch {
            return .failed(.exportWriteFailed)
        }
    }

    func exportVideoPackage(
        packageDirectory: URL,
        destination: URL,
        reportLanguage: EvidenceReportLanguage = .current()
    ) -> Outcome {
        guard !fileManager.fileExists(atPath: destination.path) else {
            return .failed(.destinationExists)
        }
        guard videoVerifier.verify(packageDirectory: packageDirectory) == .valid else {
            return .failed(.verificationFailed)
        }

        let staging = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).video-export-\(UUID().uuidString)", isDirectory: true)
        defer { try? fileManager.removeItem(at: staging) }

        do {
            let claimURL = packageDirectory.appendingPathComponent("claim.json")
            let signatureURL = packageDirectory.appendingPathComponent("signature.json")
            let manifestURL = packageDirectory.appendingPathComponent("manifest.json")
            guard isRegularFile(claimURL), isRegularFile(signatureURL), isRegularFile(manifestURL) else {
                return .failed(.invalidFrozenPackage)
            }
            let claimData = try Data(contentsOf: claimURL)
            let claim = try JSONDecoder().decode(VideoEvidenceClaimV2.self, from: claimData)
            guard safeArtifactName(claim.media.fileName) else {
                return .failed(.invalidFrozenPackage)
            }
            let mediaURL = packageDirectory.appendingPathComponent(claim.media.fileName)
            guard isRegularFile(mediaURL) else {
                return .failed(.invalidFrozenPackage)
            }

            try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)
            let reportURL = staging.appendingPathComponent("Evidence Report.pdf")
            let assistKey = EvidenceAssistStore.packageKey(forPackageID: claim.packageID)
            let assistMeta = EvidenceAssistStore.load(forKey: assistKey)
            let visualSupplement = EvidencePDFReportGenerator.buildVisualSupplement(
                videoURL: mediaURL,
                assist: assistMeta
            )
            try EvidencePDFReportGenerator.write(
                videoClaim: claim,
                language: reportLanguage,
                visualSupplement: visualSupplement,
                to: reportURL
            )

            var entries: [SafeEvidenceZIPExporter.Entry] = [
                .init(name: "EvidencePackage/\(claim.media.fileName)", sourceURL: mediaURL),
                .init(name: "EvidencePackage/claim.json", sourceURL: claimURL),
                .init(name: "EvidencePackage/signature.json", sourceURL: signatureURL),
                .init(name: "EvidencePackage/manifest.json", sourceURL: manifestURL),
                .init(name: "Evidence Report.pdf", sourceURL: reportURL)
            ]
            let highlightURL = EvidenceAssistStore.highlightVideoURL(forKey: assistKey)
            if isRegularFile(highlightURL) {
                entries.append(.init(name: "assist/assist_highlight.mp4", sourceURL: highlightURL))
            }
            let stagedArchive = staging.appendingPathComponent("archive.zip")
            try zipExporter.write(entries: entries, to: stagedArchive)
            try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fileManager.moveItem(at: stagedArchive, to: destination)
            return .success(destination)
        } catch {
            return .failed(.exportWriteFailed)
        }
    }

    func exportLegacyPackage(
        mediaURL: URL,
        metadataURL: URL,
        destination: URL
    ) -> Outcome {
        guard !fileManager.fileExists(atPath: destination.path) else {
            return .failed(.destinationExists)
        }
        guard legacyVerifier.verify(mediaURL: mediaURL, metadataURL: metadataURL) == .verified else {
            return .failed(.verificationFailed)
        }
        guard isRegularFile(mediaURL), isRegularFile(metadataURL),
              safeArtifactName(mediaURL.lastPathComponent),
              safeArtifactName(metadataURL.lastPathComponent) else {
            return .failed(.invalidFrozenPackage)
        }

        let staging = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).legacy-export-\(UUID().uuidString)", isDirectory: true)
        defer { try? fileManager.removeItem(at: staging) }

        do {
            try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)
            let stagedArchive = staging.appendingPathComponent("archive.zip")
            let entries: [SafeEvidenceZIPExporter.Entry] = [
                .init(name: "EvidencePackage/\(mediaURL.lastPathComponent)", sourceURL: mediaURL),
                .init(name: "EvidencePackage/\(metadataURL.lastPathComponent)", sourceURL: metadataURL)
            ]
            try zipExporter.write(entries: entries, to: stagedArchive)
            try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fileManager.moveItem(at: stagedArchive, to: destination)
            return .success(destination)
        } catch {
            return .failed(.exportWriteFailed)
        }
    }

    private func isRegularFile(_ url: URL) -> Bool {
        guard (try? fileManager.destinationOfSymbolicLink(atPath: url.path)) == nil else { return false }
        guard let attributes = try? fileManager.attributesOfItem(atPath: url.path) else { return false }
        return attributes[.type] as? FileAttributeType == .typeRegular
    }

    private func safeArtifactName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." &&
            !name.contains("/") && !name.contains("\\") &&
            URL(fileURLWithPath: name).lastPathComponent == name
    }
}
