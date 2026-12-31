import AVFoundation
import Foundation

/// 봉인 전 원본을 증거 패키지로 만든다. 정상 정지와 중단된 녹화 복구가 같은 경로를 쓴다.
struct VideoRecordingSealer {
    enum SealError: Error, Equatable {
        case journalMissing
        case pipeline(VideoEvidenceCapturePipelineErrorV2)
        case claimUnreadable
    }

    struct Output {
        let packageDirectory: URL
        let claim: VideoEvidenceClaimV2
    }

    let staging: VideoRecordingStaging
    var finalizer: VideoEvidencePackageFinalizerV2 = .init()
    var now: () -> Date = Date.init

    /// 실패하면 원본과 기록 파일을 그대로 남긴다.
    func seal(_ id: UUID) async -> Result<Output, SealError> {
        guard let journal = staging.journal(id) else { return .failure(.journalMissing) }

        let mediaURL = staging.mediaURL(id)
        let audioTracks = try? await AVURLAsset(url: mediaURL).loadTracks(withMediaType: .audio)
        let pipeline = VideoEvidenceCapturePipelineV2(
            rootDirectory: staging.root,
            metadata: journal.metadata,
            // 녹화 식별자를 패키지 식별자로 써서, 봉인 직후 종료돼도 같은 녹화가 두 번 봉인되지 않게 한다.
            packageIDProvider: { id },
            finalizer: finalizer
        )
        let result = pipeline.publish(.init(
            stagedVideoURL: mediaURL,
            capturedAtUTC: journal.captureStartedAtUTC,
            finalizedAtUTC: Self.utcString(from: now()),
            audioObservation: VideoAudioPermissionPolicy.observation(
                microphone: journal.microphoneAuthorization,
                audioIncluded: !(audioTracks ?? []).isEmpty
            ),
            location: journal.location
        ))

        switch result {
        case let .failed(error):
            return .failure(.pipeline(error))
        case let .completed(packageDirectory, _):
            staging.remove(id)
            guard let data = try? Data(contentsOf: packageDirectory.appendingPathComponent("claim.json")),
                  let claim = try? JSONDecoder().decode(VideoEvidenceClaimV2.self, from: data) else {
                return .failure(.claimUnreadable)
            }
            _ = await EvidenceThumbnailStore.cacheVideoThumbnail(
                from: packageDirectory.appendingPathComponent(claim.media.fileName),
                forRecordID: EvidenceRecordIndexer.videoRecordID(claim.packageID)
            )
            return .success(.init(packageDirectory: packageDirectory, claim: claim))
        }
    }

    static func utcString(from date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }
}

/// 영상 첫 프레임의 기기 시각을 구한다.
/// 선녹화가 있으면 영상은 버튼을 누른 때보다 먼저 시작하므로, 누른 시각을 촬영 시각으로 적으면 어긋난다.
enum VideoCaptureStartClock {
    static func firstFrameDate(
        now: Date,
        clockNow: CMTime,
        firstFrameTime: CMTime,
        maximumLead: TimeInterval
    ) -> Date? {
        let lead = CMTimeGetSeconds(CMTimeSubtract(clockNow, firstFrameTime))
        guard lead.isFinite, lead >= 0, lead <= maximumLead else { return nil }
        return now.addingTimeInterval(-lead)
    }
}
