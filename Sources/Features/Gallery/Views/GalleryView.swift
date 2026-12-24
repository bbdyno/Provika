//
//  GalleryView.swift
//  Provika
//
//  Created by bbdyno on 4/16/26.
//

import SwiftData
import SwiftUI
import UniformTypeIdentifiers

struct GalleryView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \EvidenceRecord.capturedAt, order: .reverse) private var records: [EvidenceRecord]
    @State private var viewModel = GalleryViewModel()
    @State private var selectedDate = Date()
    @State private var filterAllDates = true
    @State private var kindFilter: GalleryViewModel.KindFilter = .all
    @State private var unreportedOnly = false
    @State private var searchText = ""
    @State private var assistSearchIndex: [String: String] = [:]
    @State private var isSelectionMode = false
    @State private var selectedIDs: Set<String> = []
    @State private var showDeleteConfirm = false
    @State private var showExternalZipImporter = false
    @State private var externalVerificationMessage: String?
    @State private var externalVerificationPassed = false
    #if DEBUG
    @State private var showScreenshotDetail = ScreenshotFixtures.requestedScreen == .detail
    #endif

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                filterBar
                    .padding(.vertical, 8)

                if !filterAllDates {
                    DatePicker(
                        ProvikaStrings.Localizable.Gallery.DatePicker.label,
                        selection: $selectedDate,
                        displayedComponents: .date
                    )
                    .datePickerStyle(.graphical)
                    .padding(.horizontal)
                    .tint(.red)
                    .accessibilityLabel(ProvikaStrings.Localizable.Gallery.DatePicker.label)
                    .accessibilityIdentifier("galleryDatePicker")
                }

                Divider()

                let filteredRecords = viewModel.filterEvidenceRecords(
                    displayedRecords,
                    allDates: filterAllDates,
                    selectedDate: selectedDate,
                    kindFilter: kindFilter,
                    unreportedOnly: unreportedOnly,
                    searchQuery: searchText,
                    assistSearchTokens: assistSearchIndex
                )

                if filteredRecords.isEmpty {
                    emptyView
                } else {
                    evidenceGrid(filteredRecords)
                }
            }
            .navigationTitle(ProvikaStrings.Localizable.Gallery.title)
            .searchable(
                text: $searchText,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: Text(ProvikaStrings.Localizable.Gallery.Search.placeholder)
            )
            .onAppear {
                refreshAssistSearchIndex()
            }
            .onChange(of: records.count) { _, _ in
                refreshAssistSearchIndex()
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if !isSelectionMode {
                        Button {
                            showExternalZipImporter = true
                        } label: {
                            Label(
                                ProvikaStrings.Localizable.Gallery.VerifyExternal.action,
                                systemImage: "checkmark.shield"
                            )
                        }
                        .accessibilityLabel(ProvikaStrings.Localizable.Gallery.VerifyExternal.action)
                        .accessibilityIdentifier("verifyExternalZipButton")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if isSelectionMode {
                        Button(ProvikaStrings.Localizable.Common.cancel) {
                            exitSelectionMode()
                        }
                    } else {
                        Button(ProvikaStrings.Localizable.Common.select) {
                            isSelectionMode = true
                        }
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if isSelectionMode && !selectedIDs.isEmpty {
                    Button(role: .destructive) {
                        showDeleteConfirm = true
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "trash")
                            Text(verbatim: "\(ProvikaStrings.Localizable.Common.delete) (\(selectedIDs.count))")
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .padding()
                    .background(.bar)
                }
            }
            .fileImporter(
                isPresented: $showExternalZipImporter,
                allowedContentTypes: [.zip],
                allowsMultipleSelection: false
            ) { result in
                handleImportedZipResult(result)
            }
            .alert(
                ProvikaStrings.Localizable.Common.delete,
                isPresented: $showDeleteConfirm
            ) {
                Button(ProvikaStrings.Localizable.Common.cancel, role: .cancel) {}
                Button(ProvikaStrings.Localizable.Common.delete, role: .destructive) {
                    deleteSelected()
                }
            } message: {
                Text(ProvikaStrings.Localizable.Gallery.Detail.Delete.confirm)
            }
            .alert(
                externalVerificationPassed
                    ? ProvikaStrings.Localizable.Gallery.Detail.Signature.valid
                    : ProvikaStrings.Localizable.Gallery.Detail.Signature.invalid,
                isPresented: Binding(
                    get: { externalVerificationMessage != nil },
                    set: { if !$0 { externalVerificationMessage = nil } }
                )
            ) {
                Button(ProvikaStrings.Localizable.Common.ok, role: .cancel) {
                    externalVerificationMessage = nil
                }
            } message: {
                if let externalVerificationMessage {
                    Text(externalVerificationMessage)
                }
            }
            #if DEBUG
            .navigationDestination(isPresented: $showScreenshotDetail) {
                EvidenceDetailView(record: ScreenshotFixtures.primaryEvidenceRecord)
            }
            #endif
        }
    }

    private var displayedRecords: [EvidenceRecord] {
        #if DEBUG
        if ScreenshotFixtures.isEnabled {
            return ScreenshotFixtures.evidenceRecords
        }
        #endif
        return records
    }

    private var filterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                filterChip(
                    title: ProvikaStrings.Localizable.Gallery.Filter.allDates,
                    systemImage: filterAllDates ? "calendar.badge.checkmark" : "calendar",
                    isSelected: filterAllDates
                ) {
                    filterAllDates.toggle()
                }

                filterChip(
                    title: ProvikaStrings.Localizable.Gallery.Filter.photos,
                    systemImage: "photo",
                    isSelected: kindFilter == .photos
                ) {
                    kindFilter = (kindFilter == .photos) ? .all : .photos
                }

                filterChip(
                    title: ProvikaStrings.Localizable.Gallery.Filter.videos,
                    systemImage: "video",
                    isSelected: kindFilter == .videos
                ) {
                    kindFilter = (kindFilter == .videos) ? .all : .videos
                }

                filterChip(
                    title: ProvikaStrings.Localizable.Gallery.Filter.unreported,
                    systemImage: "flag",
                    isSelected: unreportedOnly
                ) {
                    unreportedOnly.toggle()
                }
            }
            .padding(.horizontal, 12)
        }
    }

    private func filterChip(
        title: String,
        systemImage: String,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .foregroundStyle(isSelected ? .white : .primary)
                .background(
                    isSelected ? Color.red : Color(.secondarySystemBackground),
                    in: Capsule()
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(
            isSelected
                ? ProvikaStrings.Localizable.Gallery.Selection.selected
                : ProvikaStrings.Localizable.Gallery.Selection.notSelected
        )
    }

    private var emptyView: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "video.slash")
                .font(.system(size: 50))
                .foregroundStyle(.secondary)
            Text(ProvikaStrings.Localizable.Gallery.Empty.title)
                .font(.headline)
                .foregroundStyle(.secondary)
            Text(ProvikaStrings.Localizable.Gallery.Empty.message)
                .font(.subheadline)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 40)
            Spacer()
        }
    }

    private func evidenceGrid(_ items: [EvidenceRecord]) -> some View {
        ScrollView {
            LazyVGrid(columns: [
                GridItem(.flexible(), spacing: 8),
                GridItem(.flexible(), spacing: 8)
            ], spacing: 8) {
                ForEach(items, id: \.id) { record in
                    if isSelectionMode {
                        selectableThumbnail(record)
                    } else {
                        NavigationLink(destination: EvidenceDetailView(record: record)) {
                            EvidenceThumbnailView(record: record)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(8)
        }
    }

    private func selectableThumbnail(_ record: EvidenceRecord) -> some View {
        let isSelected = selectedIDs.contains(record.id)
        return EvidenceThumbnailView(record: record)
            .overlay(alignment: .topLeading) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isSelected ? .blue : .white)
                    .shadow(radius: 2)
                    .padding(8)
            }
            .overlay {
                if isSelected {
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(.blue, lineWidth: 3)
                }
            }
            .opacity(isSelected ? 0.8 : 1.0)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(ProvikaStrings.Localizable.Gallery.Recording.Accessibility.label)
            .accessibilityHint(ProvikaStrings.Localizable.Gallery.Recording.Accessibility.hint)
            .accessibilityValue(
                isSelected
                    ? ProvikaStrings.Localizable.Gallery.Selection.selected
                    : ProvikaStrings.Localizable.Gallery.Selection.notSelected
            )
            .accessibilityIdentifier("gallerySelection.\(record.id)")
            .onTapGesture {
                toggleSelection(record.id)
            }
    }

    private func toggleSelection(_ id: String) {
        if selectedIDs.contains(id) {
            selectedIDs.remove(id)
        } else {
            selectedIDs.insert(id)
        }
    }

    private func deleteSelected() {
        let toDelete = records.filter { selectedIDs.contains($0.id) }
        for record in toDelete {
            AutoDeleteService.deleteEvidenceRecord(record, in: modelContext)
        }
        try? modelContext.save()
        exitSelectionMode()
    }

    private func exitSelectionMode() {
        isSelectionMode = false
        selectedIDs.removeAll()
    }

    private func refreshAssistSearchIndex() {
        Task {
            let tokens = await Task.detached(priority: .utility) {
                EvidenceAssistStore.searchIndexTokens()
            }.value
            assistSearchIndex = tokens
        }
    }

    private func handleImportedZipResult(_ result: Result<[URL], any Error>) {
        switch result {
        case let .success(urls):
            guard let url = urls.first else { return }
            Task {
                let outcome = await Task.detached(priority: .userInitiated) { () -> ExternalEvidenceZIPVerifier.Outcome in
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer {
                        if accessed {
                            url.stopAccessingSecurityScopedResource()
                        }
                    }
                    return ExternalEvidenceZIPVerifier().verifyArchive(at: url)
                }.value

                switch outcome {
                case .valid:
                    externalVerificationPassed = true
                    externalVerificationMessage = ProvikaStrings.Localizable.Gallery.VerifyExternal.valid
                case let .invalid(reason):
                    externalVerificationPassed = false
                    externalVerificationMessage = ProvikaStrings.Localizable.Gallery.VerifyExternal.invalid(reason.rawValue)
                }
            }
        case .failure:
            externalVerificationPassed = false
            externalVerificationMessage = ProvikaStrings.Localizable.Gallery.VerifyExternal.invalid(
                ExternalEvidenceZIPVerifier.FailureReason.unreadableArchive.rawValue
            )
        }
    }
}
