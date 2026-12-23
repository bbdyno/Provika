//
//  GalleryViewModel.swift
//  Provika
//
//  Created by bbdyno on 4/16/26.
//

import AVFoundation
import SwiftData
import SwiftUI
import UIKit

@Observable
final class GalleryViewModel {
    enum KindFilter: Equatable {
        case all
        case photos
        case videos
    }

    var selectedDate = Date()
    var recordingDates: Set<String> = []

    func loadRecordingDates(recordings: [Recording]) {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        recordingDates = Set(recordings.map { formatter.string(from: $0.createdAt) })
    }

    func recordings(for date: Date, from allRecordings: [Recording]) -> [Recording] {
        let calendar = Calendar.current
        return allRecordings.filter { calendar.isDate($0.createdAt, inSameDayAs: date) }
            .sorted { $0.createdAt > $1.createdAt }
    }

    func filterEvidenceRecords(
        _ allRecords: [EvidenceRecord],
        allDates: Bool,
        selectedDate: Date,
        kindFilter: KindFilter,
        unreportedOnly: Bool,
        searchQuery: String,
        assistSearchTokens: [String: String] = [:]
    ) -> [EvidenceRecord] {
        let calendar = Calendar.current
        let trimmedQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedSearch = trimmedQuery.isEmpty
            ? ""
            : CommittedTextTransformPolicy.transform(trimmedQuery, markedText: false).searchToken
        let compactPlateQuery = LicensePlateDetector.normalizePlateText(normalizedSearch).lowercased()

        return allRecords.filter { record in
            if !allDates, !calendar.isDate(record.capturedAt, inSameDayAs: selectedDate) {
                return false
            }
            if unreportedOnly && record.isReported {
                return false
            }
            switch kindFilter {
            case .all:
                break
            case .photos:
                if record.evidenceKind != .photoEvidence { return false }
            case .videos:
                if record.evidenceKind == .photoEvidence { return false }
            }
            if !normalizedSearch.isEmpty {
                let idToken = CommittedTextTransformPolicy.transform(record.id, markedText: false).searchToken
                let noteToken = CommittedTextTransformPolicy.transform(record.userNote ?? "", markedText: false).searchToken
                let hashToken = CommittedTextTransformPolicy.transform(record.contentHash ?? "", markedText: false).searchToken
                let assistKey = EvidenceAssistStore.packageKey(forRecordID: record.id)
                let assistToken = assistSearchTokens[assistKey] ?? ""

                let matchedBasic = idToken.contains(normalizedSearch)
                    || noteToken.contains(normalizedSearch)
                    || hashToken.contains(normalizedSearch)
                    || assistToken.contains(normalizedSearch)
                let matchedCompactPlate = !compactPlateQuery.isEmpty && assistToken.contains(compactPlateQuery)
                if !matchedBasic && !matchedCompactPlate {
                    return false
                }
            }
            return true
        }
        .sorted { $0.capturedAt > $1.capturedAt }
    }

    func generateThumbnail(for recording: Recording) async -> Data? {
        guard FileManager.default.fileExists(atPath: recording.fileURL.path) else { return nil }
        let asset = AVAsset(url: recording.fileURL)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 300, height: 300)

        do {
            let (cgImage, _) = try await generator.image(at: .zero)
            let uiImage = UIImage(cgImage: cgImage)
            return uiImage.jpegData(compressionQuality: 0.7)
        } catch {
            return nil
        }
    }

    func deleteRecording(_ recording: Recording, context: ModelContext) {
        FileStorage.deleteRecording(videoURL: recording.fileURL, sidecarURL: recording.sidecarURL)
        context.delete(recording)
    }

    func formattedDuration(_ duration: TimeInterval) -> String {
        let minutes = Int(duration) / 60
        let seconds = Int(duration) % 60
        return String(format: "%d:%02d", minutes, seconds)
    }
}
