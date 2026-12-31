import Foundation
import Observation
import SwiftData
import os

/// 봉인하지 못하고 남은 원본 영상을 다시 봉인하거나, 사용자가 꺼내고 지울 수 있게 한다.
@Observable
@MainActor
final class PendingVideoRecoveryStore {
    static let shared = PendingVideoRecoveryStore(root: { FileStorage.videoEvidencePackageRoot })

    struct Item: Identifiable, Equatable {
        let id: UUID
        let mediaURL: URL
        /// 촬영 시각 기록이 없으면 nil. 추측해서 채우지 않는다.
        let startedAt: Date?
        let byteCount: Int64
    }

    private(set) var items: [Item] = []
    private(set) var isWorking = false

    @ObservationIgnored private let root: () -> URL
    @ObservationIgnored private let makeSealer: (VideoRecordingStaging) -> VideoRecordingSealer
    @ObservationIgnored private let logger = Logger(subsystem: "com.bbdyno.app.provika", category: "Recovery")

    init(
        root: @escaping () -> URL,
        makeSealer: @escaping (VideoRecordingStaging) -> VideoRecordingSealer = { VideoRecordingSealer(staging: $0) }
    ) {
        self.root = root
        self.makeSealer = makeSealer
    }

    func refresh() {
        let staging = VideoRecordingStaging(root: root())
        items = staging.pendingIDs().map { id in
            Item(
                id: id,
                mediaURL: staging.mediaURL(id),
                startedAt: staging.journal(id).flatMap { EvidenceRecordIndexer.parseUTC($0.captureStartedAtUTC) },
                byteCount: staging.byteCount(id)
            )
        }
    }

    /// 촬영 기록이 있는 원본을 모두 다시 봉인한다. 실패한 원본은 지우지 않고 목록에 남긴다.
    func recoverAll(in context: ModelContext) async {
        guard !isWorking else { return }
        isWorking = true
        defer {
            isWorking = false
            refresh()
        }
        refresh()
        let staging = VideoRecordingStaging(root: root())
        let sealer = makeSealer(staging)
        for item in items where item.startedAt != nil {
            let id = item.id
            ActiveVideoRecordings.insert(id)
            let result = await Task.detached(priority: .utility) { await sealer.seal(id) }.value
            ActiveVideoRecordings.remove(id)
            switch result {
            case let .success(output):
                EvidenceRecordIndexer.insertIfMissing(
                    videoClaim: output.claim,
                    packageDirectory: output.packageDirectory,
                    in: context
                )
                try? context.save()
                logger.info("중단된 녹화 봉인 완료")
            case let .failure(error):
                logger.error("중단된 녹화 봉인 실패: \(String(describing: error), privacy: .public)")
            }
        }
    }

    func delete(_ item: Item) {
        guard !ActiveVideoRecordings.contains(item.id) else { return }
        VideoRecordingStaging(root: root()).remove(item.id)
        refresh()
    }
}
