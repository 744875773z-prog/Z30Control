//
//  ColorGradeEngine.swift
//  Z30Control
//
//  v1.0.54：调色标签引擎。配方即数据（Codable，非破坏性），预览降采样、
//  导出原尺寸走同一条 CoreImage 管线，所见即所得。
//
//  逐点调整（白平衡/曝光/光影/对比/色阶/曲线/HSL/自然饱和/分离色调/
//  黑白混色/渐变映射/去雾的逐点部分）全部烘进一个 33^3 color cube
//  一次套用，中间浮点计算；空间调整（清晰度/降噪/锐化/暗角/颗粒）
//  在 cube 之后，锐化最后。
//
//  算法思路借鉴 PhotoCraft（github.com/storytold/photocraft，
//  MIT OR Apache-2.0，Swift 重写，未搬 Rust 代码）：
//  - 色阶/曲线先烘 1D LUT 再逐像素查表（每通道记录 + 主记录顺序）；
//  - HSL 色相范围梯形羽化烘进 cube，饱和度除法式缩放；
//  - 色彩平衡/分离色调三档折叠成每通道偏移曲线再套，避免依次套打架；
//  - 清晰度多尺度（细+中两尺度高斯差分）；
//  - 颗粒按文档坐标锚定，预览/导出位置一致；
//  - 套 LUT 导出加 Bayer 有序抖动防色带。
//

import Foundation
import UIKit
import CoreImage
import ImageIO
import UniformTypeIdentifiers

// MARK: - 配方

public struct CurvePoint: Codable, Equatable {
    public var x: Double
    public var y: Double
    public init(x: Double, y: Double) { self.x = x; self.y = y }
}

public struct GradeRecipe: Codable, Equatable {
    // 基础
    public var exposure: Double = 0        // EV -5...5
    public var contrast: Double = 0        // -100...100
    public var highlights: Double = 0
    public var shadows: Double = 0
    public var whites: Double = 0
    public var blacks: Double = 0
    // 色彩
    public var temperatureK: Double = 6500 // 真实 K 值
    public var tint: Double = 0            // -100 绿 ... 100 品红
    public var vibrance: Double = 0        // 自然饱和度
    public var saturation: Double = 0
    // HSL 八色 x [色相, 饱和, 明度]，红橙黄绿青蓝紫品红
    public var hsl: [[Double]] = Array(repeating: [0, 0, 0], count: 8)
    // 曲线（RGB 主 + R/G/B 单通道）
    public var curveRGB: [CurvePoint] = [CurvePoint(x: 0, y: 0), CurvePoint(x: 1, y: 1)]
    public var curveR: [CurvePoint] = [CurvePoint(x: 0, y: 0), CurvePoint(x: 1, y: 1)]
    public var curveG: [CurvePoint] = [CurvePoint(x: 0, y: 0), CurvePoint(x: 1, y: 1)]
    public var curveB: [CurvePoint] = [CurvePoint(x: 0, y: 0), CurvePoint(x: 1, y: 1)]
    // 色阶
    public var levelsBlack: Double = 0     // 输入黑点 0...100
    public var levelsWhite: Double = 0     // 输入白点 0...100（从顶端收）
    public var levelsGamma: Double = 0     // -100...100
    public var levelsOutBlack: Double = 0  // 输出黑点 0...100
    public var levelsOutWhite: Double = 0  // 输出白点 0...100（从顶端收）
    // 色轮分离色调
    public var splitShadowHue: Double = 220
    public var splitShadowSat: Double = 0
    public var splitMidHue: Double = 0
    public var splitMidSat: Double = 0
    public var splitHighHue: Double = 40
    public var splitHighSat: Double = 0
    public var splitBalance: Double = 0
    // 黑白混色器（红黄绿青蓝品红六色权重）
    public var bwEnabled: Bool = false
    public var bwWeights: [Double] = [0, 0, 0, 0, 0, 0]
    public var bwTintHue: Double = 40
    public var bwTintSat: Double = 0
    // 渐变映射（0 关，1 暖双色调，2 冷双色调，3 胶片青橙）
    public var gradientIndex: Int = 0
    public var gradientStrength: Double = 60
    // 细节
    public var clarity: Double = 0
    public var dehaze: Double = 0
    public var sharpen: Double = 0         // 0...100
    public var noise: Double = 0           // 0...100
    // 效果
    public var vignette: Double = 0
    public var grain: Double = 0           // 0...100
    // LUT
    public var lutPresetID: String? = nil
    public var lutCustomFile: String? = nil // Documents/GradeLUTs 下文件名
    public var lutStrength: Double = 100

    public init() {}

    public var hasLUT: Bool { lutPresetID != nil || lutCustomFile != nil }
}

