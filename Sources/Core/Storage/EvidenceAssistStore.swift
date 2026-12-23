import CoreGraphics
import Foundation

/// 서명된 증거 패키지 디렉터리 바깥(`FileStorage.assistRoot/<packageKey>.assist.json`)에
/// 비파괴 보조 메타데이터(번호판 후보·하이라이트 북마크·주요 ROI·보조 영상 파일명)를 저장한다.
/// 원본 증거 패키지의 파일 구성과 해시는 1바이트도 건드리지 않는다.
struct EvidenceAssistMetadata: Codable, Equatable, Sendable {
    static let currentSchemaVersion = "1.0"

    var schemaVersion: String
    var packageKey: String
    var plateCandidates: [PlateCandidate]
    var bookmarks: [Bookmark]
    var primaryROI: NormalizedROI?
    var assistHighlightFileName: String?

    init(
        packageKey: String,
        plateCandidates: [PlateCandidate] = [],
        bookmarks: [Bookmark] = [],
        primaryROI: NormalizedROI? = nil,
        assistHighlightFileName: String? = nil
    ) {
        self.schemaVersion = Self.currentSchemaVersion
        self.packageKey = packageKey
        self.plateCandidates = plateCandidates
        self.bookmarks = bookmarks
        self.primaryROI = primaryROI
        self.assistHighlightFileName = assistHighlightFileName
    }

    struct PlateCandidate: Codable, Equatable, Sendable, Identifiable {
        var id: String { normalizedText }
        let text: String
        let normalizedText: String
        let confidence: Double
        let sharpnessScore: Double
        let boundingBox: NormalizedROI?
        let observedOffsetSeconds: Double?

        init(
            text: String,
            normalizedText: String,
            confidence: Double,
            sharpnessScore: Double,
            boundingBox: NormalizedROI? = nil,
            observedOffsetSeconds: Double? = nil
        ) {
            self.text = text
            self.normalizedText = normalizedText
            self.confidence = confidence
            self.sharpnessScore = sharpnessScore
            self.boundingBox = boundingBox
            self.observedOffsetSeconds = observedOffsetSeconds
        }
    }

    struct Bookmark: Codable, Equatable, Sendable, Identifiable {
        var id: String { "\(kind.rawValue)-\(Int((offsetSeconds * 1000).rounded()))" }
        let offsetSeconds: Double
        let kind: Kind
        let label: String

        enum Kind: String, Codable, Equatable, Sendable {
            case manual
            case watchRemote = "watch-remote"
            case autoImpact = "auto-impact"
            case autoMotion = "auto-motion"
        }

        init(offsetSeconds: Double, kind: Kind, label: String) {
            self.offsetSeconds = max(0, offsetSeconds)
            self.kind = kind
            self.label = label
        }
    }

    /// 좌상단 원점 기준 정규화 `[0, 1]` 사각형 ROI.
    struct NormalizedROI: Codable, Equatable, Sendable {
        let x: Double
        let y: Double
        let width: Double
        let height: Double

        init(x: Double, y: Double, width: Double, height: Double) {
            let clampedX = min(max(x, 0), 1)
            let clampedY = min(max(y, 0), 1)
            self.x = clampedX
            self.y = clampedY
            self.width = min(max(width, 0.01), 1 - clampedX)
            self.height = min(max(height, 0.01), 1 - clampedY)
        }

        var center: CGPoint {
            CGPoint(x: x + width * 0.5, y: y + height * 0.5)
        }

        /// Vision 정규화 좌표(좌하단 원점)로부터 좌상단 원점 `NormalizedROI`를 생성한다.
        static func fromVisionBoundingBox(_ rect: CGRect) -> NormalizedROI {
            NormalizedROI(
                x: Double(rect.origin.x),
                y: Double(1.0 - rect.origin.y - rect.size.height),
                width: Double(rect.size.width),
                height: Double(rect.size.height)
            )
        }
    }
}

