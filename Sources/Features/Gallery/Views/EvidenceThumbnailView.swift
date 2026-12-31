//
//  EvidenceThumbnailView.swift
//  Provika
//

import SwiftUI
import UIKit

/// 세로·가로 비율 왜곡 및 터치 영역 오버플로 없이 16:9 중앙 크롭으로
/// 사진 V2·영상 V2·레거시 증거 썸네일과 검증·시간·신고 배지를 표시한다.
struct EvidenceThumbnailView: View {
    let record: EvidenceRecord
    @State private var loadedThumbnailData: Data?

    private var isPhoto: Bool {
        record.evidenceKind == .photoEvidence
    }

    private var verificationState: EvidenceVerificationState {
        record.verificationState
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                Color(.systemGray5)

                if let data = loadedThumbnailData ?? record.thumbnailData,
                   let uiImage = UIImage(data: data) {
                    Image(uiImage: uiImage)
                        .resizable()
                        .scaledToFill()
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .clipped()
                } else {
                    Image(systemName: isPhoto ? "photo" : "video")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .clipped()
            .allowsHitTesting(false)
        }
        .aspectRatio(16.0 / 9.0, contentMode: .fit)
        .overlay(alignment: .topTrailing) {
            verificationBadge
                .padding(6)
                .allowsHitTesting(false)
        }
        .overlay(alignment: .bottomLeading) {
            if record.isReported {
                reportedBadge
                    .padding(6)
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            mediaBadge
                .padding(6)
                .allowsHitTesting(false)
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .contentShape(RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(ProvikaStrings.Localizable.Gallery.Recording.Accessibility.label)
        .accessibilityHint(ProvikaStrings.Localizable.Gallery.Recording.Accessibility.hint)
        .accessibilityValue(spokenAccessibilityValue)
        .accessibilityIdentifier("evidenceThumbnail.\(record.id)")
        .task(id: record.id) {
            await loadThumbnailIfNeeded()
        }
    }

    private var verificationBadge: some View {
        let iconName: String
        let symbolText: String
        let badgeColor: Color

        switch verificationState {
        case .verified:
            iconName = "checkmark.shield.fill"
            symbolText = "✓"
            badgeColor = .green
        case .failed:
            iconName = "xmark.shield.fill"
            symbolText = "✗"
            badgeColor = .red
        case .unverified, .unknown:
            iconName = "shield.fill"
            symbolText = "…"
            badgeColor = .gray
        }

        return HStack(spacing: 2) {
            Image(systemName: iconName)
                .font(.caption2)
            Text(verbatim: symbolText)
                .font(.caption2.weight(.bold))
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(badgeColor.opacity(0.88), in: Capsule())
    }

    private var reportedBadge: some View {
        HStack(spacing: 3) {
            Image(systemName: "flag.fill")
                .font(.caption2)
            Text(ProvikaStrings.Localizable.Gallery.Detail.reported)
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Color.blue.opacity(0.85), in: Capsule())
    }

    @ViewBuilder
    private var mediaBadge: some View {
        if isPhoto {
            HStack(spacing: 3) {
                Image(systemName: "camera.fill")
                    .font(.caption2)
                Text(ProvikaStrings.Localizable.Camera.PhotoEvidence.idle)
                    .font(.caption2.weight(.semibold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 4))
        } else {
            Text(verbatim: Self.formattedDuration(record.duration ?? 0))
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 4))
        }
    }

    private var spokenAccessibilityValue: String {
        let mediaText = isPhoto
            ? ProvikaStrings.Localizable.Camera.PhotoEvidence.idle
            : Self.formattedDuration(record.duration ?? 0)
        let verifyText: String
        switch verificationState {
        case .verified:
            verifyText = ProvikaStrings.Localizable.Gallery.Detail.Signature.valid
        case .failed:
            verifyText = ProvikaStrings.Localizable.Gallery.Detail.Signature.invalid
        case .unverified, .unknown:
            verifyText = ProvikaStrings.Localizable.Gallery.Detail.Signature.pending
        }
        if record.isReported {
            return "\(mediaText), \(verifyText), \(ProvikaStrings.Localizable.Gallery.Detail.reported)"
        }
        return "\(mediaText), \(verifyText)"
    }

    private func loadThumbnailIfNeeded() async {
        guard loadedThumbnailData == nil, record.thumbnailData == nil else { return }
        let recordID = record.id
        if let cached = EvidenceThumbnailStore.cachedThumbnailData(forRecordID: recordID) {
            loadedThumbnailData = cached
            return
        }
        guard let mediaURL = EvidenceThumbnailStore.resolveMediaURL(for: record) else { return }
        if isPhoto {
            let generated = await Task.detached(priority: .utility) {
                EvidenceThumbnailStore.cachePhotoThumbnail(from: mediaURL, forRecordID: recordID)
            }.value
            loadedThumbnailData = generated
        } else {
            let generated = await Task.detached(priority: .utility) {
                await EvidenceThumbnailStore.cacheVideoThumbnail(from: mediaURL, forRecordID: recordID)
            }.value
            loadedThumbnailData = generated
        }
    }

    static func formattedDuration(_ duration: TimeInterval) -> String {
        let safe = max(0, Int(duration.rounded()))
        let minutes = safe / 60
        let seconds = safe % 60
        return String(format: "%d:%02d", minutes, seconds)
    }
}
