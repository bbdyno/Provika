//
//  VideoWriter.swift
//  Provika
//
//  Created by bbdyno on 4/16/26.
//

import AVFoundation
import os

final class VideoWriter {
    enum Mode {
        case pixelBuffer
        case encodedPassthrough
    }

    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor?

    private(set) var mode: Mode = .pixelBuffer
    private(set) var isWriting = false
    private(set) var outputURL: URL?
    private(set) var hasAppendedAudio = false
    private(set) var includesAudioTrack = false
    private(set) var startTime: CMTime?
    /// 저장 공간 부족 등으로 더 쓸 수 없게 됐을 때 한 번만 불린다.
    var onFailure: (() -> Void)?
    private var didReportFailure = false
    private var lastVideoPTS: CMTime = .invalid
    private let logger = Logger(subsystem: "com.bbdyno.app.provika", category: "VideoWriter")

    func startWriting(
        to url: URL,
        width: Int,
        height: Int,
        codec: AVVideoCodecType = .hevc,
        includeAudio: Bool = true,
        audioSettings: [String: Any]? = nil
    ) throws {
        try? FileManager.default.removeItem(at: url)
        outputURL = url
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        Self.enableCrashResilience(on: writer)

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: codec,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: min(max(width * height * 5, 2_000_000), 32_000_000)
            ]
        ]

        let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        vInput.expectsMediaDataInRealTime = true

        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: vInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height
            ]
        )

        if writer.canAdd(vInput) {
            writer.add(vInput)
        }

        videoInput = vInput
        pixelBufferAdaptor = adaptor
        configureAudioInputIfNeeded(on: writer, includeAudio: includeAudio, audioSettings: audioSettings)

        mode = .pixelBuffer
        assetWriter = writer
        startTime = nil
        lastVideoPTS = .invalid
        didReportFailure = false
        hasAppendedAudio = false
        isWriting = true
        logger.info("비디오 작성 시작(픽셀 인코딩): \(url.lastPathComponent)")
    }

    /// `PreRecordBuffer`가 실시간 압축한 `CMSampleBuffer`들과 이후 라이브 압축 샘플들을 재인코딩 없이 하나의 `.mov`로 기록한다.
    func startWritingPassthrough(
        to url: URL,
        videoFormatDescription: CMFormatDescription,
        includeAudio: Bool = true,
        audioSettings: [String: Any]? = nil
    ) throws {
        try? FileManager.default.removeItem(at: url)
        outputURL = url
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        Self.enableCrashResilience(on: writer)

        let vInput = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: nil,
            sourceFormatHint: videoFormatDescription
        )
        vInput.expectsMediaDataInRealTime = true

        guard writer.canAdd(vInput) else {
            throw CocoaError(.fileWriteUnknown)
        }
        writer.add(vInput)

        videoInput = vInput
        pixelBufferAdaptor = nil
        configureAudioInputIfNeeded(on: writer, includeAudio: includeAudio, audioSettings: audioSettings)

        mode = .encodedPassthrough
        assetWriter = writer
        startTime = nil
        lastVideoPTS = .invalid
        didReportFailure = false
        hasAppendedAudio = false
        isWriting = true
        logger.info("비디오 작성 시작(압축 패스스루): \(url.lastPathComponent)")
    }

    /// 선녹화된 압축 비디오·오디오 버퍼를 타임스탬프 순으로 인터리빙해 프레임 드롭 없이 기록한다.
    func appendPreRecordedBuffers(video: [CMSampleBuffer], audio: [CMSampleBuffer]) {
        guard isWriting, mode == .encodedPassthrough, !video.isEmpty else { return }
        let firstVideoPTS = CMSampleBufferGetPresentationTimeStamp(video[0])

        let validAudio = includesAudioTrack ? audio.filter {
            CMTimeCompare(CMSampleBufferGetPresentationTimeStamp($0), firstVideoPTS) >= 0
        } : []

        var vIndex = 0
        var aIndex = 0
        while vIndex < video.count || aIndex < validAudio.count {
            guard isWriting, assetWriter?.status != .failed else { break }
            let takeVideo: Bool
            if vIndex == 0 {
                // 첫 샘플은 반드시 비디오 IDR 키프레임이어야 세션 시작 시각이 정확히 맞춰진다.
                takeVideo = true
            } else if vIndex < video.count, aIndex < validAudio.count {
                let vPTS = CMSampleBufferGetPresentationTimeStamp(video[vIndex])
                let aPTS = CMSampleBufferGetPresentationTimeStamp(validAudio[aIndex])
                takeVideo = CMTimeCompare(vPTS, aPTS) <= 0
            } else {
                takeVideo = vIndex < video.count
            }

            if takeVideo {
                appendEncodedVideoBuffer(video[vIndex], waitForReady: true)
                vIndex += 1
            } else {
                appendAudioBuffer(validAudio[aIndex], waitForReady: true)
                aIndex += 1
            }
        }
    }

    func appendVideoBuffer(_ pixelBuffer: CVPixelBuffer, at presentationTime: CMTime) {
        guard isWriting, mode == .pixelBuffer, let writer = assetWriter, let adaptor = pixelBufferAdaptor else { return }
        reportFailureIfNeeded(writer)
        guard presentationTime.isValid, presentationTime.isNumeric else { return }
        if lastVideoPTS.isValid, CMTimeCompare(presentationTime, lastVideoPTS) <= 0 { return }

        if startTime == nil {
            guard writer.startWriting() else {
                logger.error("AVAssetWriter 시작 실패: \(String(describing: writer.error))")
                isWriting = false
                return
            }
            writer.startSession(atSourceTime: presentationTime)
            startTime = presentationTime
        }

        guard let videoInput, videoInput.isReadyForMoreMediaData else { return }
        if adaptor.append(pixelBuffer, withPresentationTime: presentationTime) {
            lastVideoPTS = presentationTime
        } else {
            reportFailureIfNeeded(writer)
        }
    }

    func appendEncodedVideoBuffer(_ sampleBuffer: CMSampleBuffer, waitForReady: Bool = false) {
        guard isWriting, mode == .encodedPassthrough, let writer = assetWriter, let videoInput else { return }
        reportFailureIfNeeded(writer)
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts.isValid, pts.isNumeric else { return }
        if lastVideoPTS.isValid, CMTimeCompare(pts, lastVideoPTS) <= 0 { return }

        if startTime == nil {
            guard PreRecordBuffer.isKeyframe(sampleBuffer) else { return }
            guard writer.startWriting() else {
                logger.error("AVAssetWriter 패스스루 시작 실패: \(String(describing: writer.error))")
                isWriting = false
                return
            }
            writer.startSession(atSourceTime: pts)
            startTime = pts
        }

        if waitForReady {
            waitUntilReady(videoInput, writer: writer)
        }
        guard writer.status == .writing, videoInput.isReadyForMoreMediaData else { return }
        if videoInput.append(sampleBuffer) {
            lastVideoPTS = pts
        }
    }

    func appendAudioBuffer(_ sampleBuffer: CMSampleBuffer, waitForReady: Bool = false) {
        guard isWriting, let startTime, let writer = assetWriter, let audioInput else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts.isValid, CMTimeCompare(pts, startTime) >= 0 else { return }

        if waitForReady {
            waitUntilReady(audioInput, writer: writer)
        }
        guard writer.status == .writing, audioInput.isReadyForMoreMediaData else { return }
        if audioInput.append(sampleBuffer) {
            hasAppendedAudio = true
        }
    }

    func finishWriting() async -> URL? {
        guard isWriting, let writer = assetWriter else { return nil }
        isWriting = false
        guard startTime != nil else {
            writer.cancelWriting()
            return nil
        }
        // 쓰는 도중 실패한 파일은 지우지 않는다. 마지막 조각까지는 재생되므로 복구에 쓴다.
        guard writer.status == .writing else {
            logger.error("비디오 작성 중단됨: \(String(describing: writer.error))")
            return nil
        }

        videoInput?.markAsFinished()
        audioInput?.markAsFinished()

        await writer.finishWriting()

        if writer.status == .completed {
            logger.info("비디오 작성 완료: \(writer.outputURL.lastPathComponent)")
            return writer.outputURL
        } else {
            logger.error("비디오 작성 실패: \(String(describing: writer.error))")
            return nil
        }
    }

    // MARK: - Private

    /// 앱이 강제 종료돼도 직전 조각까지 재생되도록 주기적으로 조각을 닫는다.
    private static func enableCrashResilience(on writer: AVAssetWriter) {
        writer.movieFragmentInterval = CMTime(seconds: 5, preferredTimescale: 600)
        writer.initialMovieFragmentInterval = CMTime(seconds: 1, preferredTimescale: 600)
    }

    private func reportFailureIfNeeded(_ writer: AVAssetWriter) {
        guard writer.status == .failed, !didReportFailure else { return }
        didReportFailure = true
        logger.error("비디오 작성 실패: \(String(describing: writer.error))")
        onFailure?()
    }

    private func configureAudioInputIfNeeded(
        on writer: AVAssetWriter,
        includeAudio: Bool,
        audioSettings: [String: Any]?
    ) {
        guard includeAudio else {
            audioInput = nil
            includesAudioTrack = false
            return
        }
        let aSettings = audioSettings ?? [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 44100.0,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 128000
        ]
        let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: aSettings)
        aInput.expectsMediaDataInRealTime = true
        if writer.canAdd(aInput) {
            writer.add(aInput)
            audioInput = aInput
            includesAudioTrack = true
        } else {
            audioInput = nil
            includesAudioTrack = false
        }
    }

    private func waitUntilReady(_ input: AVAssetWriterInput, writer: AVAssetWriter) {
        var attempts = 0
        while !input.isReadyForMoreMediaData, writer.status == .writing, attempts < 200 {
            Thread.sleep(forTimeInterval: 0.0015)
            attempts += 1
        }
    }
}
