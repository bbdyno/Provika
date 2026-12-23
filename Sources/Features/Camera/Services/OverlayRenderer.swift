//
//  OverlayRenderer.swift
//  Provika
//
//  Created by bbdyno on 4/16/26.
//

import CoreImage
import CoreLocation
import ImageIO
import Metal
import UIKit

struct OverlayVisibility: Equatable, Sendable {
    var showTimestamp: Bool = true
    var showLocation: Bool = true
    var showDeviceInfo: Bool = true

    var isAnyEnabled: Bool {
        showTimestamp || showLocation || showDeviceInfo
    }
}

final class OverlayRenderer {
    private let ciContext: CIContext

    struct DeviceInfo: Equatable {
        let model: String
        let appVersion: String
    }

    // 매 프레임 텍스트 재렌더링을 피하기 위한 캐시
    private var timestampCache: TextCache?
    private var locationCache: TextCache?
    private var footerCache: TextCache?
    private var layoutCache: LayoutCache?

    // 출력 CVPixelBuffer 재사용을 위한 풀
    private var pixelBufferPool: CVPixelBufferPool?
    private var pixelBufferPoolKey: PoolKey?

    private static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        // 초 단위 캐시와 맞추기 위해 밀리초는 생략 (성능 최적화)
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter
    }()

    init() {
        if let device = MTLCreateSystemDefaultDevice() {
            ciContext = CIContext(mtlDevice: device, options: [.cacheIntermediates: false])
        } else {
            ciContext = CIContext(options: [.useSoftwareRenderer: false])
        }
    }

    // orientation: 입력은 항상 포트레이트 프레임이므로, 이 값에 따라 CIImage를 회전시키고
    // 오버레이는 회전 후 좌표계에 맞춰 배치된다. (`.up`=포트레이트 그대로, `.left`/`.right`=가로)
    func render(
        pixelBuffer: CVPixelBuffer,
        location: CLLocation?,
        deviceInfo: DeviceInfo,
        timestamp: Date = Date(),
        orientation: CGImagePropertyOrientation = .up,
        visibility: OverlayVisibility = OverlayVisibility()
    ) -> CVPixelBuffer? {
        let inputWidth = CGFloat(CVPixelBufferGetWidth(pixelBuffer))
        let inputHeight = CGFloat(CVPixelBufferGetHeight(pixelBuffer))
        let format = CVPixelBufferGetPixelFormatType(pixelBuffer)

        let swapWH = (orientation == .left || orientation == .right
            || orientation == .leftMirrored || orientation == .rightMirrored)
        let width = swapWH ? inputHeight : inputWidth
        let height = swapWH ? inputWidth : inputHeight

        // 회전 적용 — .up일 땐 no-op이므로 건너뛴다. 그 외엔 .oriented로 extent·좌표계 재정렬.
        let rawImage = CIImage(cvPixelBuffer: pixelBuffer)
        let baseImage = orientation == .up ? rawImage : rawImage.oriented(orientation)
        let composited = compositeOverlay(
            over: baseImage,
            width: width,
            height: height,
            location: location,
            deviceInfo: deviceInfo,
            timestamp: timestamp,
            visibility: visibility
        )

        guard let output = makePixelBuffer(width: Int(width), height: Int(height), format: format) else {
            return nil
        }
        // 명시적 bounds·colorspace 지정
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        ciContext.render(
            composited,
            to: output,
            bounds: bounds,
            colorSpace: CGColorSpaceCreateDeviceRGB()
        )
        return output
    }

    /// 오버레이 토글이 하나라도 켜져 있을 때 정지 사진 JPEG에도 동일한 관측 오버레이를 합성한다.
    func renderPhotoJPEG(
        fileData: Data,
        location: CLLocation?,
        deviceInfo: DeviceInfo,
        timestamp: Date = Date(),
        visibility: OverlayVisibility
    ) -> (data: Data, width: Int, height: Int)? {
        guard visibility.isAnyEnabled else { return nil }
        guard let rawImage = CIImage(data: fileData, options: [.applyOrientationProperty: true]) else {
            return nil
        }
        let extent = rawImage.extent.integral
        guard extent.width > 0, extent.height > 0 else { return nil }

        let normalized = rawImage.transformed(
            by: CGAffineTransform(translationX: -extent.origin.x, y: -extent.origin.y)
        )
        let composited = compositeOverlay(
            over: normalized,
            width: extent.width,
            height: extent.height,
            location: location,
            deviceInfo: deviceInfo,
            timestamp: timestamp,
            visibility: visibility
        )
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let options: [CIImageRepresentationOption: Any] = [
            kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.92
        ]
        guard let jpegData = ciContext.jpegRepresentation(
            of: composited,
            colorSpace: colorSpace,
            options: options
        ) else {
            return nil
        }
        return (jpegData, Int(extent.width), Int(extent.height))
    }

    // 방향 전환·해상도 변경 시 캐시 무효화 (외부에서 호출 가능)
    func invalidateCaches() {
        timestampCache = nil
        locationCache = nil
        footerCache = nil
        layoutCache = nil
        pixelBufferPool = nil
        pixelBufferPoolKey = nil
    }

    // MARK: - Overlay Composition

    private func compositeOverlay(
        over baseImage: CIImage,
        width: CGFloat,
        height: CGFloat,
        location: CLLocation?,
        deviceInfo: DeviceInfo,
        timestamp: Date,
        visibility: OverlayVisibility
    ) -> CIImage {
        guard visibility.isAnyEnabled else { return baseImage }

        let layout = cachedLayout(width: width, height: height)
        let maxWidth = layout.isPortrait
            ? width - (layout.margin * 2)
            : width * 0.5
        let footerMaxWidth = layout.isPortrait ? maxWidth : width * 0.36

        let timestampEntry: TextCache? = visibility.showTimestamp ? textEntry(
            cache: &timestampCache,
            text: Self.timestampFormatter.string(from: timestamp),
            preferredSize: layout.fontSize,
            maximumWidth: maxWidth
        ) : nil

        let locationEntry: TextCache? = visibility.showLocation ? textEntry(
            cache: &locationCache,
            text: locationString(location),
            preferredSize: layout.fontSize,
            maximumWidth: maxWidth
        ) : nil

        let footerEntry: TextCache? = visibility.showDeviceInfo ? textEntry(
            cache: &footerCache,
            text: "Provika v\(deviceInfo.appVersion) · \(deviceInfo.model)",
            preferredSize: layout.footerFontSize,
            maximumWidth: footerMaxWidth
        ) : nil

        var composited = baseImage

        if layout.isPortrait {
            var currentY = layout.margin
            for entry in [footerEntry, locationEntry, timestampEntry].compactMap({ $0 }) {
                composited = entry.image
                    .transformed(by: CGAffineTransform(translationX: layout.margin, y: currentY))
                    .composited(over: composited)
                currentY += entry.size.height + layout.lineSpacing
            }
        } else {
            var leftY = layout.margin
            for entry in [locationEntry, timestampEntry].compactMap({ $0 }) {
                composited = entry.image
                    .transformed(by: CGAffineTransform(translationX: layout.margin, y: leftY))
                    .composited(over: composited)
                leftY += entry.size.height + layout.lineSpacing
            }
            if let footerEntry {
                let footerX = width - footerEntry.size.width - layout.margin
                composited = footerEntry.image
                    .transformed(by: CGAffineTransform(translationX: footerX, y: layout.margin))
                    .composited(over: composited)
            }
        }

        return composited
    }

    // MARK: - Cache helpers

    private func cachedLayout(width: CGFloat, height: CGFloat) -> OverlayLayout {
        if let cache = layoutCache, cache.width == width, cache.height == height {
            return cache.layout
        }
        let layout = OverlayLayout(width: width, height: height)
        layoutCache = LayoutCache(width: width, height: height, layout: layout)
        return layout
    }

    private func textEntry(
        cache: inout TextCache?,
        text: String,
        preferredSize: CGFloat,
        maximumWidth: CGFloat
    ) -> TextCache {
        if let entry = cache,
           entry.text == text,
           entry.preferredSize == preferredSize,
           entry.maximumWidth == maximumWidth {
            return entry
        }
        let fontSize = fittedFontSize(text, preferredSize: preferredSize, maximumWidth: maximumWidth)
        let (image, size) = renderText(text, fontSize: fontSize)
        let entry = TextCache(
            text: text,
            preferredSize: preferredSize,
            maximumWidth: maximumWidth,
            image: image,
            size: size
        )
        cache = entry
        return entry
    }

    private func locationString(_ location: CLLocation?) -> String {
        guard let loc = location else { return "GPS: --" }
        let lat = String(format: "%.4f", loc.coordinate.latitude)
        let lng = String(format: "%.4f", loc.coordinate.longitude)
        return "GPS: \(lat), \(lng)"
    }

    private func renderText(_ text: String, fontSize: CGFloat) -> (CIImage, CGSize) {
        let font = UIFont(name: "Menlo-Bold", size: fontSize)
            ?? UIFont.monospacedSystemFont(ofSize: fontSize, weight: .bold)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: UIColor.white,
            .strokeColor: UIColor.black,
            .strokeWidth: -2.0
        ]
        let attributedString = NSAttributedString(string: text, attributes: attributes)
        let size = attributedString.size()

        let format = UIGraphicsImageRendererFormat.default()
        format.opaque = false
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let uiImage = renderer.image { _ in
            attributedString.draw(at: .zero)
        }

        guard let cgImage = uiImage.cgImage else {
            return (CIImage.empty(), .zero)
        }
        return (CIImage(cgImage: cgImage), size)
    }

    private func fittedFontSize(
        _ text: String,
        preferredSize: CGFloat,
        maximumWidth: CGFloat
    ) -> CGFloat {
        let minimumScale: CGFloat = 0.76
        let minimumSize = preferredSize * minimumScale
        var size = preferredSize

        while size > minimumSize && measureTextWidth(text, fontSize: size) > maximumWidth {
            size -= 1
        }
        return max(size, minimumSize)
    }

    private func measureTextWidth(_ text: String, fontSize: CGFloat) -> CGFloat {
        let font = UIFont(name: "Menlo-Bold", size: fontSize)
            ?? UIFont.monospacedSystemFont(ofSize: fontSize, weight: .bold)
        return (text as NSString).size(withAttributes: [.font: font]).width
    }

    private func makePixelBuffer(width: Int, height: Int, format: OSType) -> CVPixelBuffer? {
        let key = PoolKey(width: width, height: height, format: format)
        if pixelBufferPoolKey != key {
            let bufferAttributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: format,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:]
            ]
            let poolAttributes: [String: Any] = [
                kCVPixelBufferPoolMinimumBufferCountKey as String: 3
            ]
            var pool: CVPixelBufferPool?
            CVPixelBufferPoolCreate(
                kCFAllocatorDefault,
                poolAttributes as CFDictionary,
                bufferAttributes as CFDictionary,
                &pool
            )
            pixelBufferPool = pool
            pixelBufferPoolKey = key
        }

        guard let pool = pixelBufferPool else { return nil }
        var output: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &output)
        guard status == kCVReturnSuccess else { return nil }
        return output
    }
}

private struct TextCache {
    let text: String
    let preferredSize: CGFloat
    let maximumWidth: CGFloat
    let image: CIImage
    let size: CGSize
}

private struct LayoutCache {
    let width: CGFloat
    let height: CGFloat
    let layout: OverlayLayout
}

private struct PoolKey: Equatable {
    let width: Int
    let height: Int
    let format: OSType
}

private struct OverlayLayout {
    let isPortrait: Bool
    let margin: CGFloat
    let fontSize: CGFloat
    let footerFontSize: CGFloat
    let lineSpacing: CGFloat

    init(width: CGFloat, height: CGFloat) {
        let shortSide = min(width, height)
        self.isPortrait = height >= width
        self.margin = max(16, shortSide * 0.022)
        self.fontSize = shortSide * (isPortrait ? 0.028 : 0.030)
        self.footerFontSize = fontSize * 0.82
        self.lineSpacing = fontSize * 0.5
    }
}
