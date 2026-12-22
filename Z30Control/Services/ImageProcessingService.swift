import Foundation
import UIKit
import CoreImage

public enum ImageProcessingService {
    private static let context = CIContext(options: [.useSoftwareRenderer: false])

    public static func decodeImage(data: Data, filename: String, maxDimension: CGFloat = 4096) -> UIImage? {
        let ext = (filename as NSString).pathExtension.lowercased()
        if ext == "nef" || ext == "dng" {
            if #available(iOS 15.0, *) {
                if let raw = CIRAWFilter(imageData: data, options: nil),
                   let output = raw.outputImage,
                   let cg = context.createCGImage(output, from: output.extent) {
                    return downscale(UIImage(cgImage: cg), maxDimension: maxDimension)
                }
            }
            // iOS 14 没有 CIRAWFilter：退回系统图片解码（可能只有 NEF 内嵌预览）
            if let image = UIImage(data: data) {
                return downscale(image, maxDimension: maxDimension)
            }
            return nil
        }
        guard let image = UIImage(data: data) else { return nil }
        return downscale(image, maxDimension: maxDimension)
    }

    public static func downscale(_ image: UIImage, maxDimension: CGFloat) -> UIImage {
        let size = image.size
        let longest = max(size.width, size.height)
        guard longest > maxDimension, longest > 0 else { return image }
        let scale = maxDimension / longest
        let newSize = CGSize(width: floor(size.width * scale), height: floor(size.height * scale))
        let renderer = UIGraphicsImageRenderer(size: newSize)
        return renderer.image { _ in image.draw(in: CGRect(origin: .zero, size: newSize)) }
    }

    public struct Adjustments {
        public var exposure: Double = 0
        public var contrast: Double = 1
        public var highlights: Double = 1
        public var shadows: Double = 0
        public var saturation: Double = 1
        public var temperature: Double = 0
        public var tint: Double = 0
        public var sharpness: Double = 0
        public var vignette: Double = 0
        public var rotationQuarterTurns: Int = 0
        public var cropAspect: Double? = nil
        public init() {}
    }

    public static func render(_ image: UIImage, adjustments a: Adjustments) -> UIImage? {
        guard var ci = CIImage(image: image) else { return nil }
        ci = ci.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: a.exposure])
        ci = ci.applyingFilter("CIColorControls", parameters: [
            kCIInputContrastKey: a.contrast,
            kCIInputSaturationKey: a.saturation
        ])
        ci = ci.applyingFilter("CIHighlightShadowAdjust", parameters: [
            "inputHighlightAmount": a.highlights,
            "inputShadowAmount": a.shadows
        ])
        if a.temperature != 0 || a.tint != 0 {
            ci = ci.applyingFilter("CITemperatureAndTint", parameters: [
                "inputNeutral": CIVector(x: 6500 + CGFloat(a.temperature * 2500), y: CGFloat(a.tint * 80)),
                "inputTargetNeutral": CIVector(x: 6500, y: 0)
            ])
        }
        if a.sharpness > 0 {
            ci = ci.applyingFilter("CISharpenLuminance", parameters: [kCIInputSharpnessKey: a.sharpness])
        }
        if a.vignette > 0 {
            ci = ci.applyingFilter("CIVignette", parameters: [
                kCIInputIntensityKey: a.vignette,
                kCIInputRadiusKey: max(ci.extent.width, ci.extent.height) * 0.75
            ])
        }
        if let aspect = a.cropAspect, aspect > 0 {
            let e = ci.extent
            let current = Double(e.width / e.height)
            var rect = e
            if current > aspect {
                let w = e.height * CGFloat(aspect)
                rect = CGRect(x: e.minX + (e.width - w) / 2, y: e.minY, width: w, height: e.height)
            } else {
                let h = e.width / CGFloat(aspect)
                rect = CGRect(x: e.minX, y: e.minY + (e.height - h) / 2, width: e.width, height: h)
            }
            ci = ci.cropped(to: rect)
        }
        let turns = ((a.rotationQuarterTurns % 4) + 4) % 4
        if turns != 0 {
            ci = ci.oriented(forExifOrientation: [1, 6, 3, 8][turns])
        }
        guard let cg = context.createCGImage(ci, from: ci.extent) else { return nil }
        return UIImage(cgImage: cg)
    }

    public enum SynthesisMode: String {
        case average = "多帧降噪/长曝光"
        case hdr = "HDR"
    }

    public static func synthesize(images: [UIImage], mode: SynthesisMode) -> UIImage? {
        guard images.count >= 2 else { return nil }
        let baseSize = images[0].size
        let target = downscale(images[0], maxDimension: 4096).size
        let renderer = UIGraphicsImageRenderer(size: target)
        return renderer.image { ctx in
            ctx.cgContext.setFillColor(UIColor.black.cgColor)
            ctx.cgContext.fill(CGRect(origin: .zero, size: target))
            for (index, image) in images.enumerated() {
                let alpha: CGFloat
                switch mode {
                case .average:
                    alpha = 1.0 / CGFloat(index + 1)
                case .hdr:
                    // Simple exposure fusion: later frames contribute less,
                    // preserving highlights from darker frames and lifting shadows.
                    alpha = index == 0 ? 1.0 : max(0.18, 0.55 / CGFloat(index))
                }
                image.draw(in: CGRect(origin: .zero, size: target), blendMode: .normal, alpha: alpha)
            }
            _ = baseSize
        }
    }
}
