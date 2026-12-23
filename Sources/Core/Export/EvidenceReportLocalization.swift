import Foundation

/// The report language is presentation-only. It is deliberately absent from every
/// signed claim, signature envelope, and canonicalization input.
enum EvidenceReportLanguage: String, CaseIterable, Codable {
    case korean = "ko"
    case english = "en"
    case simplifiedChinese = "zh-Hans"
    case traditionalChinese = "zh-Hant"
    case japanese = "ja"

    static func current(preferredLanguages: [String] = Locale.preferredLanguages) -> EvidenceReportLanguage {
        guard let first = preferredLanguages.first?.lowercased() else { return .english }
        if first.hasPrefix("ko") { return .korean }
        if first.hasPrefix("ja") { return .japanese }
        if first.contains("hant") || first.contains("zh-tw") || first.contains("zh-hk") || first.contains("zh-mo") {
            return .traditionalChinese
        }
        if first.hasPrefix("zh") { return .simplifiedChinese }
        return .english
    }
}

struct EvidenceReportCopy: Equatable {
    let title: String
    let packageID: String
    let deviceTime: String
    let location: String
    let displayCopy: String
    let originalEvidencePackage: String
    let unsigned: String
    let derivativeGuidance: String

    static func localized(_ language: EvidenceReportLanguage) -> EvidenceReportCopy {
        switch language {
        case .korean:
            return .init(
                title: "사진 증거 읽기용 보고서",
                packageID: "패키지 ID",
                deviceTime: "기기에서 관찰된 촬영 시각",
                location: "기기에서 관찰된 촬영 위치",
                displayCopy: "이 문서는 사람이 읽기 위한 표시 사본입니다.",
                originalEvidencePackage: "EvidencePackage/의 원본 증거 패키지가 검증 대상입니다.",
                unsigned: "이 PDF 보고서는 서명되지 않았습니다.",
                derivativeGuidance: "공유·인쇄된 파생물만으로 무결성을 판단하지 말고 원본 패키지를 독립 검증하십시오."
            )
        case .english:
            return .init(
                title: "Photo Evidence Reading Report",
                packageID: "Package ID",
                deviceTime: "Capture time observed by device",
                location: "Capture location observed by device",
                displayCopy: "This document is a human-readable display copy.",
                originalEvidencePackage: "The original evidence package in EvidencePackage/ is the verification subject.",
                unsigned: "This PDF report is unsigned.",
                derivativeGuidance: "Do not infer integrity from a shared or printed derivative; independently verify the original package."
            )
        case .simplifiedChinese:
            return .init(
                title: "照片证据阅读报告",
                packageID: "证据包 ID",
                deviceTime: "设备记录的拍摄时间",
                location: "设备记录的拍摄位置",
                displayCopy: "本文档仅为便于阅读的显示副本。",
                originalEvidencePackage: "EvidencePackage/ 中的原始证据包才是验证对象。",
                unsigned: "此 PDF 报告未经签名。",
                derivativeGuidance: "请勿仅凭共享或打印的派生文件判断完整性；请独立验证原始证据包。"
            )
        case .traditionalChinese:
            return .init(
                title: "照片證據閱讀報告",
                packageID: "證據套件 ID",
                deviceTime: "裝置記錄的拍攝時間",
                location: "裝置記錄的拍攝位置",
                displayCopy: "本文件僅為方便閱讀的顯示副本。",
                originalEvidencePackage: "EvidencePackage/ 中的原始證據套件才是驗證對象。",
                unsigned: "此 PDF 報告未經簽署。",
                derivativeGuidance: "請勿僅憑分享或列印的衍生檔案判斷完整性；請獨立驗證原始證據套件。"
            )
        case .japanese:
            return .init(
                title: "写真証拠閲覧レポート",
                packageID: "パッケージID",
                deviceTime: "デバイスが記録した撮影時刻",
                location: "デバイスが記録した撮影場所",
                displayCopy: "この文書は人が読むための表示用コピーです。",
                originalEvidencePackage: "検証対象はEvidencePackage/内の元の証拠パッケージです。",
                unsigned: "このPDFレポートは署名されていません。",
                derivativeGuidance: "共有または印刷された派生物だけで完全性を判断せず、元のパッケージを独立して検証してください。"
            )
        }
    }
}

struct EvidenceVideoReportCopy: Equatable {
    let title: String
    let packageID: String
    let deviceTime: String
    let finalizedTime: String
    let mediaDigest: String
    let videoTrack: String
    let audioIncluded: String
    let yesValue: String
    let noValue: String
    let location: String
    let displayCopy: String
    let originalEvidencePackage: String
    let unsigned: String
    let derivativeGuidance: String
    let visualSupplementTitle: String
    let keyframeSequenceHeading: String
    let zoomedDetailHeading: String
    let plateCandidatesHeading: String
    let bookmarksHeading: String
    let verifyPortalHeading: String

