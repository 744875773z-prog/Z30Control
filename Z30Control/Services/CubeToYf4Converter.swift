//
//  CubeToYf4Converter.swift
//  Z30Control
//
//  v1.0.53：手机端 .cube -> .YF4 转换，逐位对齐 WonderLantern v0.8.2
//  打包器（host/photo_lut.py build_yf4_from_cube_text）：
//    1024 字节头（ZYF4 + payload sha256 + 48 处 32 字节名字 + MP01/HS01/RG01 预览块）
//    + 67,108,864 字节 payload（256^3 uint32 LE，索引 (Cr<<16)|(Cb<<8)|Y，
//      值 outY|(outCb<<8)|(outCr<<16)），总长 67,109,888 字节。
//  内置 34 预设的预览块由打包器预编译后随包分发（presets.json header），
//  cube 数据以定点整数差分 + raw deflate 压缩在 presets.bin（约 5.5MB）。
//  已验证：Kodak Ektar 100 预设在电脑上按本算法生成的文件与 v0.8.2
//  打包器输出逐字节一致（67,109,888 字节全等）。
//  自带 .cube 无预编译预览块：头内预览块留空（固件视为可选，取景用原厂预览，
//  拍照直出走 64MiB payload 精确效果）。
//

import Foundation
import Compression
import CryptoKit

public struct BuiltinLutPreset: Codable, Identifiable {
    public var id: String
    public var zh: String
    public var en: String
    public var title: String
    public var size: Int
    public var scale: Int
    public var gridDiffs: Int
    public var offset: Int
    public var compLen: Int
    public var rawLen: Int
    public var header: String  // 1024 字节头模板 hex（sha256 段生成时填）
}

public enum CubeConvertError: LocalizedError {
    case badCube(String)
    case bundleMissing
    case ioFailed(String)
    public var errorDescription: String? {
        switch self {
        case .badCube(let m): return "cube 文件读不了：\(m)"
        case .bundleMissing: return "内置预设数据缺失，请重装 App。"
        case .ioFailed(let m): return "生成 .YF4 失败：\(m)"
        }
    }
}

public final class CubeToYf4Converter {
    public static let shared = CubeToYf4Converter()
    public static let fileBytes = 67_109_888
    public static let headerBytes = 1024
    public static let payloadBytes = 67_108_864

    private init() {}

    // MARK: - 内置预设目录

    public func loadPresets() -> [BuiltinLutPreset] {
        guard let url = Bundle.main.url(forResource: "presets", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let list = try? JSONDecoder().decode([BuiltinLutPreset].self, from: data) else {
            return []
        }
        return list
    }

    /// 解压预设 cube 数据 -> rows（size^3 x 3，Double，与打包器 parse 结果一致）。
    public func presetRows(_ preset: BuiltinLutPreset) throws -> (size: Int, rows: [Double]) {
        guard let url = Bundle.main.url(forResource: "presets", withExtension: "bin"),
              let handle = try? FileHandle(forReadingFrom: url) else {
            throw CubeConvertError.bundleMissing
        }
        defer { try? handle.close() }
        handle.seek(toFileOffset: UInt64(preset.offset))
        let comp = handle.readData(ofLength: preset.compLen)
        guard comp.count == preset.compLen,
              let raw = Self.inflateRawDeflate(comp, expected: preset.rawLen) else {
            throw CubeConvertError.bundleMissing
        }
        // raw = 4 个字节平面（Int32 差分的 b0..b3 分开存），先还原差分再累加。
        let count = preset.size * preset.size * preset.size * 3
        guard raw.count == count * 4 else { throw CubeConvertError.bundleMissing }
        var rows = [Double](repeating: 0, count: count)
        let scale = Double(preset.scale)
        raw.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
            let bytes = buf.bindMemory(to: UInt8.self)
            var acc: Int64 = 0
            // 差分按行主序逐通道累加：d[0]=micro[0]，d[i]=micro[i]-micro[i-1]（同通道列）
            var prev = [Int64](repeating: 0, count: 3)
            for i in 0..<count {
                let ch = i % 3
                let v = Int32(bytes[i]) | (Int32(bytes[count + i]) << 8)
                    | (Int32(bytes[2 * count + i]) << 16) | (Int32(bytes[3 * count + i]) << 24)
                acc = (i < 3) ? Int64(v) : prev[ch] + Int64(v)
                prev[ch] = acc
                rows[i] = Double(acc) / scale
            }
        }
        return (preset.size, rows)
    }

    private static func inflateRawDeflate(_ comp: Data, expected: Int) -> Data? {
        var dst = Data(count: expected)
        let written: Int = dst.withUnsafeMutableBytes { dstBuf in
            comp.withUnsafeBytes { srcBuf in
                compression_decode_buffer(
                    dstBuf.bindMemory(to: UInt8.self).baseAddress!, expected,
                    srcBuf.bindMemory(to: UInt8.self).baseAddress!, comp.count,
                    nil, COMPRESSION_ZLIB)
            }
        }
        return written == expected ? dst : nil
    }

