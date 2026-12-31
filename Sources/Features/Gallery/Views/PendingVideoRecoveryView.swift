//
//  PendingVideoRecoveryView.swift
//  Provika
//

import SwiftData
import SwiftUI

/// 봉인하지 못한 원본이 있을 때만 갤러리 위에 나타난다.
struct PendingVideoRecoveryBanner: View {
    private typealias Strings = ProvikaStrings.Localizable.Gallery.Recovery
    private let store = PendingVideoRecoveryStore.shared

    var body: some View {
        if !store.items.isEmpty {
            NavigationLink {
                PendingVideoRecoveryView()
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.arrow.triangle.2.circlepath")
                        .foregroundStyle(.orange)
                    Text(Strings.banner(store.items.count))
                        .font(.subheadline.weight(.semibold))
                        .multilineTextAlignment(.leading)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(12)
                .background(.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 12))
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .accessibilityIdentifier("pendingVideoRecoveryBanner")
        }
    }
}

struct PendingVideoRecoveryView: View {
    private typealias Strings = ProvikaStrings.Localizable.Gallery.Recovery

    @Environment(\.modelContext) private var modelContext
    @State private var itemPendingDeletion: PendingVideoRecoveryStore.Item?
    private let store = PendingVideoRecoveryStore.shared

    var body: some View {
        List {
            Section {
                ForEach(store.items) { item in
                    row(item)
                }
            } footer: {
                Text(Strings.explanation)
            }

            if store.items.contains(where: { $0.startedAt != nil }) {
                Section {
                    Button {
                        Task { await store.recoverAll(in: modelContext) }
                    } label: {
                        HStack {
                            Text(Strings.retry)
                            Spacer()
                            if store.isWorking { ProgressView() }
                        }
                    }
                    .disabled(store.isWorking)
                }
            }
        }
        .navigationTitle(Strings.title)
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(
            Strings.deleteConfirm,
            isPresented: Binding(
                get: { itemPendingDeletion != nil },
                set: { if !$0 { itemPendingDeletion = nil } }
            ),
            titleVisibility: .visible,
            presenting: itemPendingDeletion
        ) { item in
            Button(ProvikaStrings.Localizable.Common.delete, role: .destructive) { store.delete(item) }
            Button(ProvikaStrings.Localizable.Common.cancel, role: .cancel) {}
        }
    }

    private func row(_ item: PendingVideoRecoveryStore.Item) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                if let startedAt = item.startedAt {
                    Text(startedAt, format: .dateTime.year().month().day().hour().minute().second())
                } else {
                    Text(Strings.unknownTime)
                }
                Text(item.byteCount, format: .byteCount(style: .file))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            ShareLink(item: item.mediaURL) {
                Image(systemName: "square.and.arrow.up").frame(minWidth: 44, minHeight: 44)
            }
            .labelStyle(.iconOnly)
            .accessibilityLabel(ProvikaStrings.Localizable.Common.share)
            Button(role: .destructive) { itemPendingDeletion = item } label: {
                Image(systemName: "trash").frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityLabel(ProvikaStrings.Localizable.Common.delete)
        }
        .buttonStyle(.borderless)
        .disabled(store.isWorking)
    }
}