enum EvidenceAssistStore {
    static func packageKey(forPackageID packageID: UUID) -> String {
        packageID.uuidString.lowercased()
    }

    static func packageKey(forRecordID recordID: String) -> String {
        let prefixes = ["video-package:", "photo-package:", "legacy-recording:"]
        var value = recordID
        for prefix in prefixes where value.hasPrefix(prefix) {
            value = String(value.dropFirst(prefix.count))
            break
        }
        return sanitizeKey(value)
    }

    static func packageKey(forPackageDirectory packageDirectory: URL) -> String {
        sanitizeKey(packageDirectory.lastPathComponent.lowercased())
    }

    static func metadataURL(forKey key: String, root: URL = FileStorage.assistRoot) -> URL {
        let safe = sanitizeKey(key)
        return root.appendingPathComponent("\(safe).assist.json", isDirectory: false)
    }

    static func highlightVideoURL(forKey key: String, root: URL = FileStorage.assistRoot) -> URL {
        let safe = sanitizeKey(key)
        return root.appendingPathComponent("\(safe)_assist_highlight.mp4", isDirectory: false)
    }

    static func load(forKey key: String, root: URL = FileStorage.assistRoot) -> EvidenceAssistMetadata? {
        let url = metadataURL(forKey: key, root: root)
        guard FileManager.default.fileExists(atPath: url.path),
              (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) == nil,
              let data = try? Data(contentsOf: url) else {
            return nil
        }
        return try? JSONDecoder().decode(EvidenceAssistMetadata.self, from: data)
    }

    static func load(forRecordID recordID: String, root: URL = FileStorage.assistRoot) -> EvidenceAssistMetadata? {
        load(forKey: packageKey(forRecordID: recordID), root: root)
    }

    static func save(
        _ metadata: EvidenceAssistMetadata,
        root: URL = FileStorage.assistRoot
    ) throws {
        let dir = FileStorage.ensureDirectoryExcludedFromBackup(root)
        let url = metadataURL(forKey: metadata.packageKey, root: dir)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(metadata)
        try data.write(to: url, options: [.atomic])
        FileStorage.applyBackupExclusion(to: url)
    }

    @discardableResult
    static func appendBookmark(
        _ bookmark: EvidenceAssistMetadata.Bookmark,
        forKey key: String,
        root: URL = FileStorage.assistRoot
    ) throws -> EvidenceAssistMetadata {
        let safeKey = sanitizeKey(key)
        var current = load(forKey: safeKey, root: root) ?? EvidenceAssistMetadata(packageKey: safeKey)
        current.bookmarks.append(bookmark)
        current.bookmarks.sort { $0.offsetSeconds < $1.offsetSeconds }
        try save(current, root: root)
        return current
    }

    @discardableResult
    static func recordHighlightClip(
        fileName: String,
        forKey key: String,
        root: URL = FileStorage.assistRoot
    ) throws -> EvidenceAssistMetadata {
        let safeKey = sanitizeKey(key)
        var current = load(forKey: safeKey, root: root) ?? EvidenceAssistMetadata(packageKey: safeKey)
        current.assistHighlightFileName = fileName
        try save(current, root: root)
        return current
    }

    static func searchIndexTokens(root: URL = FileStorage.assistRoot) -> [String: String] {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return [:]
        }
        var result: [String: String] = [:]
        for url in urls where url.lastPathComponent.hasSuffix(".assist.json") {
            guard let data = try? Data(contentsOf: url),
                  let meta = try? JSONDecoder().decode(EvidenceAssistMetadata.self, from: data) else {
                continue
            }
            let combined = (
                meta.plateCandidates.map(\.text)
                + meta.plateCandidates.map(\.normalizedText)
                + meta.bookmarks.map(\.label)
            ).joined(separator: " ")
            if !combined.isEmpty {
                result[meta.packageKey] = CommittedTextTransformPolicy.transform(combined, markedText: false).searchToken
            }
        }
        return result
    }

    private static func sanitizeKey(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "unknown" }
        return trimmed
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: "..", with: "_")
    }
}
