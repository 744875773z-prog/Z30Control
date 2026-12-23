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

    // v1.0.54：旧 9 滑杆编辑管线已撤，调色走 ColorGradeEngine。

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
