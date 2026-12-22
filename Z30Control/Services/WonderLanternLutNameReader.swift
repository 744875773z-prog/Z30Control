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
    public var responseCode: UInt16? = nil
    public var payloadBytes: Int = 0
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
    private var readingStartedAt: Date?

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
        if isReading {
            // v1.0.52 防卡死：读取超过 45 秒还没结束视为挂死，强制复位后重新读，
            // 绝不让 isReading 永久为 true 把绿色按钮锁死。
            if let started = readingStartedAt, Date().timeIntervalSince(started) > 45 {
                isReading = false
                progressText = ""
                UsbCameraManager.shared.resumeLiveViewFetching()
            } else {
                return
            }
        }
        guard UsbCameraManager.shared.isUsbConnected else {
            completion((1...16).map {
                LutSlotNameResult(index: $0, state: .failed, name: nil, detail: "未连接相机（USB）")
            })
            return
        }
        isReading = true
        readingStartedAt = Date()
        progressText = "正在读取槽位名字 0/16…"
        UsbCameraManager.shared.pauseLiveViewFetching()
        var results: [LutSlotNameResult] = []

        func step(_ slot: Int) {
            if slot > 16 {
                DispatchQueue.main.async {
                    self.isReading = false
                    self.readingStartedAt = nil
                    self.progressText = ""
                    UsbCameraManager.shared.resumeLiveViewFetching()
                    completion(results)
                }
                return
            }
            DispatchQueue.main.async {
                self.progressText = "正在读取槽位名字 \(slot - 1)/16…"
            }
            sendRead(slot: slot, attempt: 0) { payload, code, diag in
                let result: LutSlotNameResult
                if code == 0x2001, let payload = payload, let name = Self.parseName(header: payload) {
                    result = LutSlotNameResult(index: slot, state: .named, name: name, detail: diag, responseCode: code, payloadBytes: payload.count)
                } else if code == 0x201D {
                    result = LutSlotNameResult(index: slot, state: .needsPatch, name: nil,
                                               detail: "旧 WL.PATCH 没有槽位读取目标，需更新 ptp2 补丁", responseCode: code, payloadBytes: payload?.count ?? 0)
                } else if code == 0x2002 {
                    result = LutSlotNameResult(index: slot, state: .empty, name: nil, detail: diag, responseCode: code, payloadBytes: payload?.count ?? 0)
                } else if code == 0x2001 {
                    result = LutSlotNameResult(index: slot, state: .failed, name: nil,
                                               detail: "文件头解析失败（\(payload?.count ?? 0) 字节）", responseCode: code, payloadBytes: payload?.count ?? 0)
                } else {
                    result = LutSlotNameResult(index: slot, state: .failed, name: nil, detail: diag, responseCode: code, payloadBytes: payload?.count ?? 0)
                }
                results.append(result)
                // v1.0.52：单槽超时（无响应码）说明 PTP 通道已挂（上传后相机忙时常见），
                // 立刻中止整轮并复位，别让 16 槽逐个等 8 秒把按钮锁两分钟。
                if code == nil {
                    for rest in (slot + 1)..<17 {
                        results.append(LutSlotNameResult(index: rest, state: .failed, name: nil,
                                                         detail: "前一槽读取超时，已中止本轮，请再点一次「读取槽位名字」"))
                    }
                    step(17)
                // 旧补丁：第一个槽就 0x201D，后面不用再逐个问。
                } else if result.state == .needsPatch {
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

    /// 单槽读取：DeviceBusy(0x2019) 隔 0.6s 重试一次；8 秒无回调按超时失败，
    /// 绝不让整轮读取静默挂死（迟到回调直接丢弃）。
    private func sendRead(slot: Int, attempt: Int,
                          done: @escaping (Data?, UInt16?, String) -> Void) {
        var finished = false
        let lock = NSLock()
        func finish(_ payload: Data?, _ code: UInt16?, _ diag: String) {
            lock.lock(); let first = !finished; finished = true; lock.unlock()
            guard first else { return }
            if code == 0x2019 && attempt == 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                    self?.sendRead(slot: slot, attempt: 1, done: done)
                }
                return
            }
            done(payload, code, diag)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
            finish(nil, nil, "0x9FF6 超时（8 秒无响应）")
        }
        UsbCameraManager.shared.sendRawPTPCommand(
            opCode: Self.readFileOpCode,
            params: [Self.readId(forSlot: slot), 0, Self.headerBytes],
            outData: nil
        ) { payload, code, _, diag in
            finish(payload, code, diag)
        }
    }

    /// 一行汇总：成功 x/16，首个错误码。
    public static func summary(_ results: [LutSlotNameResult]) -> String {
        let ok = results.filter { $0.state == .named }.count
        var text = "槽位名字读取完成：成功 \(ok)/16"
        if let bad = results.first(where: { $0.state == .failed || $0.state == .needsPatch }) {
            let codeText = bad.responseCode.map { String(format: "0x%04X", $0) } ?? "无响应码"
            text += "，首个失败 LUT\(String(format: "%02d", bad.index))（\(codeText)）"
        }
        return text
    }

    /// 可复制详情：每槽响应码/字节数/名字或错误。
    public static func report(_ results: [LutSlotNameResult]) -> String {
        var lines = [summary(results)]
        for r in results {
            let codeText = r.responseCode.map { String(format: "0x%04X", $0) } ?? "无"
            lines.append("LUT\(String(format: "%02d", r.index)) readId=\(readId(forSlot: r.index)) 响应=\(codeText) 字节=\(r.payloadBytes) 状态=\(r.state.rawValue) \(r.name ?? r.detail)")
        }
        return lines.joined(separator: "\n")
    }
}
