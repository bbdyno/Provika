//
//  EvidenceCalendarView.swift
//  Provika
//

import SwiftUI
import UIKit

/// 달력 날짜 식별자(연·월·일).
struct EvidenceCalendarDay: Hashable, Sendable {
    let year: Int
    let month: Int
    let day: Int

    init(year: Int, month: Int, day: Int) {
        self.year = year
        self.month = month
        self.day = day
    }

    init?(components: DateComponents) {
        guard let year = components.year,
              let month = components.month,
              let day = components.day else {
            return nil
        }
        self.year = year
        self.month = month
        self.day = day
    }

    init(date: Date, calendar: Calendar = .current) {
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        self.year = components.year ?? 1970
        self.month = components.month ?? 1
        self.day = components.day ?? 1
    }

    func dateComponents(calendar: Calendar = .current) -> DateComponents {
        let raw = DateComponents(calendar: calendar, year: year, month: month, day: day)
        if let resolved = calendar.date(from: raw) {
            return calendar.dateComponents([.calendar, .era, .year, .month, .day], from: resolved)
        }
        return raw
    }
}

/// iOS 표준 `UICalendarView`를 감싸 월간 달력을 항상 표시하고,
/// 촬영본이 있는 날짜마다 빨간 점(decoration)을 찍으며, 날짜 선택 및 선택 해제를 지원한다.
struct EvidenceCalendarView: UIViewRepresentable {
    let recordedDays: Set<EvidenceCalendarDay>
    let selectedDate: Date
    let isAllDatesSelected: Bool
    let onSelectDate: (Date) -> Void
    let onClearSelection: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            recordedDays: recordedDays,
            onSelectDate: onSelectDate,
            onClearSelection: onClearSelection
        )
    }

    func makeUIView(context: Context) -> UICalendarView {
        let calendarView = UICalendarView()
        calendarView.calendar = .current
        calendarView.locale = .autoupdatingCurrent
        calendarView.fontDesign = .default
        calendarView.tintColor = .systemRed
        calendarView.backgroundColor = .clear
        calendarView.accessibilityIdentifier = "galleryDatePicker"
        calendarView.accessibilityLabel = ProvikaStrings.Localizable.Gallery.DatePicker.label
        calendarView.setContentCompressionResistancePriority(.required, for: .vertical)
        calendarView.setContentHuggingPriority(.required, for: .vertical)
        calendarView.delegate = context.coordinator

        let selection = UICalendarSelectionSingleDate(delegate: context.coordinator)
        context.coordinator.selectionBehavior = selection
        calendarView.selectionBehavior = selection

        context.coordinator.syncSelection(
            on: calendarView,
            selectedDate: selectedDate,
            isAllDatesSelected: isAllDatesSelected,
            animated: false
        )
        return calendarView
    }

    func updateUIView(_ uiView: UICalendarView, context: Context) {
        context.coordinator.onSelectDate = onSelectDate
        context.coordinator.onClearSelection = onClearSelection
        context.coordinator.updateRecordedDays(recordedDays, on: uiView)
        context.coordinator.syncSelection(
            on: uiView,
            selectedDate: selectedDate,
            isAllDatesSelected: isAllDatesSelected,
            animated: false
        )
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiView: UICalendarView,
        context: Context
    ) -> CGSize? {
        let fallbackWidth = (uiView.window?.windowScene?.screen.bounds.width ?? 393) - 32
        let targetWidth = max(280, proposal.width ?? fallbackWidth)
        let fitting = uiView.sizeThatFits(
            CGSize(width: targetWidth, height: .greatestFiniteMagnitude)
        )
        return CGSize(width: targetWidth, height: max(fitting.height, 300))
    }

    final class Coordinator: NSObject, UICalendarViewDelegate, UICalendarSelectionSingleDateDelegate {
        var recordedDays: Set<EvidenceCalendarDay>
        var onSelectDate: (Date) -> Void
        var onClearSelection: () -> Void
        weak var selectionBehavior: UICalendarSelectionSingleDate?
        private var isSyncingFromSwiftUI = false

        init(
            recordedDays: Set<EvidenceCalendarDay>,
            onSelectDate: @escaping (Date) -> Void,
            onClearSelection: @escaping () -> Void
        ) {
            self.recordedDays = recordedDays
            self.onSelectDate = onSelectDate
            self.onClearSelection = onClearSelection
        }

        func updateRecordedDays(_ newDays: Set<EvidenceCalendarDay>, on calendarView: UICalendarView) {
            let changed = recordedDays.symmetricDifference(newDays)
            guard !changed.isEmpty else { return }
            recordedDays = newDays
            let cal = calendarView.calendar
            let components = changed.map { $0.dateComponents(calendar: cal) }
            calendarView.reloadDecorations(forDateComponents: components, animated: false)
        }

        func syncSelection(
            on calendarView: UICalendarView,
            selectedDate: Date,
            isAllDatesSelected: Bool,
            animated: Bool
        ) {
            guard let selectionBehavior else { return }
            isSyncingFromSwiftUI = true
            defer { isSyncingFromSwiftUI = false }

            let cal = calendarView.calendar
            if isAllDatesSelected {
                if selectionBehavior.selectedDate != nil {
                    selectionBehavior.setSelected(nil, animated: animated)
                }
                return
            }

            let targetDay = EvidenceCalendarDay(date: selectedDate, calendar: cal)
            let currentDay = selectionBehavior.selectedDate.flatMap(EvidenceCalendarDay.init(components:))
            if currentDay != targetDay {
                selectionBehavior.setSelected(targetDay.dateComponents(calendar: cal), animated: animated)
                let visible = calendarView.visibleDateComponents
                if visible.year != targetDay.year || visible.month != targetDay.month {
                    calendarView.setVisibleDateComponents(
                        DateComponents(calendar: cal, year: targetDay.year, month: targetDay.month, day: 1),
                        animated: animated
                    )
                }
            }
        }

        // MARK: - UICalendarViewDelegate

        func calendarView(
            _ calendarView: UICalendarView,
            decorationFor dateComponents: DateComponents
        ) -> UICalendarView.Decoration? {
            guard let day = EvidenceCalendarDay(components: dateComponents),
                  recordedDays.contains(day) else {
                return nil
            }
            return .default(color: .systemRed, size: .small)
        }

        func calendarView(
            _ calendarView: UICalendarView,
            didChangeVisibleDateComponentsFrom previousDateComponents: DateComponents
        ) {
            calendarView.invalidateIntrinsicContentSize()
        }

        // MARK: - UICalendarSelectionSingleDateDelegate

        func dateSelection(
            _ selection: UICalendarSelectionSingleDate,
            canSelectDate dateComponents: DateComponents?
        ) -> Bool {
            true
        }

        func dateSelection(
            _ selection: UICalendarSelectionSingleDate,
            didSelectDate dateComponents: DateComponents?
        ) {
            guard !isSyncingFromSwiftUI else { return }
            if let dateComponents,
               let date = (dateComponents.calendar ?? Calendar.current).date(from: dateComponents) {
                onSelectDate(date)
            } else {
                onClearSelection()
            }
        }
    }
}