    // MARK: - .cube 解析（对齐 parse_cube_text）

    public func parseCube(text: String) throws -> (size: Int, rows: [Double], title: String?) {
        var size: Int?
        var title: String?
        var rows: [Double] = []
        var domainMin = [0.0, 0.0, 0.0]
        var domainMax = [1.0, 1.0, 1.0]
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let noComment = rawLine.split(separator: "#", maxSplits: 1).first ?? ""
            let parts = noComment.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\r" })
            guard let key = parts.first else { continue }
            switch key {
            case "TITLE":
                let rest = noComment.dropFirst(5).trimmingCharacters(in: .whitespaces)
                title = rest.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            case "LUT_3D_SIZE":
                guard size == nil, parts.count >= 2, let v = Int(parts[1]) else {
                    throw CubeConvertError.badCube("LUT_3D_SIZE 重复或无效")
                }
                size = v
            case "DOMAIN_MIN":
                guard parts.count >= 4 else { throw CubeConvertError.badCube("DOMAIN_MIN 无效") }
                domainMin = parts[1...3].map { Double($0) ?? 0 }
            case "DOMAIN_MAX":
                guard parts.count >= 4 else { throw CubeConvertError.badCube("DOMAIN_MAX 无效") }
                domainMax = parts[1...3].map { Double($0) ?? 1 }
            default:
                guard parts.count == 3, !key.hasPrefix("LUT_"),
                      let r = Double(parts[0]), let g = Double(parts[1]), let b = Double(parts[2]) else {
                    throw CubeConvertError.badCube("不支持的行：\(noComment)")
                }
                rows.append(r); rows.append(g); rows.append(b)
            }
        }
        guard let n = size, (2...65).contains(n) else {
            throw CubeConvertError.badCube("LUT_3D_SIZE 不支持：\(size.map(String.init) ?? "缺失")（需 2..65）")
        }
        guard rows.count == n * n * n * 3 else {
            throw CubeConvertError.badCube("条目数不对：期望 \(n * n * n)，实际 \(rows.count / 3)")
        }
        guard domainMin == [0, 0, 0], domainMax == [1, 1, 1] else {
            throw CubeConvertError.badCube("只支持 DOMAIN [0,1]^3")
        }
        return (n, rows, title)
    }

    // MARK: - 重采样到 65^3 uint16（对齐 resample_to_65_u16，三线性 float64）

    public func resampleTo65(size: Int, rows: [Double]) -> [UInt16] {
        var grid = [UInt16](repeating: 0, count: 65 * 65 * 65 * 3)
        if size == 65 {
            for i in 0..<grid.count {
                grid[i] = UInt16(floor(min(max(rows[i], 0), 1) * 65535.0 + 0.5))
            }
            return grid
        }
        // 每轴 65 个坐标的下索引与权重（与 numpy linspace/trilinear 同序运算）
        var idx = [Int](repeating: 0, count: 65)
        var frac = [Double](repeating: 0, count: 65)
        for i in 0..<65 {
            let coord = Double(i) / 64.0
            let v = min(max(coord, 0), 1) * Double(size - 1)
            let a = min(Int(v), size - 2)
            idx[i] = a
            frac[i] = v - Double(a)
        }
        func node(_ b: Int, _ g: Int, _ r: Int, _ ch: Int) -> Double {
            rows[((b * size + g) * size + r) * 3 + ch]
        }
        for bz in 0..<65 {
            let iz = idx[bz], fz = frac[bz]
            for gy in 0..<65 {
                let iy = idx[gy], fy = frac[gy]
                for rx in 0..<65 {
                    let ix = idx[rx], fx = frac[rx]
                    let base = ((bz * 65 + gy) * 65 + rx) * 3
                    for ch in 0..<3 {
                        var out = 0.0
                        for dz in 0...1 {
                            let wz = dz == 1 ? fz : 1.0 - fz
                            for dy in 0...1 {
                                let wy = dy == 1 ? fy : 1.0 - fy
                                let wyz = wy * wz
                                for dx in 0...1 {
                                    let wx = dx == 1 ? fx : 1.0 - fx
                                    out += node(iz + dz, iy + dy, ix + dx, ch) * (wx * wyz)
                                }
                            }
                        }
                        grid[base + ch] = UInt16(floor(min(max(out, 0), 1) * 65535.0 + 0.5))
                    }
                }
            }
        }
        return grid
    }

    // MARK: - 生成 .YF4 文件（流式写 payload，峰值内存约 grid + 256KB）

    /// headerTemplate: 1024 字节头模板（预设预编译）或 nil（自带 cube，预览块留空）。
    /// progress: 0..1（在调用线程回调，调用方自行切主线程）。
    public func writeYf4(grid65: [UInt16], title: String, headerTemplate: Data?,
                         to outURL: URL, progress: ((Double) -> Void)? = nil) throws {
        guard grid65.count == 65 * 65 * 65 * 3 else {
            throw CubeConvertError.ioFailed("grid 尺寸不对")
        }
        var header = Data(count: Self.headerBytes)
        if let template = headerTemplate, template.count == Self.headerBytes {
            header = template
        }
        // 头字段：magic/version/headerBytes/payloadBytes + 名字（sha256 写完 payload 后回填）
        header.withUnsafeMutableBytes { buf in
            let p = buf.bindMemory(to: UInt32.self)
            p[0] = 0x3446_595A  // 'ZYF4'
            p[1] = 1
            p[2] = UInt32(Self.headerBytes)
            p[3] = UInt32(Self.payloadBytes)
        }
        let label = Array(title.unicodeScalars.filter { $0.isASCII }.map { UInt8($0.value) }.prefix(32))
        for i in 0..<32 { header[48 + i] = i < label.count ? label[i] : 0 }

        FileManager.default.createFile(atPath: outURL.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: outURL) else {
            throw CubeConvertError.ioFailed("打不开临时文件")
        }
        defer { try? handle.close() }
        handle.write(header)

        // 1D 索引/权重表（对齐 generate_yf4_payload）
        var idxLut = [Int](repeating: 0, count: 256)
        var fracLut = [Int](repeating: 0, count: 256)
        for c in 0..<256 {
            idxLut[c] = c / 4
            fracLut[c] = idxLut[c] + 64 * (c % 4)
        }
        func nearest16(_ v: Int) -> Int {
            v >= 0 ? (v + 32768) / 65536 : -((-v + 32767) / 65536)
        }
        func floor256(_ v: Int) -> Int {
            v >= 0 ? v / 256 : -((-v + 255) / 256)
        }
        func blend(_ a: Int, _ b: Int, _ f: Int) -> Int {
            (a * (255 - f) + b * f + 127) / 255
        }

        var hasher = SHA256()
        var chunk = Data(count: 256 * 256 * 4)
        for cr in 0..<256 {
            let v = cr - 128
            let dr = nearest16(91881 * v)
            chunk.withUnsafeMutableBytes { buf in
                let out = buf.bindMemory(to: UInt32.self)
                for cb in 0..<256 {
                    let c = cb - 128
                    let dg = nearest16(-22554 * c - 46802 * v)
                    let db = nearest16(116130 * c)
                    for y in 0..<256 {
                        let r = min(max(y + dr, 0), 255)
                        let g = min(max(y + dg, 0), 255)
                        let b = min(max(y + db, 0), 255)
                        let ix = idxLut[r], fx = fracLut[r]
                        let iy = idxLut[g], fy = fracLut[g]
                        let iz = idxLut[b], fz = fracLut[b]
                        var rgb = (0, 0, 0)
                        for ch in 0..<3 {
                            func node(_ zz: Int, _ yy: Int, _ xx: Int) -> Int {
                                Int(grid65[((zz * 65 + yy) * 65 + xx) * 3 + ch])
                            }
                            let p00 = blend(node(iz, iy, ix), node(iz, iy, ix + 1), fx)
                            let p10 = blend(node(iz, iy + 1, ix), node(iz, iy + 1, ix + 1), fx)
                            let p01 = blend(node(iz + 1, iy, ix), node(iz + 1, iy, ix + 1), fx)
                            let p11 = blend(node(iz + 1, iy + 1, ix), node(iz + 1, iy + 1, ix + 1), fx)
                            let p0 = blend(p00, p10, fy)
                            let p1 = blend(p01, p11, fy)
                            let val = (blend(p0, p1, fz) + 128) / 257
                            if ch == 0 { rgb.0 = val } else if ch == 1 { rgb.1 = val } else { rgb.2 = val }
                        }
                        let oy = (77 * rgb.0 + 150 * rgb.1 + 29 * rgb.2) / 256
                        let ocb = (128 + floor256(-43 * rgb.0 - 85 * rgb.1 + 128 * rgb.2)) & 0xFF
                        let ocr = (128 + floor256(128 * rgb.0 - 107 * rgb.1 - 20 * rgb.2)) & 0xFF
                        out[cb * 256 + y] = UInt32(oy) | (UInt32(ocb) << 8) | (UInt32(ocr) << 16)
                    }
                }
            }
            hasher.update(data: chunk)
            handle.write(chunk)
            if cr % 16 == 15 { progress?(Double(cr + 1) / 256.0) }
        }
        // 回填 payload sha256 到头 +16
        let digest = Data(hasher.finalize())
        handle.seek(toFileOffset: 16)
        handle.write(digest)
        progress?(1)
    }

    public static func dataFromHex(_ hex: String) -> Data? {
        var data = Data(capacity: hex.count / 2)
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2)
            guard let byte = UInt8(hex[idx..<next], radix: 16) else { return nil }
            data.append(byte)
            idx = next
        }
        return data
    }
}
