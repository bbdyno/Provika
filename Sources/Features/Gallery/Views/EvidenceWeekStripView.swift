//
//  EvidenceWeekStripView.swift
//  Provika
//

import SwiftUI

/// 접힌 상태의 달력. 한 주만 보여 주어 증거 목록이 첫 화면에 바로 나오게 한다.
/// 촬영본이 있는 날에는 월간 달력과 같은 빨간 점을 찍는다.
struct EvidenceWeekStripView: View {
    let recordedDays: Set<EvidenceCalendarDay>
    let selectedDate: Date
    let isAllDatesSelected: Bool
    let onSelectDate: (Date) -> Void

    @Environment(\.calendar) private var calendar
    // 사용자가 넘겨 본 주. 날짜를 고르면 선택한 날짜의 주로 돌아온다.
    @State private var weekOffset = 0

    static func week(containing date: Date, offset: Int, calendar: Calendar) -> [Date] {
        guard let shifted = calendar.date(byAdding: .weekOfYear, value: offset, to: date),
              let start = calendar.dateInterval(of: .weekOfYear, for: shifted)?.start else { return [] }
        return (0..<7).compactMap { calendar.date(byAdding: .day, value: $0, to: start) }
    }

    var body: some View {
        let days = Self.week(containing: selectedDate, offset: weekOffset, calendar: calendar)
        VStack(spacing: 4) {
            HStack {
                if let middle = days.dropFirst(3).first {
                    Text(middle, format: .dateTime.year().month(.wide))
                        .font(.headline)
                }
                Spacer()
                stepButton("chevron.left", label: ProvikaStrings.Localizable.Gallery.Calendar.previousWeek, by: -1)
                stepButton("chevron.right", label: ProvikaStrings.Localizable.Gallery.Calendar.nextWeek, by: 1)
            }

            HStack(spacing: 0) {
                ForEach(days, id: \.self) { day in
                    dayButton(day)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("galleryWeekStrip")
        .onChange(of: selectedDate) { _, _ in weekOffset = 0 }
    }

    private func stepButton(_ systemImage: String, label: String, by step: Int) -> some View {
        Button { weekOffset += step } label: {
            Image(systemName: systemImage)
                .font(.body.weight(.semibold))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.red)
        .accessibilityLabel(label)
    }

    private func dayButton(_ day: Date) -> some View {
        let isSelected = !isAllDatesSelected && calendar.isDate(day, inSameDayAs: selectedDate)
        let isToday = calendar.isDateInToday(day)
        let hasRecord = recordedDays.contains(EvidenceCalendarDay(date: day, calendar: calendar))
        return Button {
            weekOffset = 0
            onSelectDate(day)
        } label: {
            VStack(spacing: 4) {
                Text(day, format: .dateTime.weekday(.narrow))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(verbatim: String(calendar.component(.day, from: day)))
                    .font(.body.weight(isSelected || isToday ? .semibold : .regular))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .foregroundStyle(isSelected ? Color.white : (isToday ? Color.red : Color.primary))
                    .frame(width: 36, height: 36)
                    .background(isSelected ? Color.red : Color.clear, in: Circle())
                Circle()
                    .fill(hasRecord ? Color.red : Color.clear)
                    .frame(width: 5, height: 5)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(day, format: .dateTime.month().day().weekday(.wide)))
        .accessibilityValue(
            hasRecord ? ProvikaStrings.Localizable.Gallery.Calendar.hasRecords : ""
        )
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
