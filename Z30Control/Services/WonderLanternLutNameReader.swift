//
//  WonderLanternLutNameReader.swift
//  Z30Control
//
//  通过 Wonder Lantern ptp_xfer 0x9FF6 ReadFile(file_id, offset, max_len)
//  只读每个照片 LUT 槽位 .YF4 的前 80 字节文件头，解析显示名。
//
//  .YF4 文件头（host/photo_lut.py 与卡上 16 个真文件实测一致）：
//    +0  'ZYF4' magic；+4 version；+8 header bytes；+12 payload bytes
//    +16 sha256(32B)；+48 显示名 32 字节 ASCII、NUL 填充（相机菜单同读此处）
//
//  读取白名单（Yuan 卡上 ptp2 自定义 WL.PATCH，research/ptp_xfer.py
//  READ_TARGETS 原有 9 项 id 0..8，末尾追加 lut01..lut16）：
//    read id 9..24 = A:\Z30\LUT\LUT01.YF4 .. LUT16.YF4
//  旧 -ptp 补丁没有这些 id，相机回 0x201D InvalidParameter，
//  据此提示更新 WL.PATCH；文件不存在（空槽）回 0x2002 GeneralError。
//

import Foundation

public enum LutSlotReadState: String, Codable {
    case named       // 读到名字
    case empty       // 相机回 0x2002：文件不存在，空槽
    case failed      // 其他失败
    case needsPatch  // 0x201D：旧补丁无此 read id
}

public struct LutSlotNameResult {
    public var index: Int
    public var state: LutSlotReadState
    public var name: String?
    public var detail: String
}

public final class WonderLanternLutNameReader: ObservableObject {
    public static let shared = WonderLanternLutNameReader()

    public static let readFileOpCode: UInt16 = 0x9FF6
    /// ptp2 补丁 READ_TARGETS 中 lut01 的 id；lut16 = 24。
    public static let firstLutReadId: UInt32 = 9
    /// 只读文件头：magic(4)+version/hdr/payload(12)+sha256(32)+名字(32)。
    public static let headerBytes: UInt32 = 80
    public static let nameOffset = 48
    public static let nameBytes = 32

    @Published public private(set) var isReading = false
    @Published public private(set) var progressText = ""

    private init() {}

    public static func readId(forSlot slot: Int) -> UInt32 {
        firstLutReadId + UInt32(slot - 1)
    }

    /// 解析 80 字节文件头里的显示名；magic 不对或名字为空返回 nil。
    public static func parseName(header: Data) -> String? {
        guard header.count >= nameOffset + 1 else { return nil }
        guard header[0] == 0x5A, header[1] == 0x59, header[2] == 0x46, header[3] == 0x34 else { return nil } // ZYF4
        let end = min(header.count, nameOffset + nameBytes)
        var bytes: [UInt8] = []
        for i in nameOffset..<end {
            let b = header[i]
            if b == 0 { break }
            if b >= 0x20 && b < 0x7F { bytes.append(b) }
        }
        let name = String(bytes: bytes, encoding: .ascii)?
            .trimmingCharacters(in: .whitespaces) ?? ""
        return name.isEmpty ? nil : name
    }

    /// 顺序读 16 个槽位名字（PTP 一次一个事务）。completion 在主线程回调。
    public func readAllSlotNames(completion: @escaping ([LutSlotNameResult]) -> Void) {
        guard !isReading else { return }
        guard UsbCameraManager.shared.isUsbConnected else {
            completion((1...16).map {
                LutSlotNameResult(index: $0, state: .failed, name: nil, detail: "未连接相机（USB）")
            })
            return
        }
        isReading = true
        progressText = "正在读取槽位名字 0/16…"
        var results: [LutSlotNameResult] = []

        func step(_ slot: Int) {
            if slot > 16 {
                DispatchQueue.main.async {
                    self.isReading = false
                    self.progressText = ""
                    completion(results)
                }
                return
            }
            DispatchQueue.main.async {
                self.progressText = "正在读取槽位名字 \(slot - 1)/16…"
            }
            UsbCameraManager.shared.sendRawPTPCommand(
                opCode: Self.readFileOpCode,
                params: [Self.readId(forSlot: slot), 0, Self.headerBytes],
                outData: nil
            ) { payload, code, _, diag in
                let result: LutSlotNameResult
                if code == 0x2001, let payload = payload, let name = Self.parseName(header: payload) {
                    result = LutSlotNameResult(index: slot, state: .named, name: name, detail: diag)
                } else if code == 0x201D {
                    result = LutSlotNameResult(index: slot, state: .needsPatch, name: nil,
                                               detail: "旧 WL.PATCH 没有槽位读取目标，需更新 ptp2 补丁")
                } else if code == 0x2002 {
                    result = LutSlotNameResult(index: slot, state: .empty, name: nil, detail: diag)
                } else if code == 0x2001 {
                    result = LutSlotNameResult(index: slot, state: .failed, name: nil,
                                               detail: "文件头解析失败（\(payload?.count ?? 0) 字节）")
                } else {
                    result = LutSlotNameResult(index: slot, state: .failed, name: nil, detail: diag)
                }
                results.append(result)
                // 旧补丁：第一个槽就 0x201D，后面不用再逐个问。
                if result.state == .needsPatch {
                    for rest in (slot + 1)..<17 {
                        results.append(LutSlotNameResult(index: rest, state: .needsPatch, name: nil,
                                                         detail: result.detail))
                    }
                    step(17)
                } else {
                    step(slot + 1)
                }
            }
        }
        step(1)
    }
}
