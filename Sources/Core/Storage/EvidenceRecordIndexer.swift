import Foundation
import SwiftData

/// 검증을 마친 패키지의 클레임을 갤러리 색인으로 옮긴다. 촬영 직후 저장, 누락 복구, 중단된 녹화 복구가 함께 쓴다.
enum EvidenceRecordIndexer {
    static func photoRecordID(_ packageID: UUID) -> String {
        "photo-package:\(packageID.uuidString.lowercased())"
    }

    static func videoRecordID(_ packageID: UUID) -> String {
        "video-package:\(packageID.uuidString.lowercased())"
    }

    /// 촬영 시각을 읽을 수 없으면 현재 시각으로 채우지 않고 넣지 않는다.
    /// 같은 식별자가 이미 있으면 신고 여부 같은 사용자 값을 덮지 않도록 넣지 않는다.
    @MainActor
    @discardableResult
    static func insertIfMissing(
        photoClaim claim: PhotoEvidenceClaimV2,
        packageDirectory: URL,
        in context: ModelContext
    ) -> EvidenceRecord? {
        let id = photoRecordID(claim.packageID)
        guard let capturedAt = parseUTC(claim.capture.deviceTime), !exists(id, in: context) else { return nil }
        let record = EvidenceRecord(
            id: id,
            schemaVersion: 2,
            capturedAt: capturedAt,
            evidenceKindRawValue: EvidenceKind.photoEvidence.rawValue,
            verificationStateRawValue: EvidenceVerificationState.verified.rawValue,
            packagePath: packageDirectory.path,
            contentHash: claim.media.sha256,
            startLatitude: claim.location?.lat,
            startLongitude: claim.location?.lng,
            userNote: claim.context?.note
        )
        context.insert(record)
        return record
    }

    @MainActor
    @discardableResult
    static func insertIfMissing(
        videoClaim claim: VideoEvidenceClaimV2,
        packageDirectory: URL,
        in context: ModelContext
    ) -> EvidenceRecord? {
        let id = videoRecordID(claim.packageID)
        guard let capturedAt = parseUTC(claim.capture.deviceTimeUTC), !exists(id, in: context) else { return nil }
        let duration = Double(claim.videoTrack.durationMilliseconds) / 1_000.0
        let record = EvidenceRecord(
            id: id,
            schemaVersion: 2,
            capturedAt: capturedAt,
            evidenceKindRawValue: EvidenceKind.videoEvidence.rawValue,
            verificationStateRawValue: EvidenceVerificationState.verified.rawValue,
            packagePath: packageDirectory.path,
            contentHash: claim.media.sha256,
            duration: duration >= 0 ? duration : nil,
            startLatitude: claim.location?.lat,
            startLongitude: claim.location?.lng,
            userNote: claim.context?.note
        )
        context.insert(record)
        return record
    }

    static func parseUTC(_ value: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: value) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: value)
    }

    @MainActor
    private static func exists(_ id: String, in context: ModelContext) -> Bool {
        var descriptor = FetchDescriptor<EvidenceRecord>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return ((try? context.fetchCount(descriptor)) ?? 0) > 0
    }
}
