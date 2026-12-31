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
    var isActiveTab: Bool = true

    @Environment(\.modelContext) private var modelContext
    @Query(sort: \EvidenceRecord.capturedAt, order: .reverse) private var records: [EvidenceRecord]
    @State private var viewModel = GalleryViewModel()
    @State private var navigationPath: [String] = []
    @State private var selectedDate = Date()
    @State private var filterAllDates = false
    @State private var didInitializeDateSelection = false
    @State private var lastNewestCapturedAt: Date?
    @AppStorage("galleryCalendarExpanded") private var isCalendarExpanded = false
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

    var body: some View {
        let allItems = displayedRecords
        let recordedDays = viewModel.recordedCalendarDays(from: allItems)
        let filteredRecords = viewModel.filterEvidenceRecords(
            allItems,
            allDates: filterAllDates || isSearching,
            selectedDate: selectedDate,
            kindFilter: kindFilter,
            unreportedOnly: unreportedOnly,
            searchQuery: searchText,
            assistSearchTokens: assistSearchIndex
        )

        NavigationStack(path: $navigationPath) {
            ScrollView {
                VStack(spacing: 0) {
                    PendingVideoRecoveryBanner()

                    // 검색은 모든 날짜를 대상으로 하므로, 검색 중에는 날짜 선택을 보여 주지 않는다.
                    if !isSearching {
                        calendarSection(recordedDays: recordedDays)
                    }

                    filterBar
                        .padding(.vertical, 10)

                    Divider()

                    if filteredRecords.isEmpty {
                        emptyView(hasAnyRecord: !allItems.isEmpty)
                    } else {
                        evidenceGrid(filteredRecords)
                    }
                }
                .padding(.bottom, 24)
            }
            .navigationTitle(ProvikaStrings.Localizable.Gallery.title)
            .navigationBarTitleDisplayMode(.large)
            .searchable(
                text: $searchText,
                placement: .navigationBarDrawer(displayMode: .automatic),
                prompt: Text(ProvikaStrings.Localizable.Gallery.Search.placeholder)
            )
            .navigationDestination(for: String.self) { recordID in
                if let record = allItems.first(where: { $0.id == recordID }) {
                    EvidenceDetailView(record: record)
                }
            }
            .onAppear {
                handleGalleryActivated()
                #if DEBUG
                if ScreenshotFixtures.requestedScreen == .detail,
                   navigationPath.isEmpty {
                    navigationPath = [ScreenshotFixtures.primaryEvidenceRecord.id]
                }
                #endif
            }
            .onChange(of: isActiveTab) { _, active in
                if active {
                    handleGalleryActivated()
                } else if isSelectionMode {
                    exitSelectionMode()
                }
            }
            // 화면에서 사라진 항목이 선택된 채 남아 함께 지워지지 않도록, 보이는 목록이 바뀌면 선택을 비운다.
            .onChange(of: filterSignature) { _, _ in
                selectedIDs.removeAll()
            }
            .onChange(of: records.count) { _, _ in
                syncSelectionForIncomingRecords()
                refreshAssistSearchIndex(includeDelayedFollowUp: true)
                Task {
                    await viewModel.verifyUnverifiedRecords(records, in: modelContext)
                }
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
                        .disabled(filteredRecords.isEmpty)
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
                    deleteSelected(visible: filteredRecords)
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

    private var isSearching: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private struct FilterSignature: Equatable {
        let date: Date
        let allDates: Bool
        let kind: GalleryViewModel.KindFilter
        let unreportedOnly: Bool
        let search: String
    }

    private var filterSignature: FilterSignature {
        FilterSignature(
            date: selectedDate,
            allDates: filterAllDates,
            kind: kindFilter,
            unreportedOnly: unreportedOnly,
            search: searchText
        )
    }

    @ViewBuilder
    private func calendarSection(recordedDays: Set<EvidenceCalendarDay>) -> some View {
        VStack(spacing: 0) {
            if isCalendarExpanded {
                EvidenceCalendarView(
                    recordedDays: recordedDays,
                    selectedDate: selectedDate,
                    isAllDatesSelected: filterAllDates,
                    onSelectDate: selectDate,
                    onClearSelection: { filterAllDates = true }
                )
            } else {
                EvidenceWeekStripView(
                    recordedDays: recordedDays,
                    selectedDate: selectedDate,
                    isAllDatesSelected: filterAllDates,
                    onSelectDate: selectDate
                )
            }

            Button {
                withAnimation(.easeInOut(duration: 0.2)) { isCalendarExpanded.toggle() }
            } label: {
                Label(
                    isCalendarExpanded
                        ? ProvikaStrings.Localizable.Gallery.Calendar.collapse
                        : ProvikaStrings.Localizable.Gallery.Calendar.expand,
                    systemImage: isCalendarExpanded ? "chevron.up" : "chevron.down"
                )
                .font(.caption.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .accessibilityIdentifier("galleryCalendarToggle")
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
    }

    private func selectDate(_ date: Date) {
        selectedDate = date
        filterAllDates = false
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
            .padding(.horizontal, 16)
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

    private func emptyView(hasAnyRecord: Bool) -> some View {
        let reason = GalleryViewModel.EmptyReason.resolve(
            hasAnyRecord: hasAnyRecord,
            isSearching: isSearching,
            hasKindFilter: kindFilter != .all || unreportedOnly
        )
        return VStack(spacing: 12) {
            Image(systemName: reason.systemImage)
                .font(.largeTitle)
                .imageScale(.large)
                .foregroundStyle(.secondary)
            Text(reason.title)
                .font(.headline)
                .foregroundStyle(.secondary)
            Text(reason.message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 40)
            if reason == .noneOnDate {
                Button(ProvikaStrings.Localizable.Gallery.Filter.allDates) {
                    filterAllDates = true
                }
                .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
    }

    private func evidenceGrid(_ items: [EvidenceRecord]) -> some View {
        LazyVGrid(columns: [
            GridItem(.flexible(), spacing: 10),
            GridItem(.flexible(), spacing: 10)
        ], spacing: 10) {
            ForEach(items, id: \.id) { record in
                if isSelectionMode {
                    selectableThumbnail(record)
                } else {
                    NavigationLink(value: record.id) {
                        EvidenceThumbnailView(record: record)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 12)
    }

    private func selectableThumbnail(_ record: EvidenceRecord) -> some View {
        let isSelected = selectedIDs.contains(record.id)
        return Button {
            toggleSelection(record.id)
        } label: {
            EvidenceThumbnailView(record: record)
                .overlay(alignment: .topLeading) {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(isSelected ? .red : .white)
                        .shadow(radius: 2)
                        .padding(8)
                        .allowsHitTesting(false)
                }
                .overlay {
                    if isSelected {
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(.red, lineWidth: 3)
                            .allowsHitTesting(false)
                    }
                }
                .opacity(isSelected ? 0.85 : 1.0)
                .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(ProvikaStrings.Localizable.Gallery.Recording.Accessibility.label)
        .accessibilityHint(ProvikaStrings.Localizable.Gallery.Recording.Accessibility.hint)
        .accessibilityValue(
            isSelected
                ? ProvikaStrings.Localizable.Gallery.Selection.selected
                : ProvikaStrings.Localizable.Gallery.Selection.notSelected
        )
        .accessibilityIdentifier("gallerySelection.\(record.id)")
    }

    private func toggleSelection(_ id: String) {
        if selectedIDs.contains(id) {
            selectedIDs.remove(id)
        } else {
            selectedIDs.insert(id)
        }
    }

    private func deleteSelected(visible: [EvidenceRecord]) {
        let toDelete = visible.filter { selectedIDs.contains($0.id) }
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

    private func handleGalleryActivated() {
        initializeOrSyncDateSelection()
        refreshAssistSearchIndex(includeDelayedFollowUp: true)
        #if DEBUG
        guard !ScreenshotFixtures.isEnabled else { return }
        #endif
        PendingVideoRecoveryStore.shared.refresh()
        Task {
            await viewModel.reconcileStorageIfNeeded(in: modelContext)
            await viewModel.verifyUnverifiedRecords(records, in: modelContext)
        }
    }

    private func initializeOrSyncDateSelection() {
        let items = displayedRecords
        let calendar = Calendar.current
        if !didInitializeDateSelection {
            didInitializeDateSelection = true
            lastNewestCapturedAt = items.first?.capturedAt
            let today = Date()
            let hasToday = items.contains { calendar.isDate($0.capturedAt, inSameDayAs: today) }
            if hasToday || items.isEmpty {
                selectedDate = today
            } else if let latest = items.first {
                selectedDate = latest.capturedAt
            }
            return
        }
        syncSelectionForIncomingRecords()
    }

    private func syncSelectionForIncomingRecords() {
        let newest = displayedRecords.first?.capturedAt
        // 새 촬영본이 추가됐을 때만 그 날짜로 옮긴다. 최신 항목을 지운 경우에는 보던 날짜에 머문다.
        if GalleryViewModel.isNewArrival(newest: newest, previousNewest: lastNewestCapturedAt),
           !filterAllDates,
           let newest {
            selectedDate = newest
        }
        lastNewestCapturedAt = newest
    }

    private func refreshAssistSearchIndex(includeDelayedFollowUp: Bool = false) {
        Task {
            let tokens = await Task.detached(priority: .utility) {
                EvidenceAssistStore.searchIndexTokens()
            }.value
            assistSearchIndex = tokens
            if includeDelayedFollowUp {
                try? await Task.sleep(for: .milliseconds(900))
                let delayedTokens = await Task.detached(priority: .utility) {
                    EvidenceAssistStore.searchIndexTokens()
                }.value
                assistSearchIndex = delayedTokens
            }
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
