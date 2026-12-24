//
//  PreRecordBuffer.swift
//  Provika
//
//  Created by bbdyno on 4/16/26.
//

import AVFoundation
import CoreMedia
import ImageIO
import VideoToolbox
import os

/// 실시간 `VTCompressionSession` 인코딩으로 선녹화 버퍼를 압축 `CMSampleBuffer` 링 버퍼에 보관한다.
/// 비압축 `32BGRA` 픽셀 버퍼(~7.5GB) 대신 압축 비트스트림만 보유해 메모리를 ~99% 절감하며,
/// 1초 간격 IDR 키프레임 경계로만 트리밍하여 플러시 시 항상 키프레임부터 무결하게 시작한다.
///
/// 락 계층 불변식 (실기기 AppleAVE 하드웨어 인코더 데드락 방지):
/// - `encoderLock` → `sampleLock` 단방향 순서만 허용한다.
/// - 실기기 `VTCompressionSession` 콜백(`handleCompressedSample`)은 VideoToolbox 내부 XPC 큐(별도 스레드)에서
///   호출되므로, `VTCompressionSession*` API(`Create`, `SetProperty`, `EncodeFrame`, `CompleteFrames`, `Invalidate`)를
///   호출하는 동안에는 절대 `sampleLock`을 쥐지 않는다. 콜백은 말단 리프 락인 `sampleLock`만 짧게 획득한다.
final class PreRecordBuffer {
    struct EncodedVideoSample {
        let sampleBuffer: CMSampleBuffer
        let presentationTime: CMTime
        let isKeyframe: Bool
        let byteCount: Int
    }

    struct FlushedSegment {
        let video: [CMSampleBuffer]
        let audio: [CMSampleBuffer]
        let formatDescription: CMFormatDescription?
        let orientation: CGImagePropertyOrientation
        let dimensions: CMVideoDimensions
    }

    private enum EncodeTarget: Int {
        case ringBuffer = 0
        case liveDirect = 1
    }

    // encoderLock: compressionSession 생성·인코딩·플러시·해제 직렬화
    private let encoderLock = NSLock()
    // sampleLock: 말단 리프 락 — 메모리 버퍼/설정 상태만 보호하며 외부 호출이나 VT API 호출 중 절대 보유하지 않는다.
    private let sampleLock = NSLock()
    private let logger = Logger(subsystem: "com.bbdyno.app.provika", category: "PreRecord")

    private var videoSamples: [EncodedVideoSample] = []
    private var audioBuffers: [CMSampleBuffer] = []
    private var bufferDuration: TimeInterval
    private var preferredCodec: AVVideoCodecType = .hevc
    private var expectedFrameRate: Int = 30

    private var compressionSession: VTCompressionSession?
    private var sessionWidth: Int32 = 0
    private var sessionHeight: Int32 = 0
    private var sessionCodec: AVVideoCodecType = .hevc
    private var activeOrientation: CGImagePropertyOrientation = .up
    private var lastKeyframePTS: CMTime = .invalid
    private var pendingLiveEncodedSample: CMSampleBuffer?
    private var lastNotifiedSeconds: Int = 0

    var onBufferedSecondsChanged: ((Int) -> Void)?

    var isEnabled: Bool {
        sampleLock.lock()
        defer { sampleLock.unlock() }
        return bufferDuration > 0
    }

    /// 설정된 목표 버퍼 시간(초). 기존 호출부 호환용.
    var targetBufferSeconds: Int {
        sampleLock.lock()
        defer { sampleLock.unlock() }
        return max(0, Int(bufferDuration))
    }

    /// 현재 실제로 링 버퍼에 확보된 선녹화 시간(0 ~ `Int(bufferDuration)` 초).
    var currentBufferedSeconds: Int {
        sampleLock.lock()
        defer { sampleLock.unlock() }
        return computeBufferedSecondsSampleLocked()
    }

    var currentBufferSeconds: Int {
        currentBufferedSeconds
    }

    /// 현재 보유한 압축 비트스트림 총 바이트 수(메모리 검증·진단용).
    var bufferedVideoByteCount: Int {
        sampleLock.lock()
        defer { sampleLock.unlock() }
        return videoSamples.reduce(0) { $0 + $1.byteCount }
    }

    var bufferedVideoFrameCount: Int {
        sampleLock.lock()
        defer { sampleLock.unlock() }
        return videoSamples.count
    }