public struct GradePreset: Codable, Identifiable, Equatable {
    public var id: String
    public var name: String
    public var recipe: GradeRecipe
    public init(id: String = UUID().uuidString, name: String, recipe: GradeRecipe) {
        self.id = id; self.name = name; self.recipe = recipe
    }
}

/// 图库 -> 调色页的投递箱（图库点「调色」把原图送进来，RootTabView 切标签）。
public final class GradeInbox: ObservableObject {
    public static let shared = GradeInbox()
    @Published public var pending: (filename: String, data: Data)?
    private init() {}
    public func send(filename: String, data: Data) {
        DispatchQueue.main.async { self.pending = (filename, data) }
    }
}

// MARK: - 引擎

public final class ColorGradeEngine {
    public static let shared = ColorGradeEngine()

    private let context: CIContext
    private let cubeSize = 33
    private var cubeCacheKey: String = ""
    private var cubeCacheData: Data?
    private var lutCubeCache: [String: (size: Int, data: Data)] = [:]
    private let lock = NSLock()

    private init() {
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        context = CIContext(options: [
            .workingColorSpace: srgb,
            .outputColorSpace: srgb,
            .useSoftwareRenderer: false
        ])
    }

    public struct Source {
        public var id: UUID
        public var filename: String
        public var data: Data
        public init(id: UUID = UUID(), filename: String, data: Data) {
            self.id = id; self.filename = filename; self.data = data
        }
        public var isRAW: Bool {
            let ext = (filename as NSString).pathExtension.lowercased()
            return ["nef", "dng", "cr2", "cr3", "arw", "raf", "orf", "rw2"].contains(ext)
        }
    }

    // MARK: 解码

