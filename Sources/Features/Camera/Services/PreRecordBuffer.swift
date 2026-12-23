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

    private let lock = NSRecursiveLock()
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
        lock.lock()
        defer { lock.unlock() }
        return bufferDuration > 0
    }

    /// 설정된 목표 버퍼 시간(초). 기존 호출부 호환용.
    var targetBufferSeconds: Int {
        lock.lock()
        defer { lock.unlock() }
        return max(0, Int(bufferDuration))
    }

    /// 현재 실제로 링 버퍼에 확보된 선녹화 시간(0 ~ `Int(bufferDuration)` 초).
    var currentBufferedSeconds: Int {
        lock.lock()
        defer { lock.unlock() }
        return computeBufferedSecondsLocked()
    }

    var currentBufferSeconds: Int {
        currentBufferedSeconds
    }

    /// 현재 보유한 압축 비트스트림 총 바이트 수(메모리 검증·진단용).
    var bufferedVideoByteCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return videoSamples.reduce(0) { $0 + $1.byteCount }
    }

    var bufferedVideoFrameCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return videoSamples.count
    }

    var currentOrientation: CGImagePropertyOrientation {
        lock.lock()
        defer { lock.unlock() }
        return activeOrientation
    }

    init(duration: TimeInterval = 0, codec: AVVideoCodecType = .hevc, frameRate: Int = 30) {
        self.bufferDuration = duration
        self.preferredCodec = codec
        self.expectedFrameRate = max(1, frameRate)
    }

    deinit {
        invalidateSessionLocked()
    }

    func updateDuration(_ duration: TimeInterval) {
        var changedSeconds: Int?
        lock.lock()
        bufferDuration = max(0, duration)
        if bufferDuration <= 0 {
            videoSamples.removeAll()
            audioBuffers.removeAll()
            invalidateSessionLocked()
        } else {
            trimToWindowLocked()
            trimAudioToWindowLocked()
        }
        let nowSeconds = computeBufferedSecondsLocked()
        if nowSeconds != lastNotifiedSeconds {
            lastNotifiedSeconds = nowSeconds
            changedSeconds = nowSeconds
        }
        lock.unlock()

        if let changedSeconds {
            onBufferedSecondsChanged?(changedSeconds)
        }
    }

    func updateConfiguration(codec: AVVideoCodecType, frameRate: Int) {
        var changedSeconds: Int?
        lock.lock()
        let normalizedFPS = max(1, frameRate)
        let codecChanged = (preferredCodec != codec)
        preferredCodec = codec
        expectedFrameRate = normalizedFPS
        if codecChanged {
            videoSamples.removeAll()
            audioBuffers.removeAll()
            invalidateSessionLocked()
            if lastNotifiedSeconds != 0 {
                lastNotifiedSeconds = 0
                changedSeconds = 0
            }
        } else if let session = compressionSession {
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: normalizedFPS as CFNumber)
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: normalizedFPS as CFNumber)
        }
        lock.unlock()

        if let changedSeconds {
            onBufferedSecondsChanged?(changedSeconds)
        }
    }

    /// 녹화 전 선녹화 상태에서 기기 방향이 바뀌면 새 해상도로 압축 세션을 즉시 재설정한다.
    func updateOrientationIfIdle(_ orientation: CGImagePropertyOrientation) {
        var changedSeconds: Int?
        lock.lock()
        if activeOrientation != orientation {
            activeOrientation = orientation
            videoSamples.removeAll()
            audioBuffers.removeAll()
            invalidateSessionLocked()
            if lastNotifiedSeconds != 0 {
                lastNotifiedSeconds = 0
                changedSeconds = 0
            }
        }
        lock.unlock()

        if let changedSeconds {
            onBufferedSecondsChanged?(changedSeconds)
        }
    }

    func appendVideo(
        time: CMTime,
        renderedBuffer: CVPixelBuffer,
        orientation: CGImagePropertyOrientation = .up
    ) {
        var changedSeconds: Int?
        lock.lock()
        guard bufferDuration > 0, time.isValid, time.isNumeric else {
            lock.unlock()
            return
        }

        let width = Int32(CVPixelBufferGetWidth(renderedBuffer))
        let height = Int32(CVPixelBufferGetHeight(renderedBuffer))

        if orientation != activeOrientation
            || compressionSession == nil
            || width != sessionWidth
            || height != sessionHeight
            || preferredCodec != sessionCodec {
            activeOrientation = orientation
            videoSamples.removeAll()
            audioBuffers.removeAll()
            invalidateSessionLocked()
            guard createCompressionSessionLocked(width: width, height: height, codec: preferredCodec) else {
                lock.unlock()
                return
            }
        }

        _ = encodeFrameLocked(
            pixelBuffer: renderedBuffer,
            presentationTime: time,
            target: .ringBuffer,
            completeImmediately: true
        )

        let nowSeconds = computeBufferedSecondsLocked()
        if nowSeconds != lastNotifiedSeconds {
            lastNotifiedSeconds = nowSeconds
            changedSeconds = nowSeconds
        }
        lock.unlock()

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
        lock.lock()
        defer { lock.unlock() }
        guard time.isValid, time.isNumeric else { return nil }

        let width = Int32(CVPixelBufferGetWidth(renderedBuffer))
        let height = Int32(CVPixelBufferGetHeight(renderedBuffer))

        if compressionSession == nil
            || width != sessionWidth
            || height != sessionHeight
            || orientation != activeOrientation {
            activeOrientation = orientation
            invalidateSessionLocked()
            guard createCompressionSessionLocked(width: width, height: height, codec: preferredCodec) else {
                return nil
            }
        }

        pendingLiveEncodedSample = nil
        _ = encodeFrameLocked(
            pixelBuffer: renderedBuffer,
            presentationTime: time,
            target: .liveDirect,
            completeImmediately: true
        )
        let encoded = pendingLiveEncodedSample
        pendingLiveEncodedSample = nil
        return encoded
    }

    func appendAudio(sampleBuffer: CMSampleBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard bufferDuration > 0 else { return }
        audioBuffers.append(sampleBuffer)
        trimAudioToWindowLocked()
    }

    func flush() -> FlushedSegment {
        var changedSeconds: Int?
        lock.lock()
        if let session = compressionSession {
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        }
        trimLeadingNonKeyframesLocked()
        trimAudioToWindowLocked()

        let video = videoSamples.map(\.sampleBuffer)
        let audio = audioBuffers
        let formatDesc = video.first.flatMap { CMSampleBufferGetFormatDescription($0) }
        let orientation = activeOrientation
        let dims = CMVideoDimensions(width: sessionWidth, height: sessionHeight)

        videoSamples.removeAll()
        audioBuffers.removeAll()
        if lastNotifiedSeconds != 0 {
            lastNotifiedSeconds = 0
            changedSeconds = 0
        }
        let videoCount = video.count
        let audioCount = audio.count
        lock.unlock()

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
        lock.lock()
        videoSamples.removeAll()
        audioBuffers.removeAll()
        if invalidateEncoder {
            invalidateSessionLocked()
        }
        if lastNotifiedSeconds != 0 {
            lastNotifiedSeconds = 0
            changedSeconds = 0
        }
        lock.unlock()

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

    // MARK: - Private (Lock Held)

    private func createCompressionSessionLocked(
        width: Int32,
        height: Int32,
        codec: AVVideoCodecType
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

        let fps = max(1, expectedFrameRate)
        let pixelCount = Int(width) * Int(height)
        let bitsPerPixel = fps > 30 ? 5 : 4
        let targetBitrate = min(max(pixelCount * bitsPerPixel, 2_000_000), 28_000_000)

        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: fps as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: fps as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: 1.0 as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: targetBitrate as CFNumber)
        VTCompressionSessionPrepareToEncodeFrames(session)

        compressionSession = session
        sessionWidth = width
        sessionHeight = height
        sessionCodec = resolvedCodec
        lastKeyframePTS = .invalid
        return true
    }

    private func encodeFrameLocked(
        pixelBuffer: CVPixelBuffer,
        presentationTime: CMTime,
        target: EncodeTarget,
        completeImmediately: Bool
    ) -> Bool {
        guard let session = compressionSession else { return false }

        let shouldForceKeyframe: Bool = {
            if !lastKeyframePTS.isValid || (target == .ringBuffer && videoSamples.isEmpty) {
                return true
            }
            let elapsed = CMTimeGetSeconds(presentationTime) - CMTimeGetSeconds(lastKeyframePTS)
            return elapsed >= 0.98 || elapsed < 0
        }()

        var frameProperties: CFDictionary?
        if shouldForceKeyframe {
            frameProperties = [kVTEncodeFrameOptionKey_ForceKeyFrame as String: true] as CFDictionary
            lastKeyframePTS = presentationTime
        }

        let frameDuration = CMTime(value: 1, timescale: CMTimeScale(max(1, expectedFrameRate)))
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

    private func handleCompressedSample(_ sampleBuffer: CMSampleBuffer, target: EncodeTarget) {
        lock.lock()
        defer { lock.unlock() }
        guard CMSampleBufferDataIsReady(sampleBuffer) else { return }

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
            trimToWindowLocked()
        }
    }

    private func trimLeadingNonKeyframesLocked() {
        if let firstKeyframeIndex = videoSamples.firstIndex(where: \.isKeyframe) {
            if firstKeyframeIndex > 0 {
                videoSamples.removeFirst(firstKeyframeIndex)
            }
        } else {
            videoSamples.removeAll()
        }
    }

    private func trimToWindowLocked() {
        trimLeadingNonKeyframesLocked()
        guard let newest = videoSamples.last else { return }
        let newestSeconds = CMTimeGetSeconds(newest.presentationTime)

        // 다음 키프레임 이후의 구간만으로도 목표 bufferDuration 이상을 확보할 수 있을 때만
        // 이전 GOP 전체를 잘라내어 항상 IDR 키프레임 경계에서 시작하게 유지한다.
        while let nextKeyframeIndex = videoSamples.dropFirst().firstIndex(where: \.isKeyframe) {
            let nextKeyframeSeconds = CMTimeGetSeconds(videoSamples[nextKeyframeIndex].presentationTime)
            if newestSeconds - nextKeyframeSeconds >= bufferDuration {
                videoSamples.removeFirst(nextKeyframeIndex)
            } else {
                break
            }
        }
    }

    private func trimAudioToWindowLocked() {
        guard let videoStart = videoSamples.first else {
            // 첫 비디오 키프레임 전이라도 최근 bufferDuration 이내 오디오만 제한적으로 유지한다.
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

    private func computeBufferedSecondsLocked() -> Int {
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

    private func invalidateSessionLocked() {
        if let session = compressionSession {
            VTCompressionSessionInvalidate(session)
            compressionSession = nil
        }
        sessionWidth = 0
        sessionHeight = 0
        lastKeyframePTS = .invalid
        pendingLiveEncodedSample = nil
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
