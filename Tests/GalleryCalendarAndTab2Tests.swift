import Foundation
import Security
import SwiftData
import SwiftUI
import UIKit
import XCTest
@testable import Provika

@MainActor
final class GalleryCalendarAndTab2Tests: XCTestCase {
    private var tempRoot: URL!
    private var container: ModelContainer!
    private var context: ModelContext!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("GalleryCalendarAndTab2Tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)

        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        container = try ModelContainer(
            for: Recording.self,
            EvidenceProject.self,
            EvidenceRecord.self,
            configurations: config
        )
        context = ModelContext(container)
    }

    override func tearDownWithError() throws {
        context = nil
        container = nil
        try? FileManager.default.removeItem(at: tempRoot)
    }

    func testWeekStripIsDefaultAndMonthCalendarIsFullHeightWhenExpanded() throws {
        let key = "galleryCalendarExpanded"
        let previous = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(previous, forKey: key) }

        UserDefaults.standard.removeObject(forKey: key)
        try withHostedGallery { window in
            XCTAssertNil(findMonthCalendar(in: window), "기본은 한 주만 보여 목록이 첫 화면에 나와야 한다")
        }

        UserDefaults.standard.set(true, forKey: key)
        try withHostedGallery { window in
            let calendarView = try XCTUnwrap(findMonthCalendar(in: window))
            XCTAssertFalse(calendarView.isHidden)
            XCTAssertGreaterThanOrEqual(calendarView.bounds.width, 300)
            XCTAssertGreaterThanOrEqual(calendarView.bounds.height, 300, "Calendar must never collapse vertically")
        }
    }

    func testWeekStripContainsSelectedDateAndPagesByWeek() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 9 * 3600)!
        calendar.firstWeekday = 1
        let thursday = calendar.date(from: DateComponents(year: 2026, month: 12, day: 31, hour: 12))!

        let week = EvidenceWeekStripView.week(containing: thursday, offset: 0, calendar: calendar)
        XCTAssertEqual(week.map { calendar.component(.day, from: $0) }, [27, 28, 29, 30, 31, 1, 2])
        let previous = EvidenceWeekStripView.week(containing: thursday, offset: -1, calendar: calendar)
        XCTAssertEqual(previous.map { calendar.component(.day, from: $0) }, Array(20...26))
    }

    func testOnlyNewCapturesMoveTheSelectedDate() {
        let older = Date(timeIntervalSince1970: 1_000)
        let newer = Date(timeIntervalSince1970: 2_000)
        XCTAssertTrue(GalleryViewModel.isNewArrival(newest: newer, previousNewest: older))
        XCTAssertTrue(GalleryViewModel.isNewArrival(newest: newer, previousNewest: nil))
        // 최신 항목을 지워 앞이 더 오래된 항목이 된 경우.
        XCTAssertFalse(GalleryViewModel.isNewArrival(newest: older, previousNewest: newer))
        XCTAssertFalse(GalleryViewModel.isNewArrival(newest: nil, previousNewest: newer))
    }

    func testEmptyReasonExplainsWhyTheListIsEmpty() {
        typealias Reason = GalleryViewModel.EmptyReason
        XCTAssertEqual(Reason.resolve(hasAnyRecord: false, isSearching: true, hasKindFilter: true), .noRecords)
        XCTAssertEqual(Reason.resolve(hasAnyRecord: true, isSearching: false, hasKindFilter: false), .noneOnDate)
        XCTAssertEqual(Reason.resolve(hasAnyRecord: true, isSearching: true, hasKindFilter: false), .noMatches)
        XCTAssertEqual(Reason.resolve(hasAnyRecord: true, isSearching: false, hasKindFilter: true), .noMatches)
    }

    func testRecordedCalendarDaysAndDateFilteringWorkTogether() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 9 * 3600)!

        let dec24 = calendar.date(from: DateComponents(year: 2026, month: 12, day: 24, hour: 10, minute: 30))!
        let dec25 = calendar.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 15, minute: 10))!

        let recA = EvidenceRecord(
            id: "photo-package:aaa",
            capturedAt: dec24,
            evidenceKindRawValue: EvidenceKind.photoEvidence.rawValue,
            verificationStateRawValue: EvidenceVerificationState.verified.rawValue
        )
        let recB = EvidenceRecord(
            id: "video-package:bbb",
            capturedAt: dec25,
            evidenceKindRawValue: EvidenceKind.videoEvidence.rawValue,
            verificationStateRawValue: EvidenceVerificationState.verified.rawValue
        )

        let vm = GalleryViewModel()
        let days = vm.recordedCalendarDays(from: [recA, recB], calendar: calendar)
        XCTAssertEqual(days, [
            EvidenceCalendarDay(year: 2026, month: 12, day: 24),
            EvidenceCalendarDay(year: 2026, month: 12, day: 25)
        ])

        let onlyDec25 = vm.filterEvidenceRecords(
            [recA, recB],
            allDates: false,
            selectedDate: dec25,
            kindFilter: .all,
            unreportedOnly: false,
            searchQuery: ""
        )
        XCTAssertEqual(onlyDec25.map(\.id), ["video-package:bbb"])

        let allDates = vm.filterEvidenceRecords(
            [recA, recB],
            allDates: true,
            selectedDate: dec25,
            kindFilter: .all,
            unreportedOnly: false,
            searchQuery: ""
        )
        XCTAssertEqual(allDates.map(\.id), ["video-package:bbb", "photo-package:aaa"])
    }

    func testPortraitThumbnailStaysBoundedTo16By9AspectRatio() {
        let portraitImage = UIGraphicsImageRenderer(size: CGSize(width: 360, height: 640)).pngData { ctx in
            UIColor.systemRed.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 360, height: 640))
        }
        let record = EvidenceRecord(
            id: "photo-package:portrait",
            capturedAt: Date(),
            evidenceKindRawValue: EvidenceKind.photoEvidence.rawValue,
            verificationStateRawValue: EvidenceVerificationState.verified.rawValue,
            thumbnailData: portraitImage
        )

        let host = UIHostingController(
            rootView: EvidenceThumbnailView(record: record)
                .frame(width: 180)
        )
        let fitted = host.sizeThatFits(in: CGSize(width: 180, height: 1000))
        XCTAssertEqual(fitted.width, 180, accuracy: 1.0)
        XCTAssertEqual(fitted.height, 101.25, accuracy: 2.0, "Portrait 9:16 image must remain strictly 16:9 without vertical overflow")
    }

    func testBackgroundVerificationTransitionsUnverifiedRecordToVerified() async throws {
        let key = try makeEphemeralKey()
        let photoRoot = tempRoot.appendingPathComponent("PhotoPackages", isDirectory: true)
        let finalizer = PhotoEvidencePackageFinalizerV2(
            signer: EphemeralPhotoSigner(key: key),
            publicKeyProvider: EphemeralPhotoPublicKey(key: key)
        )
        let pipeline = PhotoEvidenceCapturePipelineV2(
            rootDirectory: photoRoot,
            metadata: .init(appName: "Provika", appVersion: "2.1.0", appBuild: "210", deviceModel: "iPhone", systemVersion: "iOS 18.0"),
            finalizer: finalizer
        )
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let jpeg = try XCTUnwrap(
            UIGraphicsImageRenderer(size: CGSize(width: 120, height: 90), format: format).jpegData(withCompressionQuality: 0.9) { ctx in
                UIColor.darkGray.setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: 120, height: 90))
            }
        )
        let input = PhotoEvidenceCaptureResultV2(
            fileData: jpeg,
            pixelWidth: 120,
            pixelHeight: 90,
            mediaType: "image/jpeg",
            capturedAt: Date()
        )
        let outcome: PhotoEvidenceCapturePipelineResultV2 = await withCheckedContinuation { cont in
            pipeline.capture(input, location: nil) { cont.resume(returning: $0) }
        }
        guard case let .success(pkgDir, claim) = outcome else {
            return XCTFail("Expected valid photo package, got \(outcome)")
        }

        let record = EvidenceRecord(
            id: PhotoEvidenceVerticalSliceCoordinator.recordID(forPackageID: claim.packageID),
            schemaVersion: 2,
            capturedAt: Date(),
            evidenceKindRawValue: EvidenceKind.photoEvidence.rawValue,
            verificationStateRawValue: EvidenceVerificationState.unverified.rawValue,
            packagePath: pkgDir.path,
            contentHash: claim.media.sha256
        )
        context.insert(record)
        try context.save()

        let vm = GalleryViewModel()
        await vm.verifyUnverifiedRecords([record], in: context)
        XCTAssertEqual(record.verificationState, .verified)

        // 색인에서 빠진 패키지는 다시 찾아 넣고, 두 번 실행해도 중복되지 않는다.
        context.delete(record)
        try context.save()
        let videoRoot = tempRoot.appendingPathComponent("VideoPackages", isDirectory: true)
        for _ in 0..<2 {
            await vm.reconcileStorageIfNeeded(in: context, photoRoot: photoRoot, videoRoot: videoRoot)
        }
        let restored = try context.fetch(FetchDescriptor<EvidenceRecord>())
        XCTAssertEqual(restored.map(\.id), [EvidenceRecordIndexer.photoRecordID(claim.packageID)])
    }

    private func withHostedGallery(_ body: (UIWindow) throws -> Void) rethrows {
        let host = UIHostingController(rootView: GalleryView(isActiveTab: true).modelContainer(container))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.35))
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        try body(window)
    }

    private func findMonthCalendar(in window: UIWindow) -> UICalendarView? {
        findSubview(in: window) {
            ($0 as? UICalendarView)?.accessibilityIdentifier == "galleryDatePicker"
        } as? UICalendarView
    }

    private func findSubview(in root: UIView, matching predicate: (UIView) -> Bool) -> UIView? {
        if predicate(root) { return root }
        for child in root.subviews {
            if let found = findSubview(in: child, matching: predicate) {
                return found
            }
        }
        return nil
    }

    private func makeEphemeralKey() throws -> SecKey {
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecPrivateKeyAttrs as String: [kSecAttrIsPermanent as String: false]
        ]
        return try XCTUnwrap(SecKeyCreateRandomKey(attributes as CFDictionary, nil))
    }
}

private struct EphemeralPhotoSigner: PhotoEvidenceSigningV2 {
    let key: SecKey
    func sign(_ data: Data) throws -> Data {
        guard let sig = SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256, data as CFData, nil) else {
            throw NSError(domain: "GalleryCalendarAndTab2Tests", code: 1)
        }
        return sig as Data
    }
}

private struct EphemeralPhotoPublicKey: PhotoEvidencePublicKeyProvidingV2 {
    let key: SecKey
    func publicKeyData() throws -> Data {
        guard let pub = SecKeyCopyPublicKey(key),
              let rep = SecKeyCopyExternalRepresentation(pub, nil) else {
            throw NSError(domain: "GalleryCalendarAndTab2Tests", code: 2)
        }
        return rep as Data
    }
}