    /// 基础图：RAW 走 CIRAWFilter（iOS 15+，解码阶段套曝光/白平衡），
    /// 其余 CIImage(data:) 带方向。maxDimension 只降采样不放大。
    /// 返回 (图, 是否已在解码阶段套过曝光/白平衡)。
    private func baseImage(source: Source, recipe: GradeRecipe, maxDimension: CGFloat?) -> (CIImage, Bool)? {
        var image: CIImage?
        var rawAdjusted = false
        if source.isRAW {
            if #available(iOS 15.0, *), let raw = CIRAWFilter(imageData: source.data, options: nil) {
                raw.exposure = Float(recipe.exposure)
                raw.neutralTemperature = Float(recipe.temperatureK)
                raw.neutralTint = Float(recipe.tint)
                image = raw.outputImage
                rawAdjusted = image != nil
            }
            if image == nil {
                // iOS 14 / 不支持的 RAW：退回内嵌预览
                image = CIImage(data: source.data, options: [.applyOrientationProperty: true])
            }
        } else {
            image = CIImage(data: source.data, options: [.applyOrientationProperty: true])
        }
        guard var ci = image else { return nil }
        // 归一化原点（方向变换后 extent 可能不在 0,0）
        ci = ci.transformed(by: CGAffineTransform(translationX: -ci.extent.minX, y: -ci.extent.minY))
        if let maxDim = maxDimension {
            let longest = max(ci.extent.width, ci.extent.height)
            if longest > maxDim, longest > 0 {
                let s = maxDim / longest
                ci = ci.transformed(by: CGAffineTransform(scaleX: s, y: s))
            }
        }
        return (ci, rawAdjusted)
    }

    // MARK: 渲染（预览/导出同一管线）

    public func render(source: Source, recipe: GradeRecipe, maxDimension: CGFloat?,
                       forExport: Bool = false) -> UIImage? {
        guard let cg = renderCGImage(source: source, recipe: recipe,
                                     maxDimension: maxDimension, forExport: forExport) else { return nil }
        return UIImage(cgImage: cg)
    }

    public func renderCGImage(source: Source, recipe: GradeRecipe, maxDimension: CGFloat?,
                              forExport: Bool = false) -> CGImage? {
        guard let (base, rawAdjusted) = baseImage(source: source, recipe: recipe, maxDimension: maxDimension) else {
            return nil
        }
        var ci = base
        // 1) 逐点 cube
        let cube = bakedCube(recipe: recipe, skipExposureWB: rawAdjusted)
        ci = ci.applyingFilter("CIColorCubeWithColorSpace", parameters: [
            "inputCubeDimension": cubeSize,
            "inputCubeData": cube,
            "inputColorSpace": CGColorSpace(name: CGColorSpace.sRGB)!
        ])
        // 2) LUT 套用 + 强度
        if recipe.hasLUT, recipe.lutStrength > 0, let lut = lutCube(recipe: recipe) {
            let lutApplied = ci.applyingFilter("CIColorCubeWithColorSpace", parameters: [
                "inputCubeDimension": lut.size,
                "inputCubeData": lut.data,
                "inputColorSpace": CGColorSpace(name: CGColorSpace.sRGB)!
            ]).cropped(to: ci.extent)
            if recipe.lutStrength >= 99.5 {
                ci = lutApplied
            } else {
                ci = ci.applyingFilter("CIDissolveTransition", parameters: [
                    kCIInputTargetImageKey: lutApplied,
                    kCIInputTimeKey: recipe.lutStrength / 100.0
                ]).cropped(to: base.extent)
            }
            if forExport {
                ci = applyBayerDither(ci)
            }
        }
        let w = base.extent.width
        // 3) 清晰度双尺度（PhotoCraft 多尺度思路：细+中两档高斯差分/非锐化）
        if recipe.clarity != 0 {
            let amt = recipe.clarity / 100.0
            if amt > 0 {
                ci = ci.applyingFilter("CIUnsharpMask", parameters: [
                    kCIInputRadiusKey: max(1.0, w * 0.004),
                    kCIInputIntensityKey: amt * 0.6
                ]).cropped(to: base.extent)
                ci = ci.applyingFilter("CIUnsharpMask", parameters: [
                    kCIInputRadiusKey: max(2.0, w * 0.02),
                    kCIInputIntensityKey: amt * 0.9
                ]).cropped(to: base.extent)
            } else {
                let blurred = ci.applyingFilter("CIGaussianBlur", parameters: [
                    kCIInputRadiusKey: max(1.0, w * 0.006)
                ]).cropped(to: base.extent)
                ci = ci.applyingFilter("CIDissolveTransition", parameters: [
                    kCIInputTargetImageKey: blurred,
                    kCIInputTimeKey: min(1.0, -amt)
                ]).cropped(to: base.extent)
            }
        }
        // 4) 降噪
        if recipe.noise > 0 {
            ci = ci.applyingFilter("CINoiseReduction", parameters: [
                "inputNoiseLevel": recipe.noise / 100.0 * 0.08,
                "inputSharpness": 0.4
            ]).cropped(to: base.extent)
        }
        // 5) 锐化（最后，半径随渲染尺寸缩放，预览/导出观感一致）
        if recipe.sharpen > 0 {
            ci = ci.applyingFilter("CISharpenLuminance", parameters: [
                kCIInputRadiusKey: max(0.5, w / 1400.0 * 1.6),
                kCIInputSharpnessKey: recipe.sharpen / 100.0 * 1.6
            ]).cropped(to: base.extent)
        }
        // 6) 暗角
        if recipe.vignette != 0 {
            ci = ci.applyingFilter("CIVignette", parameters: [
                kCIInputIntensityKey: recipe.vignette / 100.0 * 1.4,
                kCIInputRadiusKey: max(base.extent.width, base.extent.height) * 0.75
            ]).cropped(to: base.extent)
        }
        // 7) 颗粒（坐标锚定：随机图原点固定，颗粒尺寸随图宽缩放，
        //    预览/导出颗粒位置与大小一致）
        if recipe.grain > 0 {
            if let noise = CIFilter(name: "CIRandomGenerator")?.outputImage {
                let cell = max(1.0, w / 1400.0)
                let scaled = noise.transformed(by: CGAffineTransform(scaleX: cell, y: cell))
                    .cropped(to: base.extent)
                let amt = recipe.grain / 100.0
                let gray = scaled.applyingFilter("CIColorControls", parameters: [
                    kCIInputSaturationKey: 0.0,
                    kCIInputContrastKey: amt * 0.9,
                    kCIInputBrightnessKey: 0.0
                ]).cropped(to: base.extent)
                ci = gray.applyingFilter("CIOverlayBlendMode", parameters: [
                    kCIInputBackgroundImageKey: ci
                ]).cropped(to: base.extent)
            }
        }
        return context.createCGImage(ci, from: base.extent)
    }

    /// Bayer 4x4 有序抖动 ±½ 级，防 LUT 导出色带（PhotoCraft 颜色查找抖动思路）。
    private func applyBayerDither(_ image: CIImage) -> CIImage {
        let bayer: [Float] = [0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5]
        var bytes = [UInt8]()
        for v in bayer {
            let g = UInt8(max(0, min(255, 128 + (v / 16.0 - 0.5) * 1.0)))
            bytes.append(contentsOf: [g, g, g, 255])
        }
        let pattern = CIImage(bitmapData: Data(bytes), bytesPerRow: 16,
                              size: CGSize(width: 4, height: 4), format: .RGBA8,
                              colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        let tiled = pattern.applyingFilter("CIAffineTile", parameters: [
            "inputTransform": NSValue(cgAffineTransform: .identity)
        ]).cropped(to: image.extent)
        // out = in + (pattern - 0.5)：先加法合成，再亮度 -0.5
        let added = tiled.applyingFilter("CIAdditionCompositing", parameters: [
            kCIInputBackgroundImageKey: image
        ]).cropped(to: image.extent)
        return added.applyingFilter("CIColorControls", parameters: [
            kCIInputBrightnessKey: -0.5,
            kCIInputContrastKey: 1.0,
            kCIInputSaturationKey: 1.0
        ]).cropped(to: image.extent)
    }

    // MARK: 导出（原尺寸 + 保留 EXIF）

    public func exportJPEG(source: Source, recipe: GradeRecipe) -> Data? {
        guard let cg = renderCGImage(source: source, recipe: recipe, maxDimension: nil, forExport: true) else {
            return nil
        }
        var props: [CFString: Any] = [:]
        if let src = CGImageSourceCreateWithData(source.data as CFData, nil),
           let copied = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
            props = copied
        }
        // 方向已在解码时应用，导出方向归 1，避免相册再转一次
        props[kCGImagePropertyOrientation] = 1
        if var tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            tiff[kCGImagePropertyTIFFOrientation] = 1
            props[kCGImagePropertyTIFFDictionary] = tiff
        }
        props[kCGImageDestinationLossyCompressionQuality] = 1.0
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else {
            return UIImage(cgImage: cg).jpegData(compressionQuality: 1.0)
        }
        CGImageDestinationAddImage(dest, cg, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            return UIImage(cgImage: cg).jpegData(compressionQuality: 1.0)
        }
        return out as Data
    }

    // MARK: 直方图

    public struct Histogram {
        public var red: [Double] = Array(repeating: 0, count: 64)
        public var green: [Double] = Array(repeating: 0, count: 64)
        public var blue: [Double] = Array(repeating: 0, count: 64)
        public var luma: [Double] = Array(repeating: 0, count: 64)
        public var clipShadowPct: Double = 0
        public var clipHighlightPct: Double = 0
    }

    public func histogram(of image: UIImage) -> Histogram {
        var hist = Histogram()
        guard let cg = image.cgImage else { return hist }
        let w = 160
        let h = max(1, Int(CGFloat(w) * CGFloat(cg.height) / CGFloat(max(1, cg.width))))
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &pixels, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return hist }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        var clipS = 0, clipH = 0
        let total = Double(w * h)
        for i in 0..<(w * h) {
            let r = pixels[i * 4], g = pixels[i * 4 + 1], b = pixels[i * 4 + 2]
            hist.red[Int(r) / 4] += 1
            hist.green[Int(g) / 4] += 1
            hist.blue[Int(b) / 4] += 1
            let lum: Double = 0.2126 * Double(r) + 0.7152 * Double(g) + 0.0722 * Double(b)
            let y = Int(lum)
            hist.luma[min(63, y / 4)] += 1
            if r <= 2 && g <= 2 && b <= 2 { clipS += 1 }
            if r >= 253 && g >= 253 && b >= 253 { clipH += 1 }
        }
        var peak = 1.0
        for bins in [hist.red, hist.green, hist.blue, hist.luma] {
            for v in bins where v > peak { peak = v }
        }
        hist.red = hist.red.map { $0 / peak }
        hist.green = hist.green.map { $0 / peak }
        hist.blue = hist.blue.map { $0 / peak }
        hist.luma = hist.luma.map { $0 / peak }
        hist.clipShadowPct = Double(clipS) / total * 100
        hist.clipHighlightPct = Double(clipH) / total * 100
        return hist
    }

    // MARK: LUT cube 数据

    private func lutCube(recipe: GradeRecipe) -> (size: Int, data: Data)? {
        let key = recipe.lutPresetID ?? recipe.lutCustomFile ?? ""
        lock.lock()
        if let hit = lutCubeCache[key] { lock.unlock(); return hit }
        lock.unlock()
        var result: (Int, Data)?
        if let pid = recipe.lutPresetID,
           let preset = CubeToYf4Converter.shared.loadPresets().first(where: { $0.id == pid }),
           let rows = try? CubeToYf4Converter.shared.presetRows(preset) {
            result = (rows.size, Self.cubeData(size: rows.size, rows: rows.rows))
        } else if let file = recipe.lutCustomFile {
            let url = Self.gradeLutDirectory().appendingPathComponent(file)
            if let text = try? String(contentsOf: url, encoding: .utf8),
               let parsed = try? CubeToYf4Converter.shared.parseCube(text: text) {
                result = (parsed.size, Self.cubeData(size: parsed.size, rows: parsed.rows))
            }
        }
        if let result = result {
            lock.lock(); lutCubeCache[key] = result; lock.unlock()
        }
        return result
    }

    /// .cube rows（r 最快）-> CIColorCube float RGBA（同序）。
    private static func cubeData(size: Int, rows: [Double]) -> Data {
        var floats = [Float]()
        floats.reserveCapacity(size * size * size * 4)
        var i = 0
        while i + 2 < rows.count {
            floats.append(Float(min(max(rows[i], 0), 1)))
            floats.append(Float(min(max(rows[i + 1], 0), 1)))
            floats.append(Float(min(max(rows[i + 2], 0), 1)))
            floats.append(1)
            i += 3
        }
        return floats.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    public static func gradeLutDirectory() -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("GradeLUTs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: 预设存取

    private static var presetFile: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("GradePresets.json")
    }

    public func loadPresets() -> [GradePreset] {
        guard let data = try? Data(contentsOf: Self.presetFile),
              let list = try? JSONDecoder().decode([GradePreset].self, from: data) else { return [] }
        return list
    }

    public func savePresets(_ presets: [GradePreset]) {
        if let data = try? JSONEncoder().encode(presets) {
            try? data.write(to: Self.presetFile)
        }
    }

    // MARK: - cube 烘焙

    private func bakedCube(recipe: GradeRecipe, skipExposureWB: Bool) -> Data {
        let keyData = (try? JSONEncoder().encode(recipe)) ?? Data()
        let key = "\(skipExposureWB)-\(keyData.base64EncodedString())"
        lock.lock()
        if key == cubeCacheKey, let data = cubeCacheData { lock.unlock(); return data }
        lock.unlock()
        let data = Self.bakeCube(recipe: recipe, size: cubeSize, skipExposureWB: skipExposureWB)
        lock.lock(); cubeCacheKey = key; cubeCacheData = data; lock.unlock()
        return data
    }

    private static func bakeCube(recipe r: GradeRecipe, size: Int, skipExposureWB: Bool) -> Data {
        // 1D LUT：色阶 -> RGB 主曲线 -> 单通道曲线（PhotoCraft 顺序）
        let lutR = channelLUT(recipe: r, channel: r.curveR)
        let lutG = channelLUT(recipe: r, channel: r.curveG)
        let lutB = channelLUT(recipe: r, channel: r.curveB)

        // 白平衡增益（Kelvin 近似，6500K 为中性）
        var gainR = 1.0, gainG = 1.0, gainB = 1.0
        if !skipExposureWB {
            let neutral = kelvinRGB(6500)
            let target = kelvinRGB(min(max(r.temperatureK, 2000), 12000))
            gainR = neutral.0 / max(0.05, target.0)
            gainG = neutral.1 / max(0.05, target.1)
            gainB = neutral.2 / max(0.05, target.2)
            let tintAmt = r.tint / 100.0
            gainG *= 1.0 - tintAmt * 0.25
            gainR *= 1.0 + tintAmt * 0.08
            gainB *= 1.0 + tintAmt * 0.08
        }
        let exposureMul = skipExposureWB ? 1.0 : pow(2.0, r.exposure)

        // 分离色调三档颜色向量（折叠成偏移，见 splitToneOffset）
        let colS = hueVector(hue: r.splitShadowHue, sat: r.splitShadowSat)
        let colM = hueVector(hue: r.splitMidHue, sat: r.splitMidSat)
        let colH = hueVector(hue: r.splitHighHue, sat: r.splitHighSat)
        let hasSplit = r.splitShadowSat > 0 || r.splitMidSat > 0 || r.splitHighSat > 0

        var floats = [Float]()
        floats.reserveCapacity(size * size * size * 4)
        let denom = Double(size - 1)
        for bi in 0..<size {
            for gi in 0..<size {
                for ri in 0..<size {
                    var red = Double(ri) / denom
                    var green = Double(gi) / denom
                    var blue = Double(bi) / denom

                    // 白平衡 + 曝光
                    red *= gainR * exposureMul
                    green *= gainG * exposureMul
                    blue *= gainB * exposureMul

                    // 光影/对比/去雾逐点部分：亮度色调曲线，比例缩放保色相
                    let y0 = luminance(red, green, blue)
                    var y = toneCurve(y0, recipe: r)
                    if r.dehaze != 0 {
                        let d = r.dehaze / 100.0
                        if d > 0 {
                            y = max(0, (y - d * 0.10) / max(0.2, 1 - d * 0.10))
                        } else {
                            y = y + (-d) * 0.12 * (1 - y)
                        }
                    }
                    if y0 > 0.0001 {
                        let scale = y / y0
                        red *= scale; green *= scale; blue *= scale
                    } else {
                        red = y; green = y; blue = y
                    }

                    // 色阶+曲线 1D LUT
                    red = sampleLUT(lutR, red)
                    green = sampleLUT(lutG, green)
                    blue = sampleLUT(lutB, blue)

                    // 色彩：HSL 八色 + 自然饱和 + 饱和 + 黑白混色
                    let adjusted = colorAdjust(red, green, blue, recipe: r)
                    red = adjusted.0; green = adjusted.1; blue = adjusted.2

                    // 分离色调（折叠偏移）
                    if hasSplit {
                        let off = splitToneOffset(luminance: luminance(red, green, blue),
                                                  balance: r.splitBalance,
                                                  shadow: colS, mid: colM, high: colH)
                        red += off.0; green += off.1; blue += off.2
                    }

                    // 渐变映射
                    if r.gradientIndex > 0 {
                        let mapped = gradientMap(luminance(red, green, blue), index: r.gradientIndex)
                        let t = min(max(r.gradientStrength, 0), 100) / 100.0
                        red = red * (1 - t) + mapped.0 * t
                        green = green * (1 - t) + mapped.1 * t
                        blue = blue * (1 - t) + mapped.2 * t
                    }

                    floats.append(Float(max(0, red)))
                    floats.append(Float(max(0, green)))
                    floats.append(Float(max(0, blue)))
                    floats.append(1)
                }
            }
        }
        return floats.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    // MARK: 色调曲线（黑白端点 + 阴影/高光 + 对比 S）

    private static func toneCurve(_ x: Double, recipe r: GradeRecipe) -> Double {
        var v = x
        // 黑色/白色端点：负值压暗/提亮端点，正值拉开
        let bp = -r.blacks / 100.0 * 0.22
        let wp = 1.0 - r.whites / 100.0 * 0.22
        if bp != 0 || wp != 1 {
            v = (v - bp) / max(0.2, wp - bp)
        }
        // 阴影/高光：钟形权重
        let shadowW = pow(max(0, 1 - v), 2) * min(max(v, 0), 1) * 2.2
        let highW = pow(min(max(v, 0), 1), 2) * max(0, 1 - v) * 2.2
        v += r.shadows / 100.0 * 0.28 * shadowW
        v += r.highlights / 100.0 * 0.28 * highW
        // 对比 S 曲线
        if r.contrast != 0 {
            let c = r.contrast / 100.0
            v = v + c * 0.16 * sin((min(max(v, 0), 1) - 0.5) * Double.pi) // 温和 S，保持单调
        }
        return v
    }

    // MARK: 色阶 + 曲线 1D LUT（1024 项）

    private static func channelLUT(recipe r: GradeRecipe, channel: [CurvePoint]) -> [Double] {
        let n = 1024
        var lut = [Double](repeating: 0, count: n)
        let inBlack = r.levelsBlack / 100.0 * 0.6
        let inWhite = 1.0 - r.levelsWhite / 100.0 * 0.6
        let gamma = pow(2.0, -r.levelsGamma / 100.0) // +gamma 提亮中间调
        let outBlack = r.levelsOutBlack / 100.0 * 0.6
        let outWhite = 1.0 - r.levelsOutWhite / 100.0 * 0.6
        for i in 0..<n {
            var v = Double(i) / Double(n - 1)
            // 色阶
            v = (v - inBlack) / max(0.05, inWhite - inBlack)
            v = min(max(v, 0), 1)
            if gamma != 1 { v = pow(v, gamma) }
            v = outBlack + v * (outWhite - outBlack)
            // RGB 主曲线，再单通道曲线
            v = evalCurve(r.curveRGB, v)
            v = evalCurve(channel, v)
            lut[i] = min(max(v, 0), 1)
        }
        return lut
    }

    private static func sampleLUT(_ lut: [Double], _ x: Double) -> Double {
        let v = min(max(x, 0), 1) * Double(lut.count - 1)
        let i = Int(v)
        if i >= lut.count - 1 { return lut[lut.count - 1] }
        let f = v - Double(i)
        return lut[i] * (1 - f) + lut[i + 1] * f
    }

    /// 单调三次插值（Fritsch–Carlson），曲线不翻车不反转。
    public static func evalCurve(_ points: [CurvePoint], _ x: Double) -> Double {
        let pts = points.sorted { $0.x < $1.x }
        guard pts.count >= 2 else { return x }
        if x <= pts.first!.x {
            // 端部斜率外推后钳制
            let slope = (pts[1].y - pts[0].y) / max(0.0001, pts[1].x - pts[0].x)
            return pts[0].y + (x - pts[0].x) * slope
        }
        if x >= pts.last!.x {
            let n = pts.count
            let slope = (pts[n - 1].y - pts[n - 2].y) / max(0.0001, pts[n - 1].x - pts[n - 2].x)
            return pts[n - 1].y + (x - pts[n - 1].x) * slope
        }
        // 割线斜率 + 单调切线
        var m = [Double](repeating: 0, count: pts.count)
        var d = [Double](repeating: 0, count: pts.count - 1)
        for i in 0..<(pts.count - 1) {
            d[i] = (pts[i + 1].y - pts[i].y) / max(0.0001, pts[i + 1].x - pts[i].x)
        }
        m[0] = d[0]
        m[pts.count - 1] = d[d.count - 1]
        for i in 1..<(pts.count - 1) {
            if d[i - 1] * d[i] <= 0 {
                m[i] = 0
            } else {
                m[i] = 2 * d[i - 1] * d[i] / (d[i - 1] + d[i])
            }
        }
        var seg = 0
        for i in 0..<(pts.count - 1) where x >= pts[i].x && x <= pts[i + 1].x { seg = i; break }
        let h = max(0.0001, pts[seg + 1].x - pts[seg].x)
        let t = (x - pts[seg].x) / h
        let t2 = t * t, t3 = t2 * t
        let h00 = 2 * t3 - 3 * t2 + 1
        let h10 = t3 - 2 * t2 + t
        let h01 = -2 * t3 + 3 * t2
        let h11 = t3 - t2
        return h00 * pts[seg].y + h10 * h * m[seg] + h01 * pts[seg + 1].y + h11 * h * m[seg + 1]
    }

    // MARK: HSL / 饱和 / 黑白

    private static let hslCenters: [Double] = [0, 30, 60, 120, 180, 240, 270, 300]
    private static let bwCenters: [Double] = [0, 60, 120, 180, 240, 300]

    /// 梯形羽化权重（PhotoCraft 范围羽化思路：中心全开、两侧渐变）。
    private static func hueWeight(hue: Double, center: Double, feather: Double) -> Double {
        var dist = abs(hue - center).truncatingRemainder(dividingBy: 360)
        if dist > 180 { dist = 360 - dist }
        let w = min(max(1 - dist / feather, 0), 1)
        return w * w * (3 - 2 * w) // smoothstep
    }

    private static func colorAdjust(_ r0: Double, _ g0: Double, _ b0: Double,
                                    recipe r: GradeRecipe) -> (Double, Double, Double) {
        var (h, s, l) = rgbToHSL(r0, g0, b0)
        let hasHSL = r.hsl.contains { $0.contains { $0 != 0 } }
        if hasHSL && s > 0.001 {
            var hueShift = 0.0
            var satScale = 1.0
            var lightShift = 0.0
            for i in 0..<8 {
                let w = hueWeight(hue: h, center: hslCenters[i], feather: 45)
                if w <= 0 { continue }
                hueShift += w * r.hsl[i][0] / 100.0 * 30.0
                // 饱和度除法式缩放（PhotoCraft）：+100 约翻倍，-100 归零
                let amt = r.hsl[i][1] / 100.0
                satScale *= amt >= 0 ? (1.0 / max(0.05, 1.0 - amt * 0.5)) : (1.0 + amt)
                lightShift += w * r.hsl[i][2] / 100.0
            }
            // 明度先于色相/饱和（PhotoCraft 顺序）
            if lightShift != 0 {
                l = lightShift > 0 ? l + lightShift * 0.3 * (1 - l) : l + lightShift * 0.3 * l
            }
            h = (h + hueShift).truncatingRemainder(dividingBy: 360)
            if h < 0 { h += 360 }
            s = min(max(s * satScale, 0), 1)
        }
        // 自然饱和度：按现有饱和度加权，低饱和优先，肤色保护
        if r.vibrance != 0 {
            let v = r.vibrance / 100.0
            s = v >= 0 ? s + (1 - s) * v * (1 - s) : s * (1 + v * (1 - s * 0.5))
            s = min(max(s, 0), 1)
        }
        // 去雾饱和补偿
        if r.dehaze != 0 {
            s = min(max(s * (1 + r.dehaze / 100.0 * 0.35), 0), 1)
        }
        // 饱和度
        if r.saturation != 0 {
            let amt = r.saturation / 100.0
            s = amt >= 0 ? min(1, s / max(0.05, 1 - amt * 0.5)) : s * (1 + amt)
        }

        if r.bwEnabled {
            // 黑白混色器：亮度 + 六色权重（按色相扇区与饱和度加权）
            var gray = luminance(r0, g0, b0)
            if s > 0.001 {
                for i in 0..<6 where r.bwWeights[i] != 0 {
                    let w = hueWeight(hue: h, center: bwCenters[i], feather: 60)
                    gray += w * s * r.bwWeights[i] / 100.0 * 0.35
                }
            }
            gray = min(max(gray, 0), 1)
            if r.bwTintSat > 0 {
                let tint = hslToRGB(r.bwTintHue, min(1, r.bwTintSat / 100.0), gray)
                return tint
            }
            return (gray, gray, gray)
        }
        return hslToRGB(h, s, min(max(l, 0), 1))
    }

    // MARK: 分离色调折叠偏移（PhotoCraft 色彩平衡折叠思路）

    private static func hueVector(hue: Double, sat: Double) -> (Double, Double, Double) {
        if sat <= 0 { return (0, 0, 0) }
        let c = hslToRGB(hue, 1.0, 0.5)
        let amt = sat / 100.0 * 0.22
        // 去均值保亮度
        let mean = (c.0 + c.1 + c.2) / 3
        return ((c.0 - mean) * amt, (c.1 - mean) * amt, (c.2 - mean) * amt)
    }

    private static func splitToneOffset(luminance y: Double, balance: Double,
                                        shadow: (Double, Double, Double),
                                        mid: (Double, Double, Double),
                                        high: (Double, Double, Double)) -> (Double, Double, Double) {
        let yy = min(max(y + balance / 100.0 * 0.25, 0), 1)
        let wS = pow(1 - yy, 2)
        let wH = pow(yy, 2)
        let wM = max(0, 1 - wS - wH)
        return (wS * shadow.0 + wM * mid.0 + wH * high.0,
                wS * shadow.1 + wM * mid.1 + wH * high.1,
                wS * shadow.2 + wM * mid.2 + wH * high.2)
    }

    // MARK: 渐变映射

    private static func gradientMap(_ y: Double, index: Int) -> (Double, Double, Double) {
        let stops: [(Double, (Double, Double, Double))]
        switch index {
        case 1: // 暖双色调
            stops = [(0, (0.08, 0.04, 0.14)), (0.5, (0.55, 0.32, 0.22)), (1, (1.0, 0.92, 0.78))]
        case 2: // 冷双色调
            stops = [(0, (0.02, 0.05, 0.12)), (0.5, (0.25, 0.42, 0.55)), (1, (0.92, 0.97, 1.0))]
        default: // 胶片青橙
            stops = [(0, (0.03, 0.10, 0.13)), (0.45, (0.35, 0.38, 0.36)), (0.75, (0.78, 0.55, 0.36)), (1, (1.0, 0.88, 0.72))]
        }
        let v = min(max(y, 0), 1)
        for i in 0..<(stops.count - 1) where v >= stops[i].0 && v <= stops[i + 1].0 {
            let t = (v - stops[i].0) / max(0.0001, stops[i + 1].0 - stops[i].0)
            let a = stops[i].1, b = stops[i + 1].1
            return (a.0 + (b.0 - a.0) * t, a.1 + (b.1 - a.1) * t, a.2 + (b.2 - a.2) * t)
        }
        return stops.last!.1
    }

    // MARK: 颜色数学

    private static func luminance(_ r: Double, _ g: Double, _ b: Double) -> Double {
        0.2126 * r + 0.7152 * g + 0.0722 * b
    }

    /// Kelvin -> RGB 近似（Tanner Helland 公式），返回 0...1。
    private static func kelvinRGB(_ kelvin: Double) -> (Double, Double, Double) {
        let t = kelvin / 100.0
        let r: Double = t <= 66 ? 255 : 329.698727446 * pow(t - 60, -0.1332047592)
        let g: Double = t <= 66
            ? 99.4708025861 * log(t) - 161.1195681661
            : 288.1221695283 * pow(t - 60, -0.0755148492)
        let b: Double = t >= 66 ? 255 : (t <= 19 ? 0 : 138.5177312231 * log(t - 10) - 305.0447927307)
        return (min(max(r, 0), 255) / 255, min(max(g, 0), 255) / 255, min(max(b, 0), 255) / 255)
    }

    private static func rgbToHSL(_ r: Double, _ g: Double, _ b: Double) -> (Double, Double, Double) {
        let mx = max(r, g, b), mn = min(r, g, b)
        let l = (mx + mn) / 2
        if mx == mn { return (0, 0, l) }
        let d = mx - mn
        let s = l > 0.5 ? d / max(0.0001, 2 - mx - mn) : d / max(0.0001, mx + mn)
        var h: Double
        switch mx {
        case r: h = (g - b) / d + (g < b ? 6 : 0)
        case g: h = (b - r) / d + 2
        default: h = (r - g) / d + 4
        }
        return (h * 60, min(max(s, 0), 1), min(max(l, 0), 1))
    }

    private static func hslToRGB(_ h: Double, _ s: Double, _ l: Double) -> (Double, Double, Double) {
        if s == 0 { return (l, l, l) }
        let c = (1 - abs(2 * l - 1)) * s
        let x = c * (1 - abs((h / 60).truncatingRemainder(dividingBy: 2) - 1))
        let m = l - c / 2
        let rgb: (Double, Double, Double)
        switch h {
        case 0..<60: rgb = (c, x, 0)
        case 60..<120: rgb = (x, c, 0)
        case 120..<180: rgb = (0, c, x)
        case 180..<240: rgb = (0, x, c)
        case 240..<300: rgb = (x, 0, c)
        default: rgb = (c, 0, x)
        }
        return (rgb.0 + m, rgb.1 + m, rgb.2 + m)
    }
}
