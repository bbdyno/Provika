import Foundation

/// Stable accessors for the String Catalog. This preserves the existing
/// `ProvikaStrings.Localizable` API after migration away from legacy `.strings` files.
enum ProvikaStrings {
    enum Localizable {
        private static func value(_ key: String) -> String {
            NSLocalizedString(key, tableName: "Localizable", bundle: .main, value: key, comment: "")
        }

        enum Common {
            static var cancel: String { value("common.cancel") }
            static var delete: String { value("common.delete") }
            static var ok: String { value("common.ok") }
            static var save: String { value("common.save") }
            static var select: String { value("common.select") }
            static var share: String { value("common.share") }
        }

        enum Error {
            enum Camera { static var bind: String { value("error.camera.bind") } }
            enum Export {
                static func failed(_ reason: String) -> String {
                    String(format: value("error.export.failed"), reason)
                }
            }
            enum Recording { static var failed: String { value("error.recording.failed") } }
        }

        enum Tab {
            static var camera: String { value("tab.camera") }
            static var gallery: String { value("tab.gallery") }
            static var settings: String { value("tab.settings") }
        }

        enum Camera {
            enum Bookmark {
                static var added: String { value("camera.bookmark.added") }
                static var label: String { value("camera.bookmark.label") }
            }
            enum Dim {
                static var active: String { value("camera.dim.active") }
            }
            enum Enhance {
                static var preset: String { value("camera.enhance.preset") }
            }
            enum Permission { enum Denied {
                static var message: String { value("camera.permission.denied.message") }
                static var title: String { value("camera.permission.denied.title") }
            } }
            enum PhotoEvidence {
                static var busy: String { value("camera.photoEvidence.busy") }
                static var failure: String { value("camera.photoEvidence.failure") }
                static var idle: String { value("camera.photoEvidence.idle") }
                static var success: String { value("camera.photoEvidence.success") }
                enum Accessibility {
                    static var hint: String { value("camera.photoEvidence.accessibility.hint") }
                    static var label: String { value("camera.photoEvidence.accessibility.label") }
                }
            }
            enum Plate {
                static func detected(_ plate: String) -> String {
                    String(format: value("camera.plate.detected"), plate)
                }
            }
            enum Prerecord {
                static func indicator(_ seconds: Int) -> String {
                    String(format: value("camera.preRecord.indicator"), seconds)
                }
            }
            enum Record {
                static var start: String { value("camera.record.start") }
                static var stop: String { value("camera.record.stop") }
            }
            enum Recording { static var indicator: String { value("camera.recording.indicator") } }
            enum Seal {
                static var couldNotStart: String { value("camera.seal.couldNotStart") }
                static var nothingRecorded: String { value("camera.seal.nothingRecorded") }
                static var originalKept: String { value("camera.seal.originalKept") }
                static var saved: String { value("camera.seal.saved") }
                static var saving: String { value("camera.seal.saving") }
            }
            enum Sentinel {
                static var active: String { value("camera.sentinel.active") }
                static var label: String { value("camera.sentinel.label") }
                static func triggered(_ reason: String) -> String {
                    String(format: value("camera.sentinel.triggered"), reason)
                }
                enum Reason {
                    static var impact: String { value("camera.sentinel.reason.impact") }
                    static var motion: String { value("camera.sentinel.reason.motion") }
                    static var traffic: String { value("camera.sentinel.reason.traffic") }
                }
            }
            enum Storage {
                static var low: String { value("camera.storage.low") }
            }
            enum Thermal {
                static var throttled: String { value("camera.thermal.throttled") }
            }
            enum Zoom {
                static func label(_ zoom: Double) -> String {
                    String(format: value("camera.zoom.label"), zoom)
                }
            }
            enum Flash { enum Accessibility {
                static var hint: String { value("camera.flash.accessibility.hint") }
                static var label: String { value("camera.flash.accessibility.label") }
                static var off: String { value("camera.flash.accessibility.off") }
                static var on: String { value("camera.flash.accessibility.on") }
            } }
        }