    var currentOrientation: CGImagePropertyOrientation {
        sampleLock.lock()
        defer { sampleLock.unlock() }
        return activeOrientation
    }

    init(duration: TimeInterval = 0, codec: AVVideoCodecType = .hevc, frameRate: Int = 30) {
        self.bufferDuration = duration
        self.preferredCodec = codec
        self.expectedFrameRate = max(1, frameRate)
    }

    deinit {
        if let session = compressionSession {
            VTCompressionSessionInvalidate(session)
            compressionSession = nil
        }
    }

    func updateDuration(_ duration: TimeInterval) {
        var changedSeconds: Int?
        var shouldInvalidate = false

        encoderLock.lock()
        sampleLock.lock()
        bufferDuration = max(0, duration)
        if bufferDuration <= 0 {
            videoSamples.removeAll()
            audioBuffers.removeAll()
            lastKeyframePTS = .invalid
            pendingLiveEncodedSample = nil
            shouldInvalidate = true
        } else {
            trimToWindowSampleLocked()
            trimAudioToWindowSampleLocked()
        }
        let nowSeconds = computeBufferedSecondsSampleLocked()
        if nowSeconds != lastNotifiedSeconds {
            lastNotifiedSeconds = nowSeconds
            changedSeconds = nowSeconds
        }
        sampleLock.unlock()

        if shouldInvalidate {
            invalidateSessionEncoderLocked()
        }
        encoderLock.unlock()

        if let changedSeconds {
            onBufferedSecondsChanged?(changedSeconds)
        }
    }

