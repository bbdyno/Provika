//
//  EvidenceDetailView.swift
//  Provika
//

import AVFoundation
import AVKit
import SwiftData
import SwiftUI
import UIKit

/// 통합 `EvidenceRecord`(사진 V2·영상 V2·레거시 V1)를 디스크 바이트 기준으로 실시간 재검증하고,
/// 기계 보조 번호판 후보·북마크 탐색·검증된 ZIP+PDF 내보내기·2.5배 확대/0.35배 슬로모션 보조 영상·
/// 신고 포털 원탭 요약 복사+MP4 내보내기·프라이버시 모자이크 사본 내보내기·`EvidenceDataSafety` 안전 삭제를 제공한다.
struct EvidenceDetailView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    let record: EvidenceRecord

    @State private var player: AVPlayer?
    @State private var photoImage: UIImage?
    @State private var resolvedMediaURL: URL?
    @State private var signatureValid: Bool?
    @State private var resolvedHash: String = ""
    @State private var resolvedDuration: TimeInterval?
    @State private var resolvedPixelDimensions: String?
    @State private var resolvedLatitude: Double?
    @State private var resolvedLongitude: Double?
    @State private var assistMetadata: EvidenceAssistMetadata?
    @State private var showDeleteConfirm = false
    @State private var activeOperation: ActiveExportOperation?
    @State private var portalCopiedBannerVisible = false
    @State private var exportedShareFile: ExportedShareItem?
    @State private var exportErrorMessage: String?

    private enum ActiveExportOperation: Equatable {
        case originalMedia
        case packageZip
        case assistClip
        case portalCopy
        case privacyBlur
    }

    private var isPhoto: Bool {
        record.evidenceKind == .photoEvidence
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                mediaPreviewCard
                metadataCard

                if let plates = assistMetadata?.plateCandidates, !plates.isEmpty {
                    plateCandidatesCard(plates)
                }

                if let bookmarks = assistMetadata?.bookmarks, !bookmarks.isEmpty {
                    bookmarksCard(bookmarks)
                }

                integrityCard

                if portalCopiedBannerVisible {
                    HStack(spacing: 6) {
                        Image(systemName: "doc.on.clipboard.fill")
                        Text(ProvikaStrings.Localizable.Gallery.Export.portalCopied)
                            .font(.footnote.weight(.semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.green.opacity(0.88), in: RoundedRectangle(cornerRadius: 10))
                }

                actionButtons

                Text(ProvikaStrings.Localizable.Gallery.Detail.assistNote)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
            }
            .padding(.horizontal)
            .padding(.top)
            .padding(.bottom, 36)
        }
        .navigationTitle(record.id)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: record.id) {
            await loadAndVerifyFromDisk()
        }
        .onDisappear {
            player?.pause()
        }
        .sheet(item: $exportedShareFile) { item in
            EvidenceShareActivitySheet(activityItems: item.items) {
                exportedShareFile = nil
            }
        }
        .alert(
            ProvikaStrings.Localizable.Common.delete,
            isPresented: $showDeleteConfirm
        ) {
            Button(ProvikaStrings.Localizable.Common.cancel, role: .cancel) {}
            Button(ProvikaStrings.Localizable.Common.delete, role: .destructive) {
                deleteEvidence()
            }
        } message: {
            Text(ProvikaStrings.Localizable.Gallery.Detail.Delete.confirm)
        }
        .alert(
            ProvikaStrings.Localizable.Common.share,
            isPresented: Binding(
                get: { exportErrorMessage != nil },
                set: { if !$0 { exportErrorMessage = nil } }
            )
        ) {
            Button(ProvikaStrings.Localizable.Common.ok, role: .cancel) {
                exportErrorMessage = nil
            }
        } message: {
            if let exportErrorMessage {
                Text(exportErrorMessage)
            }
        }
    }

    @ViewBuilder
    private var mediaPreviewCard: some View {
        #if DEBUG
        if ScreenshotFixtures.isEnabled,
           let data = record.thumbnailData,
           let image = UIImage(data: data) {
            Image(uiImage: image)
                .resizable()
                .aspectRatio(16.0 / 9.0, contentMode: .fill)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 12))
        } else {
            liveMediaPreview
        }
        #else
        liveMediaPreview
        #endif
    }

    @ViewBuilder
    private var liveMediaPreview: some View {
        if isPhoto {
            if let photoImage {
                Image(uiImage: photoImage)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: 420)
                    .background(Color(.systemGray6))
                    .clipShape(RoundedRectangle(cornerRadius: 12))
            } else {
                placeholderCard
            }
        } else if let player {
            VideoPlayer(player: player)
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 12))
        } else {
            placeholderCard
        }
    }

    private var placeholderCard: some View {
        Rectangle()
            .fill(Color(.systemGray5))
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay {
                ProgressView()
            }
    }

    private var metadataCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label {
                Text(record.capturedAt, style: .date)
                + Text(verbatim: " ")
                + Text(record.capturedAt, style: .time)
            } icon: {
                Image(systemName: "calendar")
            }
            .font(.system(.body, design: .monospaced))

            if let duration = resolvedDuration ?? record.duration, !isPhoto {
                Label {
                    Text(verbatim: String(format: "%.1f s", duration))
                } icon: {
                    Image(systemName: "timer")
                }
                .font(.system(.body, design: .monospaced))
            }

            if let dims = resolvedPixelDimensions {
                Label {
                    Text(verbatim: dims)
                } icon: {
                    Image(systemName: isPhoto ? "photo" : "aspectratio")
                }
                .font(.system(.body, design: .monospaced))
            }

            if let lat = resolvedLatitude ?? record.startLatitude,
               let lng = resolvedLongitude ?? record.startLongitude {
                Label {
                    Text(verbatim: String(format: "%.4f, %.4f", lat, lng))
                } icon: {
                    Image(systemName: "location")
                }
                .font(.system(.body, design: .monospaced))
            }

            if let note = record.userNote, !note.isEmpty {
                Label {
                    Text(verbatim: note)
                } icon: {
                    Image(systemName: "note.text")
                }
                .font(.subheadline)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.systemGray6))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private func plateCandidatesCard(_ candidates: [EvidenceAssistMetadata.PlateCandidate]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(ProvikaStrings.Localizable.Gallery.Detail.plateCandidates)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            ForEach(candidates) { candidate in
                HStack {
                    Image(systemName: "viewfinder")
                        .foregroundStyle(.cyan)
                    Text(verbatim: candidate.text)
                        .font(.system(.body, design: .monospaced).weight(.semibold))
                        .textSelection(.enabled)
                    Spacer()
                    let pct = Int((min(max(candidate.confidence, 0), 1) * 100).rounded())
                    Text(verbatim: "\(pct)%")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.systemGray6))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private func bookmarksCard(_ bookmarks: [EvidenceAssistMetadata.Bookmark]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(ProvikaStrings.Localizable.Gallery.Detail.bookmarks)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            ForEach(bookmarks) { bookmark in
                Button {
                    seekPlayer(to: bookmark.offsetSeconds)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "bookmark.fill")
                            .foregroundStyle(.orange)
                        Text(verbatim: Self.formatOffset(bookmark.offsetSeconds))
                            .font(.system(.subheadline, design: .monospaced).weight(.semibold))
                        Text(verbatim: bookmark.label)
                            .font(.subheadline)
                            .foregroundStyle(.primary)
                        Spacer()
                        Image(systemName: "play.circle")
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                }
                .buttonStyle(.plain)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.systemGray6))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private var integrityCard: some View {
        let displayHash = resolvedHash.isEmpty ? (record.contentHash ?? "") : resolvedHash
        return VStack(alignment: .leading, spacing: 8) {
            Text(ProvikaStrings.Localizable.Gallery.Detail.hash)
                .font(.caption)
                .foregroundStyle(.secondary)

            if !displayHash.isEmpty {
                Text(verbatim: displayHash)
                    .font(.system(.caption2, design: .monospaced))
                    .textSelection(.enabled)
            }

            if let valid = signatureValid {
                HStack {
                    Image(systemName: valid ? "checkmark.shield.fill" : "xmark.shield.fill")
                        .foregroundStyle(valid ? .green : .red)
                    Text(valid
                        ? ProvikaStrings.Localizable.Gallery.Detail.Signature.valid
                        : ProvikaStrings.Localizable.Gallery.Detail.Signature.invalid
                    )
                    .font(.system(.body, design: .monospaced))
                    .foregroundStyle(valid ? .green : .red)
                }
            } else {
                ProgressView()
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.systemGray6))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(ProvikaStrings.Localizable.Gallery.Detail.hash)
        .accessibilityValue(
            signatureValid == true
                ? ProvikaStrings.Localizable.Gallery.Detail.Signature.valid
                : ProvikaStrings.Localizable.Gallery.Detail.Signature.invalid
        )
        .accessibilityIdentifier("evidenceVerificationCard")
    }

    private var actionButtons: some View {
        let isBusy = activeOperation != nil
        return VStack(spacing: 10) {
            // 0) 원본 영상·사진 바로 공유 (사진 앱 저장, 파일 저장, 메신저 전송)
            Button {
                Task { await shareOriginalMedia() }
            } label: {
                HStack {
                    if activeOperation == .originalMedia {
                        ProgressView()
                    }
                    Label(
                        ProvikaStrings.Localizable.Gallery.Export.original,
                        systemImage: "square.and.arrow.up"
                    )
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(isBusy || resolvedMediaURL == nil)
            .accessibilityLabel(ProvikaStrings.Localizable.Gallery.Export.original)
            .accessibilityIdentifier("shareOriginalMediaButton")

            // 1) 검증된 증거 패키지(ZIP + PDF 보고서)
            Button {
                Task { await exportVerifiedPackage() }
            } label: {
                HStack {
                    if activeOperation == .packageZip {
                        ProgressView()
                    }
                    Label(
                        ProvikaStrings.Localizable.Gallery.Export.package,
                        systemImage: "shippingbox.and.arrow.backward.fill"
                    )
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .disabled(isBusy || signatureValid == false)
            .accessibilityLabel(ProvikaStrings.Localizable.Gallery.Export.package)
            .accessibilityIdentifier("exportEvidencePackageButton")

            // 2) 2.5배 확대 & 0.35배 슬로모션 하이라이트 보조 클립 (영상 전용)
            if !isPhoto {
                Button {
                    Task { await exportZoomSlowMoAssist() }
                } label: {
                    HStack {
                        if activeOperation == .assistClip {
                            ProgressView()
                        }
                        Label(
                            ProvikaStrings.Localizable.Gallery.Export.assist,
                            systemImage: "plus.magnifyingglass"
                        )
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(isBusy || resolvedMediaURL == nil)
                .accessibilityLabel(ProvikaStrings.Localizable.Gallery.Export.assist)
                .accessibilityIdentifier("exportAssistClipButton")
            }

            // 3) 안전신문고 등 신고 포털 원탭 요약 복사 & 범용 MP4/JPG 내보내기
            Button {
                Task { await exportPortalSubmissionCopy() }
            } label: {
                HStack {
                    if activeOperation == .portalCopy {
                        ProgressView()
                    }
                    Label(
                        ProvikaStrings.Localizable.Gallery.Export.portal,
                        systemImage: "doc.on.doc.fill"
                    )
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(isBusy || resolvedMediaURL == nil)
            .accessibilityLabel(ProvikaStrings.Localizable.Gallery.Export.portal)
            .accessibilityIdentifier("exportPortalCopyButton")

            // 4) 얼굴·주변 번호판 프라이버시 모자이크 공유 사본
            Button {
                Task { await exportPrivacyBlurredCopy() }
            } label: {
                HStack {
                    if activeOperation == .privacyBlur {
                        ProgressView()
                    }
                    Label(
                        ProvikaStrings.Localizable.Gallery.Export.privacyBlur,
                        systemImage: "eye.slash.fill"
                    )
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(isBusy || resolvedMediaURL == nil)
            .accessibilityLabel(ProvikaStrings.Localizable.Gallery.Export.privacyBlur)
            .accessibilityIdentifier("exportPrivacyBlurButton")

            // 5) 신고 완료 표시
            if !record.isReported {
                Button {
                    markAsReported()
                } label: {
                    Label(
                        ProvikaStrings.Localizable.Gallery.Detail.markReported,
                        systemImage: "flag.fill"
                    )
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.blue)
            } else {
                Label(ProvikaStrings.Localizable.Gallery.Detail.reported, systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .frame(maxWidth: .infinity)
                    .accessibilityLabel(ProvikaStrings.Localizable.Gallery.Detail.reported)
                    .accessibilityValue(ProvikaStrings.Localizable.Gallery.Detail.reported)
            }

            // 6) 안전 삭제
            Button(role: .destructive) {
                showDeleteConfirm = true
            } label: {
                Label(ProvikaStrings.Localizable.Common.delete, systemImage: "trash")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(isBusy)
        }
    }

    // MARK: - Live Verification & Loading

    private func loadAndVerifyFromDisk() async {
        #if DEBUG
        if ScreenshotFixtures.isEnabled {
            resolvedHash = record.contentHash ?? ""
            resolvedDuration = record.duration
            resolvedPixelDimensions = "1920 × 1080"
            resolvedLatitude = record.startLatitude
            resolvedLongitude = record.startLongitude
            assistMetadata = EvidenceAssistMetadata(
                packageKey: record.id,
                plateCandidates: [
                    .init(
                        text: "12가 3456",
                        normalizedText: "12가3456",
                        confidence: 0.94,
                        sharpnessScore: 340,
                        observedOffsetSeconds: 18.0
                    )
                ],
                bookmarks: [
                    .init(
                        offsetSeconds: 18.0,
                        kind: .manual,
                        label: ProvikaStrings.Localizable.Camera.Bookmark.label
                    )
                ]
            )
            signatureValid = true
            return
        }
        #endif

        let recordID = record.id
        let kind = record.evidenceKind
        let packagePath = record.packagePath
        let legacyMediaPath = record.legacyMediaPath
        let legacyMetadataPath = record.legacyMetadataPath
        let fallbackHash = record.contentHash ?? ""

        struct LoadedDetail {
            let valid: Bool
            let hash: String
            let mediaURL: URL?
            let photoData: Data?
            let duration: TimeInterval?
            let dimensions: String?
            let lat: Double?
            let lng: Double?
            let assist: EvidenceAssistMetadata?
        }

        let loaded = await Task.detached(priority: .userInitiated) { () -> LoadedDetail in
            let assist = EvidenceAssistStore.load(forRecordID: recordID)

            switch kind {
            case .photoEvidence:
                guard let packagePath else {
                    return LoadedDetail(valid: false, hash: fallbackHash, mediaURL: nil, photoData: nil, duration: nil, dimensions: nil, lat: nil, lng: nil, assist: assist)
                }
                let packageURL = FileStorage.resolveMediaURL(storedPath: packagePath)
                let verified = PhotoEvidencePackageVerifierV2().verify(packageDirectory: packageURL) == .valid
                let claimData = try? Data(contentsOf: packageURL.appendingPathComponent("claim.json"))
                let claim = claimData.flatMap { try? JSONDecoder().decode(PhotoEvidenceClaimV2.self, from: $0) }
                let mediaURL = claim.map { packageURL.appendingPathComponent($0.media.fileName) }
                let photoData = mediaURL.flatMap { try? Data(contentsOf: $0) }
                let dims = claim.map { "\($0.media.pixelWidth) × \($0.media.pixelHeight)" }
                return LoadedDetail(
                    valid: verified,
                    hash: claim?.media.sha256 ?? fallbackHash,
                    mediaURL: mediaURL,
                    photoData: photoData,
                    duration: nil,
                    dimensions: dims,
                    lat: claim?.location?.lat,
                    lng: claim?.location?.lng,
                    assist: assist
                )

            case .videoEvidence:
                guard let packagePath else {
                    return LoadedDetail(valid: false, hash: fallbackHash, mediaURL: nil, photoData: nil, duration: nil, dimensions: nil, lat: nil, lng: nil, assist: assist)
                }
                let packageURL = FileStorage.resolveMediaURL(storedPath: packagePath)
                let verified = VideoEvidencePackageVerifierV2().verify(packageDirectory: packageURL) == .valid
                let claimData = try? Data(contentsOf: packageURL.appendingPathComponent("claim.json"))
                let claim = claimData.flatMap { try? JSONDecoder().decode(VideoEvidenceClaimV2.self, from: $0) }
                let mediaURL = claim.map { packageURL.appendingPathComponent($0.media.fileName) }
                let dur = claim.map { Double($0.videoTrack.durationMilliseconds) / 1_000.0 }
                let dims: String? = {
                    if let w = claim?.videoTrack.width, let h = claim?.videoTrack.height {
                        return "\(w) × \(h)"
                    }
                    return nil
                }()
                return LoadedDetail(
                    valid: verified,
                    hash: claim?.media.sha256 ?? fallbackHash,
                    mediaURL: mediaURL,
                    photoData: nil,
                    duration: dur,
                    dimensions: dims,
                    lat: claim?.location?.lat,
                    lng: claim?.location?.lng,
                    assist: assist
                )

            case .videoRecording, .unknown:
                guard let legacyMediaPath, let legacyMetadataPath else {
                    return LoadedDetail(valid: false, hash: fallbackHash, mediaURL: nil, photoData: nil, duration: nil, dimensions: nil, lat: nil, lng: nil, assist: assist)
                }
                let mediaURL = FileStorage.resolveMediaURL(storedPath: legacyMediaPath)
                let metadataURL = FileStorage.resolveMediaURL(storedPath: legacyMetadataPath)
                let verified = EvidencePackageVerifier().verify(mediaURL: mediaURL, metadataURL: metadataURL) == .verified
                let metaData = try? Data(contentsOf: metadataURL)
                let meta = metaData.flatMap { try? JSONDecoder().decode(RecordingMetadata.self, from: $0) }
                return LoadedDetail(
                    valid: verified,
                    hash: meta?.integrity?.hash ?? fallbackHash,
                    mediaURL: FileManager.default.fileExists(atPath: mediaURL.path) ? mediaURL : nil,
                    photoData: nil,
                    duration: meta?.recording.duration,
                    dimensions: meta?.recording.resolution,
                    lat: meta?.locationTrack.first?.lat,
                    lng: meta?.locationTrack.first?.lng,
                    assist: assist
                )
            }
        }.value

        signatureValid = loaded.valid
        resolvedHash = loaded.hash
        resolvedMediaURL = loaded.mediaURL
        resolvedDuration = loaded.duration
        resolvedPixelDimensions = loaded.dimensions
        resolvedLatitude = loaded.lat
        resolvedLongitude = loaded.lng
        assistMetadata = loaded.assist

        let newVerificationState: EvidenceVerificationState = loaded.valid ? .verified : .failed
        if record.verificationStateRawValue != newVerificationState.rawValue {
            record.verificationStateRawValue = newVerificationState.rawValue
            record.updatedAt = Date()
            try? modelContext.save()
        }

        if isPhoto, let data = loaded.photoData {
            photoImage = UIImage(data: data)
        } else if !isPhoto, let url = loaded.mediaURL, FileManager.default.fileExists(atPath: url.path) {
            configureNonInterruptingPlaybackAudioIfIdle()
            let avPlayer = AVPlayer(url: url)
            avPlayer.audiovisualBackgroundPlaybackPolicy = .pauses
            player = avPlayer
        }
    }

    private func seekPlayer(to seconds: Double) {
        guard let player else { return }
        let target = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        player.play()
    }

    private func configureNonInterruptingPlaybackAudioIfIdle() {
        let audioSession = AVAudioSession.sharedInstance()
        try? audioSession.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
        try? audioSession.setActive(true)
    }

    // MARK: - Exports

    private var sanitizedExportBaseName: String {
        record.id
            .replacingOccurrences(of: ":", with: "-")
            .replacingOccurrences(of: "/", with: "-")
    }

    private func makeTemporaryExportDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("ProvikaExports-\(UUID().uuidString)", isDirectory: true)
    }

    private func shareOriginalMedia() async {
        guard activeOperation == nil, let mediaURL = resolvedMediaURL else { return }
        activeOperation = .originalMedia
        defer { activeOperation = nil }

        let directory = makeTemporaryExportDirectory()
        let baseName = sanitizedExportBaseName
        do {
            let copy = try await Task.detached(priority: .userInitiated) {
                try EvidenceExportService.copyOriginalMedia(
                    mediaURL: mediaURL,
                    destinationDirectory: directory,
                    baseName: baseName
                )
            }.value
            exportedShareFile = ExportedShareItem(items: [copy])
        } catch {
            exportErrorMessage = ProvikaStrings.Localizable.Error.Export.failed("original-copy-failed")
        }
    }

    private func exportVerifiedPackage() async {
        guard activeOperation == nil else { return }
        activeOperation = .packageZip
        defer { activeOperation = nil }

        let kind = record.evidenceKind
        let packagePath = record.packagePath
        let legacyMediaPath = record.legacyMediaPath
        let legacyMetadataPath = record.legacyMetadataPath
        let destination = makeTemporaryExportDirectory().appendingPathComponent("\(sanitizedExportBaseName).zip")
        let language = EvidenceReportLanguage.current()

        let outcome = await Task.detached(priority: .userInitiated) { () -> EvidenceExportService.Outcome in
            let service = EvidenceExportService()
            switch kind {
            case .photoEvidence:
                guard let packagePath else { return .failed(.invalidFrozenPackage) }
                return service.exportPhotoPackage(
                    packageDirectory: FileStorage.resolveMediaURL(storedPath: packagePath),
                    destination: destination,
                    reportLanguage: language
                )
            case .videoEvidence:
                guard let packagePath else { return .failed(.invalidFrozenPackage) }
                return service.exportVideoPackage(
                    packageDirectory: FileStorage.resolveMediaURL(storedPath: packagePath),
                    destination: destination,
                    reportLanguage: language
                )
            case .videoRecording, .unknown:
                guard let legacyMediaPath, let legacyMetadataPath else {
                    return .failed(.invalidFrozenPackage)
                }
                return service.exportLegacyPackage(
                    mediaURL: FileStorage.resolveMediaURL(storedPath: legacyMediaPath),
                    metadataURL: FileStorage.resolveMediaURL(storedPath: legacyMetadataPath),
                    destination: destination
                )
            }
        }.value

        switch outcome {
        case let .success(url):
            exportedShareFile = ExportedShareItem(items: [url])
        case let .failed(reason):
            exportErrorMessage = ProvikaStrings.Localizable.Error.Export.failed(reason.rawValue)
        }
    }

    private func exportZoomSlowMoAssist() async {
        guard activeOperation == nil, let mediaURL = resolvedMediaURL, !isPhoto else { return }
        activeOperation = .assistClip
        defer { activeOperation = nil }

        let sha = resolvedHash.isEmpty ? (record.contentHash ?? "") : resolvedHash
        let assist = assistMetadata
        let key = EvidenceAssistStore.packageKey(forRecordID: record.id)
        let destination = makeTemporaryExportDirectory()
            .appendingPathComponent("\(sanitizedExportBaseName)-assist-0.35x.mp4")

        do {
            let output = try await Task.detached(priority: .userInitiated) {
                try await EvidenceAssistMediaProcessor.generateZoomSlowMoAssistClip(
                    sourceVideoURL: mediaURL,
                    originalSHA256: sha,
                    assist: assist,
                    packageKey: key,
                    destinationURL: destination
                )
            }.value
            assistMetadata = EvidenceAssistStore.load(forKey: key)
            exportedShareFile = ExportedShareItem(items: [output])
        } catch {
            exportErrorMessage = ProvikaStrings.Localizable.Error.Export.failed("assist-clip-failed")
        }
    }

    private func exportPortalSubmissionCopy() async {
        guard activeOperation == nil, let mediaURL = resolvedMediaURL else { return }
        activeOperation = .portalCopy
        defer { activeOperation = nil }

        let sha = resolvedHash.isEmpty ? (record.contentHash ?? "") : resolvedHash
        let summary = EvidenceAssistMediaProcessor.formatPortalSummary(
            capturedAt: record.capturedAt,
            latitude: resolvedLatitude ?? record.startLatitude,
            longitude: resolvedLongitude ?? record.startLongitude,
            sha256: sha,
            note: record.userNote,
            assist: assistMetadata
        )
        UIPasteboard.general.string = summary
        portalCopiedBannerVisible = true

        let photoFlag = isPhoto
        let dir = makeTemporaryExportDirectory()
        let baseName = sanitizedExportBaseName

        do {
            let mediaCopy = try await Task.detached(priority: .userInitiated) {
                try await EvidenceAssistMediaProcessor.exportPortalCompatibleMedia(
                    sourceMediaURL: mediaURL,
                    isPhoto: photoFlag,
                    destinationDirectory: dir,
                    baseName: baseName
                )
            }.value
            exportedShareFile = ExportedShareItem(items: [mediaCopy])
        } catch {
            exportErrorMessage = ProvikaStrings.Localizable.Error.Export.failed("portal-export-failed")
        }
    }

    private func exportPrivacyBlurredCopy() async {
        guard activeOperation == nil, let mediaURL = resolvedMediaURL else { return }
        activeOperation = .privacyBlur
        defer { activeOperation = nil }

        let assist = assistMetadata
        let photoFlag = isPhoto
        let ext = photoFlag ? "jpg" : "mp4"
        let destination = makeTemporaryExportDirectory()
            .appendingPathComponent("\(sanitizedExportBaseName)-privacy-blurred.\(ext)")

        do {
            let output = try await Task.detached(priority: .userInitiated) {
                if photoFlag {
                    return try EvidenceAssistMediaProcessor.generatePrivacyBlurredPhoto(
                        sourcePhotoURL: mediaURL,
                        assist: assist,
                        destinationURL: destination
                    )
                } else {
                    return try await EvidenceAssistMediaProcessor.generatePrivacyBlurredVideo(
                        sourceVideoURL: mediaURL,
                        assist: assist,
                        destinationURL: destination
                    )
                }
            }.value
            exportedShareFile = ExportedShareItem(items: [output])
        } catch {
            exportErrorMessage = ProvikaStrings.Localizable.Error.Export.failed("privacy-blur-failed")
        }
    }

    private func markAsReported() {
        let now = Date()
        record.isReported = true
        record.reportedAt = now
        record.updatedAt = now
        if let legacyID = record.legacySourceIdentifier {
            var descriptor = FetchDescriptor<Recording>(predicate: #Predicate { $0.id == legacyID })
            descriptor.fetchLimit = 1
            if let linked = try? modelContext.fetch(descriptor).first {
                linked.isReported = true
                linked.reportedAt = now
            }
        }
        try? modelContext.save()
    }

    private func deleteEvidence() {
        player?.pause()
        player = nil
        AutoDeleteService.deleteEvidenceRecord(record, in: modelContext)
        try? modelContext.save()
        dismiss()
    }

    private static func formatOffset(_ seconds: Double) -> String {
        let safe = max(0, seconds)
        let mins = Int(safe) / 60
        let rem = safe - Double(mins * 60)
        return String(format: "%02d:%04.1f", mins, rem)
    }
}

private struct ExportedShareItem: Identifiable {
    let id = UUID()
    let items: [Any]
}

private struct EvidenceShareActivitySheet: UIViewControllerRepresentable {
    let activityItems: [Any]
    var onComplete: () -> Void = {}

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in
            onComplete()
        }
        return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
