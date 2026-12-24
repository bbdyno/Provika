import CoreMotion
import CoreVideo
import Foundation
import os

/// 발열 쓰로틀링(`ProcessInfo.thermalState`), 비차단 `visionQueue` 프레임 샘플링(4Hz -> 1Hz -> 일시중지),
/// 온디바이스 번호판 후보 축적, 그리고 충격(`CMMotionManager`)·투기/급접근 영상 모션 자동 녹화 트리거를 담당한다.
final class AutoSentinelService {
    enum TriggerReason: String, Equatable, Sendable {
        case impact
        case motion
    }

    struct ThermalScanPolicy: Equatable, Sendable {
        let scanIntervalSeconds: TimeInterval
        let isPaused: Bool
        let isThrottled: Bool

        static func evaluate(_ state: ProcessInfo.ThermalState) -> ThermalScanPolicy {
            switch state {
            case .nominal, .fair:
                return ThermalScanPolicy(scanIntervalSeconds: 0.25, isPaused: false, isThrottled: false)
            case .serious:
                return ThermalScanPolicy(scanIntervalSeconds: 1.0, isPaused: false, isThrottled: true)
            case .critical:
                return ThermalScanPolicy(scanIntervalSeconds: .infinity, isPaused: true, isThrottled: true)
            @unknown default:
                return ThermalScanPolicy(scanIntervalSeconds: 1.0, isPaused: false, isThrottled: true)
            }
        }
    }

    struct ImpactEvaluator: Sendable {
        static let cooldownSeconds: TimeInterval = 20.0
        private(set) var lastTriggerTimestamp: TimeInterval?

        mutating func evaluate(
            userAccelerationX x: Double,
            y: Double,
            z: Double,
            sensitivity: SettingsViewModel.ImpactSensitivity,
            timestamp: TimeInterval
        ) -> Bool {
            let magnitudeG = (x * x + y * y + z * z).squareRoot()
            guard magnitudeG >= sensitivity.accelerationThresholdG else { return false }
            if let last = lastTriggerTimestamp, timestamp - last < Self.cooldownSeconds {
                return false
            }
            lastTriggerTimestamp = timestamp
            return true
        }

        mutating func reset() {
            lastTriggerTimestamp = nil
        }
    }

    /// 32x18 저해상도 휘도 그리드 차분을 이용해 중앙 차량 급접근(팽창) 또는 측면 창문 투기 모션을 20초 쿨다운으로 감지한다.
    struct VisualMotionEvaluator: Sendable {
        static let gridWidth = 32
        static let gridHeight = 18
        static let cooldownSeconds: TimeInterval = 20.0

        private var previousGrid: [Double]?
        private(set) var lastTriggerTimestamp: TimeInterval?

        mutating func reset() {
            previousGrid = nil
            lastTriggerTimestamp = nil
        }

        mutating func evaluate(lumaGrid: [Double], timestamp: TimeInterval) -> Bool {
            guard lumaGrid.count == Self.gridWidth * Self.gridHeight else { return false }
            defer { previousGrid = lumaGrid }
            guard let previous = previousGrid else { return false }

            if let last = lastTriggerTimestamp, timestamp - last < Self.cooldownSeconds {
                return false
            }

            var centerDeltaSum = 0.0
            var centerCount = 0
            var outerDeltaSum = 0.0
            var outerCount = 0
            var leftLateralSum = 0.0
            var leftLateralCount = 0
            var rightLateralSum = 0.0
            var rightLateralCount = 0
            var allDeltas: [Double] = []
            allDeltas.reserveCapacity(lumaGrid.count)

            for y in 0..<Self.gridHeight {
                for x in 0..<Self.gridWidth {
                    let idx = y * Self.gridWidth + x
                    let delta = abs(lumaGrid[idx] - previous[idx])
                    allDeltas.append(delta)

                    let inCenter = (10..<22).contains(x) && (5..<13).contains(y)
                    if inCenter {
                        centerDeltaSum += delta
                        centerCount += 1
                    } else {
                        outerDeltaSum += delta
                        outerCount += 1
                    }

                    if (0..<8).contains(x) && (5..<14).contains(y) {
                        leftLateralSum += delta
                        leftLateralCount += 1
                    } else if (24..<32).contains(x) && (5..<14).contains(y) {
                        rightLateralSum += delta
                        rightLateralCount += 1
                    }
                }
            }

            let centerMean = centerDeltaSum / Double(max(1, centerCount))
            let outerMean = outerDeltaSum / Double(max(1, outerCount))
            let leftMean = leftLateralSum / Double(max(1, leftLateralCount))
            let rightMean = rightLateralSum / Double(max(1, rightLateralCount))
            let lateralPeak = max(leftMean, rightMean)

            let sortedDeltas = allDeltas.sorted()
            let medianDelta = sortedDeltas[sortedDeltas.count / 2]

            // 1) 중앙 ROI 급팽창/급접근 이벤트
            let centralSuddenExpansion = centerMean >= 0.23 && centerMean >= max(outerMean * 2.3, 0.12)
            // 2) 배경은 안정적인데 측면 창문 영역에서만 국소 투기/낙하물 급변 발생
            let lateralObjectEjection = lateralPeak >= 0.25 && medianDelta < 0.07

            if centralSuddenExpansion || lateralObjectEjection {
                lastTriggerTimestamp = timestamp
                return true
            }
            return false
        }