        enum Gallery {
            static var title: String { value("gallery.title") }
            enum DatePicker { static var label: String { value("gallery.datePicker.label") } }
            enum Calendar {
                static var collapse: String { value("gallery.calendar.collapse") }
                static var expand: String { value("gallery.calendar.expand") }
                static var hasRecords: String { value("gallery.calendar.hasRecords") }
                static var nextWeek: String { value("gallery.calendar.nextWeek") }
                static var previousWeek: String { value("gallery.calendar.previousWeek") }
            }
            enum Empty {
                static var dateMessage: String { value("gallery.empty.dateMessage") }
                static var dateTitle: String { value("gallery.empty.dateTitle") }
                static var searchMessage: String { value("gallery.empty.searchMessage") }
                static var searchTitle: String { value("gallery.empty.searchTitle") }
                static var message: String { value("gallery.empty.message") }
                static var title: String { value("gallery.empty.title") }
            }
            enum Export {
                static var assist: String { value("gallery.export.assist") }
                static var package: String { value("gallery.export.package") }
                static var portal: String { value("gallery.export.portal") }
                static var portalCopied: String { value("gallery.export.portalCopied") }
                static var privacyBlur: String { value("gallery.export.privacyBlur") }
                static var original: String { value("gallery.export.original") }
            }
            enum Filter {
                static var allDates: String { value("gallery.filter.allDates") }
                static var photos: String { value("gallery.filter.photos") }
                static var unreported: String { value("gallery.filter.unreported") }
                static var videos: String { value("gallery.filter.videos") }
            }
            enum Recording { enum Accessibility {
                static var hint: String { value("gallery.recording.accessibility.hint") }
                static var label: String { value("gallery.recording.accessibility.label") }
            } }
            enum Recovery {
                static func banner(_ count: Int) -> String {
                    String(format: value("gallery.recovery.banner"), count)
                }
                static var deleteConfirm: String { value("gallery.recovery.deleteConfirm") }
                static var explanation: String { value("gallery.recovery.explanation") }
                static var retry: String { value("gallery.recovery.retry") }
                static var title: String { value("gallery.recovery.title") }
                static var unknownTime: String { value("gallery.recovery.unknownTime") }
            }
            enum Search {
                static var placeholder: String { value("gallery.search.placeholder") }
            }
            enum Selection {
                static var notSelected: String { value("gallery.selection.notSelected") }
                static var selected: String { value("gallery.selection.selected") }
            }
            enum VerifyExternal {
                static var action: String { value("gallery.verifyExternal.action") }
                static func invalid(_ reason: String) -> String {
                    String(format: value("gallery.verifyExternal.invalid"), reason)
                }
                static var valid: String { value("gallery.verifyExternal.valid") }
            }
            enum Detail {
                static var assistNote: String { value("gallery.detail.assistNote") }
                static var bookmarks: String { value("gallery.detail.bookmarks") }
                static var hash: String { value("gallery.detail.hash") }
                static var markReported: String { value("gallery.detail.markReported") }
                static var plateCandidates: String { value("gallery.detail.plateCandidates") }
                static var reported: String { value("gallery.detail.reported") }
                enum Delete { static var confirm: String { value("gallery.detail.delete.confirm") } }
                enum Signature {
                    static var invalid: String { value("gallery.detail.signature.invalid") }
                    static var pending: String { value("gallery.detail.signature.pending") }
                    static var valid: String { value("gallery.detail.signature.valid") }
                }
            }
        }