    static func localized(_ language: EvidenceReportLanguage) -> EvidenceVideoReportCopy {
        let base = EvidenceReportCopy.localized(language)
        switch language {
        case .korean:
            return .init(
                title: "영상 증거 읽기용 보고서",
                packageID: base.packageID,
                deviceTime: base.deviceTime,
                finalizedTime: "봉인 완료 시각",
                mediaDigest: "원본 미디어 SHA-256",
                videoTrack: "영상 트랙",
                audioIncluded: "오디오 포함",
                yesValue: "포함",
                noValue: "미포함",
                location: base.location,
                displayCopy: base.displayCopy,
                originalEvidencePackage: base.originalEvidencePackage,
                unsigned: base.unsigned,
                derivativeGuidance: base.derivativeGuidance,
                visualSupplementTitle: "시각 보조 자료 (비서명 파생 사본)",
                keyframeSequenceHeading: "연속 6프레임 정밀 타임라인 (~0.12초 간격)",
                zoomedDetailHeading: "2.5배 확대 및 결정론적 명암·암부 보정 ROI (생성형 AI 미사용)",
                plateCandidatesHeading: "기계 보조 번호판 후보",
                bookmarksHeading: "북마크 및 감지 이벤트 시각",
                verifyPortalHeading: "독립 온라인 검증 도구"
            )
        case .english:
            return .init(
                title: "Video Evidence Reading Report",
                packageID: base.packageID,
                deviceTime: base.deviceTime,
                finalizedTime: "Finalization time observed by device",
                mediaDigest: "Original media SHA-256",
                videoTrack: "Video track",
                audioIncluded: "Audio included",
                yesValue: "Yes",
                noValue: "No",
                location: base.location,
                displayCopy: base.displayCopy,
                originalEvidencePackage: base.originalEvidencePackage,
                unsigned: base.unsigned,
                derivativeGuidance: base.derivativeGuidance,
                visualSupplementTitle: "Visual Supplement (Unsigned Derivative Copy)",
                keyframeSequenceHeading: "6-Frame Consecutive Exact Timeline (~0.12s Interval)",
                zoomedDetailHeading: "2.5x Deterministic Contrast & Shadow-Lifted ROI (Non-Generative)",
                plateCandidatesHeading: "Machine-Assisted Plate Candidates",
                bookmarksHeading: "Bookmarks & Detected Events",
                verifyPortalHeading: "Independent Verification Tool"
            )
        case .simplifiedChinese:
            return .init(
                title: "视频证据阅读报告",
                packageID: base.packageID,
                deviceTime: base.deviceTime,
                finalizedTime: "设备记录的封装完成时间",
                mediaDigest: "原始媒体 SHA-256",
                videoTrack: "视频轨道",
                audioIncluded: "包含音频",
                yesValue: "是",
                noValue: "否",
                location: base.location,
                displayCopy: base.displayCopy,
                originalEvidencePackage: base.originalEvidencePackage,
                unsigned: base.unsigned,
                derivativeGuidance: base.derivativeGuidance,
                visualSupplementTitle: "视觉辅助附页（未签名派生副本）",
                keyframeSequenceHeading: "连续 6 帧精确时间线（约 0.12 秒间隔）",
                zoomedDetailHeading: "2.5 倍放大与确定性对比度/暗部增强区域（非生成式 AI）",
                plateCandidatesHeading: "机器辅助车牌候选",
                bookmarksHeading: "书签与检测事件时间点",
                verifyPortalHeading: "独立校验工具"
            )
        case .traditionalChinese:
            return .init(
                title: "影片證據閱讀報告",
                packageID: base.packageID,
                deviceTime: base.deviceTime,
                finalizedTime: "裝置記錄的封裝完成時間",
                mediaDigest: "原始媒體 SHA-256",
                videoTrack: "視訊軌道",
                audioIncluded: "包含音訊",
                yesValue: "是",
                noValue: "否",
                location: base.location,
                displayCopy: base.displayCopy,
                originalEvidencePackage: base.originalEvidencePackage,
                unsigned: base.unsigned,
                derivativeGuidance: base.derivativeGuidance,
                visualSupplementTitle: "視覺輔助附頁（未簽署衍生副本）",
                keyframeSequenceHeading: "連續 6 影格精確時間軸（約 0.12 秒間隔）",
                zoomedDetailHeading: "2.5 倍放大與確定性對比度/暗部增強區域（非生成式 AI）",
                plateCandidatesHeading: "機器輔助車牌候選",
                bookmarksHeading: "書籤與偵測事件時間點",
                verifyPortalHeading: "獨立驗證工具"
            )
        case .japanese:
            return .init(
                title: "映像証拠閲覧レポート",
                packageID: base.packageID,
                deviceTime: base.deviceTime,
                finalizedTime: "デバイスが記録した封印完了時刻",
                mediaDigest: "元メディア SHA-256",
                videoTrack: "映像トラック",
                audioIncluded: "音声を含む",
                yesValue: "あり",
                noValue: "なし",
                location: base.location,
                displayCopy: base.displayCopy,
                originalEvidencePackage: base.originalEvidencePackage,
                unsigned: base.unsigned,
                derivativeGuidance: base.derivativeGuidance,
                visualSupplementTitle: "視覚補助資料（未署名の派生コピー）",
                keyframeSequenceHeading: "連続6フレーム精密タイムライン（約0.12秒間隔）",
                zoomedDetailHeading: "2.5倍拡大・決定的コントラスト/暗部補正ROI（生成AI不使用）",
                plateCandidatesHeading: "機械補助ナンバー候補",
                bookmarksHeading: "ブックマークおよび検出イベント時刻",
                verifyPortalHeading: "独立検証ツール"
            )
        }
    }
}