        static func extractLumaGrid(from pixelBuffer: CVPixelBuffer) -> [Double]? {
            CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

            guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA,
                  let base = CVPixelBufferGetBaseAddress(pixelBuffer) else {
                return nil
            }
            let width = CVPixelBufferGetWidth(pixelBuffer)
            let height = CVPixelBufferGetHeight(pixelBuffer)
            let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
            guard width >= gridWidth, height >= gridHeight else { return nil }

            let ptr = base.assumingMemoryBound(to: UInt8.self)
            var grid = [Double](repeating: 0, count: gridWidth * gridHeight)

            for gy in 0..<gridHeight {
                let py = min(height - 1, (gy * height + height / 2) / gridHeight)
                let rowOffset = py * bytesPerRow
                for gx in 0..<gridWidth {
                    let px = min(width - 1, (gx * width + width / 2) / gridWidth)
                    let offset = rowOffset + px * 4
                    let b = Double(ptr[offset])
                    let g = Double(ptr[offset + 1])
                    let r = Double(ptr[offset + 2])
                    grid[gy * gridWidth + gx] = (0.299 * r + 0.587 * g + 0.114 * b) / 255.0
                }
            }
            return grid
        }
    }

    var onPlateCandidateDetected: (@MainActor (EvidenceAssistMetadata.PlateCandidate) -> Void)?
    var onAutoRecordingTriggered: (@MainActor (TriggerReason) -> Void)?
    var onThermalThrottleChanged: (@MainActor (Bool) -> Void)?