    func updateConfiguration(codec: AVVideoCodecType, frameRate: Int) {
        var changedSeconds: Int?
        var codecChanged = false
        let normalizedFPS = max(1, frameRate)

        encoderLock.lock()
        sampleLock.lock()
        codecChanged = (preferredCodec != codec)
        preferredCodec = codec
        expectedFrameRate = normalizedFPS
        if codecChanged {
            videoSamples.removeAll()
            audioBuffers.removeAll()
            lastKeyframePTS = .invalid
            pendingLiveEncodedSample = nil
            if lastNotifiedSeconds != 0 {
                lastNotifiedSeconds = 0
                changedSeconds = 0
            }
        }
        sampleLock.unlock()

        if codecChanged {
            invalidateSessionEncoderLocked()
        } else if let session = compressionSession {
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: normalizedFPS as CFNumber)
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: normalizedFPS as CFNumber)
        }
        encoderLock.unlock()

        if let changedSeconds {
            onBufferedSecondsChanged?(changedSeconds)
        }
    }

    /// 녹화 전 선녹화 상태에서 기기 방향이 바뀌면 새 해상도로 압축 세션을 즉시 재설정한다.
    func updateOrientationIfIdle(_ orientation: CGImagePropertyOrientation) {
        var changedSeconds: Int?
        var didChange = false

        encoderLock.lock()
        sampleLock.lock()
        if activeOrientation != orientation {
            activeOrientation = orientation
            videoSamples.removeAll()
            audioBuffers.removeAll()
            lastKeyframePTS = .invalid
            pendingLiveEncodedSample = nil
            didChange = true
            if lastNotifiedSeconds != 0 {
                lastNotifiedSeconds = 0
                changedSeconds = 0
            }
        }
        sampleLock.unlock()

        if didChange {
            invalidateSessionEncoderLocked()
        }
        encoderLock.unlock()

        if let changedSeconds {
            onBufferedSecondsChanged?(changedSeconds)
        }
    }

    func appendVideo(
        time: CMTime,
        renderedBuffer: CVPixelBuffer,
        orientation: CGImagePropertyOrientation = .up
    ) {
        guard time.isValid, time.isNumeric else { return }

        var changedSeconds: Int?
        let width = Int32(CVPixelBufferGetWidth(renderedBuffer))
        let height = Int32(CVPixelBufferGetHeight(renderedBuffer))

        encoderLock.lock()

        sampleLock.lock()
        let enabled = bufferDuration > 0
        let targetCodec = preferredCodec
        let targetFPS = expectedFrameRate
        let orientationChanged = (orientation != activeOrientation)
        if !enabled {
            sampleLock.unlock()
            encoderLock.unlock()
            return
        }
        if orientationChanged {
            activeOrientation = orientation
            videoSamples.removeAll()
            audioBuffers.removeAll()
            lastKeyframePTS = .invalid
        }
        sampleLock.unlock()

        if orientationChanged
            || compressionSession == nil
            || width != sessionWidth
            || height != sessionHeight
            || targetCodec != sessionCodec {
            sampleLock.lock()
            videoSamples.removeAll()
            audioBuffers.removeAll()
            lastKeyframePTS = .invalid
            sampleLock.unlock()

            invalidateSessionEncoderLocked()
            guard createCompressionSessionEncoderLocked(
                width: width,
                height: height,
                codec: targetCodec,
                fps: targetFPS
            ) else {
                encoderLock.unlock()
                return
            }
        }

        _ = encodeFrameEncoderLocked(
            pixelBuffer: renderedBuffer,
            presentationTime: time,
            target: .ringBuffer,
            expectedFPS: targetFPS,
            completeImmediately: true
        )

        sampleLock.lock()
        let nowSeconds = computeBufferedSecondsSampleLocked()
        if nowSeconds != lastNotifiedSeconds {
            lastNotifiedSeconds = nowSeconds
            changedSeconds = nowSeconds
        }
        sampleLock.unlock()

        encoderLock.unlock()

        if let changedSeconds {
            onBufferedSecondsChanged?(changedSeconds)
        }
    }

    /// 선녹화 플러시 직후 진행되는 본 녹화 프레임을 동일한 `VTCompressionSession`으로 끊김 없이 인코딩한다.
    func encodeLiveFrame(
        time: CMTime,
        renderedBuffer: CVPixelBuffer,
        orientation: CGImagePropertyOrientation
    ) -> CMSampleBuffer? {
        guard time.isValid, time.isNumeric else { return nil }

        let width = Int32(CVPixelBufferGetWidth(renderedBuffer))
        let height = Int32(CVPixelBufferGetHeight(renderedBuffer))

        encoderLock.lock()
        defer { encoderLock.unlock() }

        sampleLock.lock()
        let targetCodec = preferredCodec
        let targetFPS = expectedFrameRate
        let orientationChanged = (orientation != activeOrientation)
        if orientationChanged {
            activeOrientation = orientation
            lastKeyframePTS = .invalid
        }
        pendingLiveEncodedSample = nil
        sampleLock.unlock()

        if compressionSession == nil
            || width != sessionWidth
            || height != sessionHeight
            || orientationChanged {
            invalidateSessionEncoderLocked()
            guard createCompressionSessionEncoderLocked(
                width: width,
                height: height,
                codec: targetCodec,
                fps: targetFPS
            ) else {
                return nil
            }
        }

        _ = encodeFrameEncoderLocked(
            pixelBuffer: renderedBuffer,
            presentationTime: time,
            target: .liveDirect,
            expectedFPS: targetFPS,
            completeImmediately: true
        )

        sampleLock.lock()
        let encoded = pendingLiveEncodedSample
        pendingLiveEncodedSample = nil
        sampleLock.unlock()
        return encoded
    }

    func appendAudio(sampleBuffer: CMSampleBuffer) {
        sampleLock.lock()
        defer { sampleLock.unlock() }
        guard bufferDuration > 0 else { return }
        audioBuffers.append(sampleBuffer)
        trimAudioToWindowSampleLocked()
    }

    func flush() -> FlushedSegment {
        var changedSeconds: Int?

        encoderLock.lock()
        if let session = compressionSession {
            // sampleLock을 쥐지 않은 상태에서 완료 대기하므로 별도 스레드 XPC 콜백이 절대 블록되지 않는다.
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        }
        let dims = CMVideoDimensions(width: sessionWidth, height: sessionHeight)

        sampleLock.lock()
        trimLeadingNonKeyframesSampleLocked()
        trimAudioToWindowSampleLocked()

        let video = videoSamples.map(\.sampleBuffer)
        let audio = audioBuffers
        let formatDesc = video.first.flatMap { CMSampleBufferGetFormatDescription($0) }
        let orientation = activeOrientation

        videoSamples.removeAll()
        audioBuffers.removeAll()
        if lastNotifiedSeconds != 0 {
            lastNotifiedSeconds = 0
            changedSeconds = 0
        }
        let videoCount = video.count
        let audioCount = audio.count
        sampleLock.unlock()
        encoderLock.unlock()

        logger.info("선녹화 압축 버퍼 플러시: 비디오 \(videoCount)프레임, 오디오 \(audioCount)프레임")
        if let changedSeconds {
            onBufferedSecondsChanged?(changedSeconds)
        }
        return FlushedSegment(
            video: video,
            audio: audio,
            formatDescription: formatDesc,
            orientation: orientation,
            dimensions: dims
        )
    }

    func clear(invalidateEncoder: Bool = false) {
        var changedSeconds: Int?

        encoderLock.lock()
        if invalidateEncoder {
            invalidateSessionEncoderLocked()
        }

        sampleLock.lock()
        videoSamples.removeAll()
        audioBuffers.removeAll()
        if invalidateEncoder {
            lastKeyframePTS = .invalid
            pendingLiveEncodedSample = nil
        }
        if lastNotifiedSeconds != 0 {
            lastNotifiedSeconds = 0
            changedSeconds = 0
        }
        sampleLock.unlock()
        encoderLock.unlock()

        if let changedSeconds {
            onBufferedSecondsChanged?(changedSeconds)
        }
    }

    static func isKeyframe(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
              let first = attachments.first else {
            return true
        }
        let notSync = (first[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
        return !notSync
    }

    // MARK: - Private (encoderLock held, sampleLock NOT held)

    private func createCompressionSessionEncoderLocked(
        width: Int32,
        height: Int32,
        codec: AVVideoCodecType,
        fps: Int
    ) -> Bool {
        guard width > 0, height > 0 else { return false }

        let requestedCodecType: CMVideoCodecType = (codec == .h264) ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC
        var createdSession: VTCompressionSession?
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        var status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: width,
            height: height,
            codecType: requestedCodecType,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: Self.compressionOutputCallback,
            refcon: selfPtr,
            compressionSessionOut: &createdSession
        )

        var resolvedCodec = codec
        if (status != noErr || createdSession == nil), requestedCodecType == kCMVideoCodecType_HEVC {
            status = VTCompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                width: width,
                height: height,
                codecType: kCMVideoCodecType_H264,
                encoderSpecification: nil,
                imageBufferAttributes: nil,
                compressedDataAllocator: nil,
                outputCallback: Self.compressionOutputCallback,
                refcon: selfPtr,
                compressionSessionOut: &createdSession
            )
            resolvedCodec = .h264
        }

        guard status == noErr, let session = createdSession else {
            logger.error("VTCompressionSession 생성 실패: status=\(status)")
            return false
        }

        let normalizedFPS = max(1, fps)
        let pixelCount = Int(width) * Int(height)
        let bitsPerPixel = normalizedFPS > 30 ? 5 : 4
        let targetBitrate = min(max(pixelCount * bitsPerPixel, 2_000_000), 28_000_000)

        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: normalizedFPS as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: normalizedFPS as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: 1.0 as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: targetBitrate as CFNumber)
        VTCompressionSessionPrepareToEncodeFrames(session)

        compressionSession = session
        sessionWidth = width
        sessionHeight = height
        sessionCodec = resolvedCodec

        sampleLock.lock()
        lastKeyframePTS = .invalid
        sampleLock.unlock()
        return true
    }

    private func encodeFrameEncoderLocked(
        pixelBuffer: CVPixelBuffer,
        presentationTime: CMTime,
        target: EncodeTarget,
        expectedFPS: Int,
        completeImmediately: Bool
    ) -> Bool {
        guard let session = compressionSession else { return false }

        sampleLock.lock()
        let shouldForceKeyframe: Bool = {
            if !lastKeyframePTS.isValid || (target == .ringBuffer && videoSamples.isEmpty) {
                return true
            }
            let elapsed = CMTimeGetSeconds(presentationTime) - CMTimeGetSeconds(lastKeyframePTS)
            return elapsed >= 0.98 || elapsed < 0
        }()
        if shouldForceKeyframe {
            lastKeyframePTS = presentationTime
        }
        sampleLock.unlock()

        var frameProperties: CFDictionary?
        if shouldForceKeyframe {
            frameProperties = [kVTEncodeFrameOptionKey_ForceKeyFrame as String: true] as CFDictionary
        }

        let frameDuration = CMTime(value: 1, timescale: CMTimeScale(max(1, expectedFPS)))
        let targetPtr = UnsafeMutableRawPointer(bitPattern: target.rawValue + 1)
        var infoFlags = VTEncodeInfoFlags()

        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: presentationTime,
            duration: frameDuration,
            frameProperties: frameProperties,
            sourceFrameRefcon: targetPtr,
            infoFlagsOut: &infoFlags
        )

        guard status == noErr else {
            logger.warning("프레임 압축 실패: status=\(status)")
            return false
        }

        if completeImmediately {
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: presentationTime)
        }
        return true
    }

    private func invalidateSessionEncoderLocked() {
        if let session = compressionSession {
            // VTCompressionSessionInvalidate 역시 내부 콜백을 비울 수 있으므로 sampleLock 미보유 상태에서 호출한다.
            VTCompressionSessionInvalidate(session)
            compressionSession = nil
        }
        sessionWidth = 0
        sessionHeight = 0
    }

    // MARK: - Private (sampleLock ONLY — Leaf Lock)

    private func handleCompressedSample(_ sampleBuffer: CMSampleBuffer, target: EncodeTarget) {
        guard CMSampleBufferDataIsReady(sampleBuffer) else { return }

        sampleLock.lock()
        defer { sampleLock.unlock() }

        switch target {
        case .liveDirect:
            pendingLiveEncodedSample = sampleBuffer
        case .ringBuffer:
            guard bufferDuration > 0 else { return }
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            let keyframe = Self.isKeyframe(sampleBuffer)
            if keyframe {
                lastKeyframePTS = pts
            }
            if videoSamples.isEmpty && !keyframe {
                return
            }
            let byteLength = CMSampleBufferGetTotalSampleSize(sampleBuffer)
            videoSamples.append(EncodedVideoSample(
                sampleBuffer: sampleBuffer,
                presentationTime: pts,
                isKeyframe: keyframe,
                byteCount: max(0, byteLength)
            ))
            trimToWindowSampleLocked()
        }
    }

    private func trimLeadingNonKeyframesSampleLocked() {
        if let firstKeyframeIndex = videoSamples.firstIndex(where: \.isKeyframe) {
            if firstKeyframeIndex > 0 {
                videoSamples.removeFirst(firstKeyframeIndex)
            }
        } else {
            videoSamples.removeAll()
        }
    }

    private func trimToWindowSampleLocked() {
        trimLeadingNonKeyframesSampleLocked()
        guard let newest = videoSamples.last else { return }
        let newestSeconds = CMTimeGetSeconds(newest.presentationTime)

        while let nextKeyframeIndex = videoSamples.dropFirst().firstIndex(where: \.isKeyframe) {
            let nextKeyframeSeconds = CMTimeGetSeconds(videoSamples[nextKeyframeIndex].presentationTime)
            if newestSeconds - nextKeyframeSeconds >= bufferDuration {
                videoSamples.removeFirst(nextKeyframeIndex)
            } else {
                break
            }
        }
    }

    private func trimAudioToWindowSampleLocked() {
        guard let videoStart = videoSamples.first else {
            if let newestAudio = audioBuffers.last {
                let newestSec = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(newestAudio))
                audioBuffers.removeAll {
                    newestSec - CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp($0)) > bufferDuration
                }
            }
            return
        }
        let videoStartTime = videoStart.presentationTime
        audioBuffers.removeAll { buffer in
            let time = CMSampleBufferGetPresentationTimeStamp(buffer)
            return CMTimeCompare(time, videoStartTime) < 0
        }
    }

    private func computeBufferedSecondsSampleLocked() -> Int {
        guard bufferDuration > 0,
              let oldest = videoSamples.first,
              let newest = videoSamples.last else {
            return 0
        }
        let frameStep = 1.0 / Double(max(1, expectedFrameRate))
        let span = max(0, CMTimeGetSeconds(newest.presentationTime) - CMTimeGetSeconds(oldest.presentationTime) + frameStep)
        let clamped = min(bufferDuration, span)
        return max(0, min(Int(bufferDuration), Int(clamped.rounded(.down))))
    }

    private static let compressionOutputCallback: VTCompressionOutputCallback = {
        outputCallbackRefCon,
        sourceFrameRefCon,
        status,
        infoFlags,
        sampleBuffer in
        guard status == noErr,
              !infoFlags.contains(.frameDropped),
              let outputCallbackRefCon,
              let sampleBuffer else {
            return
        }
        let buffer = Unmanaged<PreRecordBuffer>.fromOpaque(outputCallbackRefCon).takeUnretainedValue()
        let rawTarget = (Int(bitPattern: sourceFrameRefCon) - 1)
        let target = EncodeTarget(rawValue: rawTarget) ?? .ringBuffer
        buffer.handleCompressedSample(sampleBuffer, target: target)
    }
}