        enum Settings {
            static var autoDelete: String { value("settings.autoDelete") }
            static var autoPlateDetection: String { value("settings.autoPlateDetection") }
            static var autoViolationRecording: String { value("settings.autoViolationRecording") }
            static var codec: String { value("settings.codec") }
            static var detailBoost: String { value("settings.detailBoost") }
            static var impactSensitivity: String { value("settings.impactSensitivity") }
            static var keepScreenOn: String { value("settings.keepScreenOn") }
            static var oledDimming: String { value("settings.oledDimming") }
            static var preRecord: String { value("settings.preRecord") }
            static var quality: String { value("settings.quality") }
            static var storageUsed: String { value("settings.storageUsed") }
            static var title: String { value("settings.title") }
            static var version: String { value("settings.version") }
            enum Overlay {
                static var device: String { value("settings.overlay.device") }
                static var location: String { value("settings.overlay.location") }
                static var timestamp: String { value("settings.overlay.timestamp") }
            }
            enum PublicKey {
                static var copy: String { value("settings.publicKey.copy") }
                static var loadFailure: String { value("settings.publicKey.loadFailure") }
                static var show: String { value("settings.publicKey.show") }
            }
            enum QuickCapture {
                enum Guide {
                    static var intro: String { value("settings.quickCapture.guide.intro") }
                    static var lockedNote: String { value("settings.quickCapture.guide.lockedNote") }
                    static var title: String { value("settings.quickCapture.guide.title") }
                    enum ActionButton {
                        static var body: String { value("settings.quickCapture.guide.actionButton.body") }
                        static var title: String { value("settings.quickCapture.guide.actionButton.title") }
                    }
                    enum AirPods {
                        static var body: String { value("settings.quickCapture.guide.airPods.body") }
                        static var title: String { value("settings.quickCapture.guide.airPods.title") }
                    }
                    enum CarDisplay {
                        static var body: String { value("settings.quickCapture.guide.carDisplay.body") }
                        static var title: String { value("settings.quickCapture.guide.carDisplay.title") }
                    }
                    enum CameraControl {
                        static var body: String { value("settings.quickCapture.guide.cameraControl.body") }
                        static var title: String { value("settings.quickCapture.guide.cameraControl.title") }
                    }
                    enum ControlCenter {
                        static var body: String { value("settings.quickCapture.guide.controlCenter.body") }
                        static var title: String { value("settings.quickCapture.guide.controlCenter.title") }
                    }
                    enum LockScreen {
                        static var body: String { value("settings.quickCapture.guide.lockScreen.body") }
                        static var title: String { value("settings.quickCapture.guide.lockScreen.title") }
                    }
                    enum Siri {
                        static var body: String { value("settings.quickCapture.guide.siri.body") }
                        static var title: String { value("settings.quickCapture.guide.siri.title") }
                    }
                    enum Watch {
                        static var body: String { value("settings.quickCapture.guide.watch.body") }
                        static var title: String { value("settings.quickCapture.guide.watch.title") }
                    }
                }
            }
            enum QuickLaunch {
                static var footer: String { value("settings.quickLaunch.footer") }
                static var title: String { value("settings.quickLaunch.title") }
                enum Action {
                    static var capturePhoto: String { value("settings.quickLaunch.action.capturePhoto") }
                    static var openCamera: String { value("settings.quickLaunch.action.openCamera") }
                    static var startVideo: String { value("settings.quickLaunch.action.startVideo") }
                }
            }
            enum Section {
                static var about: String { value("settings.section.about") }
                static var overlay: String { value("settings.section.overlay") }
                static var quickCapture: String { value("settings.section.quickCapture") }
                static var recording: String { value("settings.section.recording") }
                static var security: String { value("settings.section.security") }
                static var sentinel: String { value("settings.section.sentinel") }
                static var storage: String { value("settings.section.storage") }
            }
            enum Sensitivity {
                static var high: String { value("settings.sensitivity.high") }
                static var low: String { value("settings.sensitivity.low") }
                static var medium: String { value("settings.sensitivity.medium") }
            }
            enum SigningKey {
                static var regenerate: String { value("settings.signingKey.regenerate") }
                enum Confirm {
                    static var action: String { value("settings.signingKey.confirm.action") }
                    static var message: String { value("settings.signingKey.confirm.message") }
                    static var title: String { value("settings.signingKey.confirm.title") }
                }
            }
            enum Value {
                static var days30: String { value("settings.value.days30") }
                static var days90: String { value("settings.value.days90") }
                static var off: String { value("settings.value.off") }
                static var seconds5: String { value("settings.value.seconds5") }
                static var seconds15: String { value("settings.value.seconds15") }
                static var seconds30: String { value("settings.value.seconds30") }
            }
        }

        enum Support {
            static var footer: String { value("support.footer") }
            static var retry: String { value("support.retry") }
            static var title: String { value("support.title") }
            enum Error { static var generic: String { value("support.error.generic") } }
            enum Thanks {
                static var message: String { value("support.thanks.message") }
                static var title: String { value("support.thanks.title") }
            }
            enum Unavailable {
                static var message: String { value("support.unavailable.message") }
                static var title: String { value("support.unavailable.title") }
            }
            enum Purchase { enum Accessibility {
                static var hint: String { value("support.purchase.accessibility.hint") }
                static var pending: String { value("support.purchase.accessibility.pending") }
                static var purchasing: String { value("support.purchase.accessibility.purchasing") }
            } }
        }
    }
}

/// Chinese IME composition is immutable until marked text commits. Stored user
/// content always preserves the original; only a separate search token may fold case/width.
struct CommittedTextTransformPolicy {
    struct Output: Equatable {
        let preserveOriginal: String
        let searchToken: String
        let composing: Bool
        let committed: Bool
    }

    static func transform(_ input: String, markedText: Bool) -> Output {
        guard !markedText else {
            return Output(preserveOriginal: input, searchToken: input, composing: true, committed: false)
        }
        let search = input.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
        return Output(preserveOriginal: input, searchToken: search, composing: false, committed: true)
    }
}