    private let visionQueue = DispatchQueue(label: "com.bbdyno.app.provika.vision", qos: .utility)
    private let stateLock = NSLock()
    private let motionManager = CMMotionManager()
    private let motionOperationQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.bbdyno.app.provika.motion"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
        return queue
    }()
    private let logger = Logger(subsystem: "com.bbdyno.app.provika", category: "AutoSentinel")

    private var isAnalyzingFrame = false
    private var lastFrameSampleTime: TimeInterval = 0
    private var autoPlateDetectionEnabled = true
    private var autoViolationRecordingEnabled = false
    private var impactSensitivity: SettingsViewModel.ImpactSensitivity = .medium
    private var thermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState
    private var thermalObserver: NSObjectProtocol?

    private var impactEvaluator = ImpactEvaluator()
    private var visualMotionEvaluator = VisualMotionEvaluator()
    private var sessionPlateCandidates: [EvidenceAssistMetadata.PlateCandidate] = []
    private var isMonitoringSensors = false
    private var isMonitoringActiveState = false
    private var motionWarmupUntilUptime: TimeInterval = 0

    init() {
        thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.refreshThermalState(ProcessInfo.processInfo.thermalState)
        }
    }

    deinit {
        if let thermalObserver {
            NotificationCenter.default.removeObserver(thermalObserver)
        }
        motionManager.stopDeviceMotionUpdates()
    }

    func updateConfiguration(
        autoPlateDetection: Bool,
        autoViolationRecording: Bool,
        impactSensitivity: SettingsViewModel.ImpactSensitivity,
        isMonitoringActive: Bool
    ) {
        stateLock.lock()
        self.autoPlateDetectionEnabled = autoPlateDetection
        self.autoViolationRecordingEnabled = autoViolationRecording
        self.impactSensitivity = impactSensitivity
        if isMonitoringActive != self.isMonitoringActiveState {
            self.isMonitoringActiveState = isMonitoringActive
            self.visualMotionEvaluator.reset()
            self.lastFrameSampleTime = 0
            if isMonitoringActive {
                // 탭 복귀·세션 시작 직후 1.8초 동안 AE/AWB 자동 노출 수렴에 의한 모션 오탐을 방지한다.
                self.motionWarmupUntilUptime = ProcessInfo.processInfo.systemUptime + 1.8
            }
        }
        let shouldRunMotion = autoViolationRecording && isMonitoringActive
        stateLock.unlock()

        if shouldRunMotion {
            startMotionMonitoringIfNeeded()
        } else {
            stopMotionMonitoring()
        }
        refreshThermalState(ProcessInfo.processInfo.thermalState)
    }

    func beginRecordingCaptureSession() {
        stateLock.lock()
        // 선녹화 중 최근 감지된 번호판 후보(상위 3개)는 유지하되 오프셋을 0초 부근으로 승계하고 이후 라이브 후보와 병합한다.
        sessionPlateCandidates = Array(LicensePlateDetector.rankAndDeduplicate(sessionPlateCandidates, limit: 3))
        stateLock.unlock()
    }

    func drainCapturedPlateCandidates() -> (
        candidates: [EvidenceAssistMetadata.PlateCandidate],
        primaryROI: EvidenceAssistMetadata.NormalizedROI?
    ) {
        stateLock.lock()
        let ranked = LicensePlateDetector.rankAndDeduplicate(sessionPlateCandidates, limit: 5)
        sessionPlateCandidates.removeAll()
        stateLock.unlock()
        return (ranked, ranked.first?.boundingBox)
    }

    /// `writerQueue`를 1마이크로초도 블로킹하지 않도록 락으로 즉시 게이팅한 뒤 `visionQueue`로만 넘긴다.
    func sampleFrameNonBlocking(
        _ pixelBuffer: CVPixelBuffer,
        presentationTimestamp: TimeInterval,
        recordingOffsetSeconds: Double?,
        isRecording: Bool
    ) {
        stateLock.lock()
        let plateOn = autoPlateDetectionEnabled
        let sentinelOn = autoViolationRecordingEnabled
        let currentThermal = thermalState
        let policy = ThermalScanPolicy.evaluate(currentThermal)

        guard (plateOn || sentinelOn),
              !policy.isPaused,
              !isAnalyzingFrame,
              presentationTimestamp.isFinite,
              (lastFrameSampleTime == 0 || presentationTimestamp - lastFrameSampleTime >= policy.scanIntervalSeconds) else {
            stateLock.unlock()
            return
        }
        isAnalyzingFrame = true
        lastFrameSampleTime = presentationTimestamp
        stateLock.unlock()

        visionQueue.async { [weak self] in
            guard let self else { return }
            defer {
                self.stateLock.lock()
                self.isAnalyzingFrame = false
                self.stateLock.unlock()
            }

            if sentinelOn && !isRecording,
               ProcessInfo.processInfo.systemUptime >= self.motionWarmupUntilUptime,
               let grid = VisualMotionEvaluator.extractLumaGrid(from: pixelBuffer) {
                var triggeredMotion = false
                self.stateLock.lock()
                triggeredMotion = self.visualMotionEvaluator.evaluate(lumaGrid: grid, timestamp: presentationTimestamp)
                self.stateLock.unlock()

                if triggeredMotion {
                    let callback = self.onAutoRecordingTriggered
                    Task { @MainActor in
                        callback?(.motion)
                    }
                }
            }

            if plateOn {
                let accurate = (currentThermal == .nominal)
                let candidates = LicensePlateDetector.recognizePlates(
                    in: pixelBuffer,
                    accurate: accurate,
                    observedOffsetSeconds: recordingOffsetSeconds
                )
                if !candidates.isEmpty {
                    self.stateLock.lock()
                    self.sessionPlateCandidates.append(contentsOf: candidates)
                    self.sessionPlateCandidates = LicensePlateDetector.rankAndDeduplicate(self.sessionPlateCandidates, limit: 8)
                    let top = candidates.max {
                        LicensePlateDetector.compositeScore(of: $0) < LicensePlateDetector.compositeScore(of: $1)
                    }
                    self.stateLock.unlock()

                    if let top {
                        let callback = self.onPlateCandidateDetected
                        Task { @MainActor in
                            callback?(top)
                        }
                    }
                }
            }
        }
    }

    func refreshThermalState(_ newState: ProcessInfo.ThermalState) {
        stateLock.lock()
        thermalState = newState
        let throttled = ThermalScanPolicy.evaluate(newState).isThrottled && (autoPlateDetectionEnabled || autoViolationRecordingEnabled)
        stateLock.unlock()

        let callback = onThermalThrottleChanged
        Task { @MainActor in
            callback?(throttled)
        }
    }

    // MARK: - Motion Sensor

    private func startMotionMonitoringIfNeeded() {
        guard !isMonitoringSensors, motionManager.isDeviceMotionAvailable else { return }
        isMonitoringSensors = true
        motionManager.deviceMotionUpdateInterval = 1.0 / 30.0
        motionManager.startDeviceMotionUpdates(to: motionOperationQueue) { [weak self] motion, _ in
            guard let self, let accel = motion?.userAcceleration else { return }
            let now = ProcessInfo.processInfo.systemUptime
            var didTrigger = false
            self.stateLock.lock()
            if self.autoViolationRecordingEnabled {
                didTrigger = self.impactEvaluator.evaluate(
                    userAccelerationX: accel.x,
                    y: accel.y,
                    z: accel.z,
                    sensitivity: self.impactSensitivity,
                    timestamp: now
                )
            }
            self.stateLock.unlock()

            if didTrigger {
                self.logger.info("충격 감지 자동 녹화 트리거")
                let callback = self.onAutoRecordingTriggered
                Task { @MainActor in
                    callback?(.impact)
                }
            }
        }
    }

    private func stopMotionMonitoring() {
        guard isMonitoringSensors else { return }
        isMonitoringSensors = false
        motionManager.stopDeviceMotionUpdates()
    }
}
