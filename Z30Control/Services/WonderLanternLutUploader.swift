//
//  WonderLanternLutUploader.swift
//  Z30Control
//
//  通过 Wonder Lantern Z30 私有 ptp_xfer 通道（0x9FF2..0x9FF5）经 USB 直连
//  将 .YF4 照片 LUT（以及可选的 WL.PATCH）流式上传到相机 SD 卡。
//
//  协议约定（Yuan 卡上自定义 -ptp WL.PATCH，相机端 ptp_xfer.py 已追加
//  lut01..lut16 写入目标，与本文件严格一致）：
//    target_id: 0 = Z30/WL.PATCH, 1 = EG209020.BIN, 7..22 = lut01..lut16
//  警告：原版 WL.PATCH 白名单无 LUT 目标，id 7/8 分别是 test-pat/wl-skip，
//  在原版补丁上发 LUT 上传会误写，切勿使用。
//    MAX_FILE_SIZE: 65 MiB (68,157,440 字节，容纳 64 MiB + 1 KiB 的 .YF4)
//    0x9FF2 BeginWrite(target_id, total_size, expected_crc32) [无数据]
//    0x9FF3 WriteChunk(offset) [主机 -> 相机]
//    0x9FF4 CommitWrite() [无数据，校验通过后删除旧文件并原子改名]
//    0x9FF5 AbortWrite()  [无数据，取消并删除临时文件]
//
//  内存优化：全程使用 FileHandle 按 512 KiB 流式读取与计算 CRC-32，
//  不在内存中同时持有整份 64 MiB 文件，兼容 iPad mini 5 等小内存设备。
//

import Foundation

public enum WonderLanternUploadError: LocalizedError {
    case notUsbConnected
    case invalidSlot(Int)
    case emptyFile
    case fileTooLarge(Int)
    case notYf4File(String)
    case cameraNotPatched(String)
    case cancelled
    case ptpFailed(stage: String, code: UInt16?, detail: String)

    public var errorDescription: String? {
        switch self {
        case .notUsbConnected:
            return "请先用 USB 线连接尼康 Z30。"
        case .invalidSlot(let s):
            return "无效槽位：\(s)（只支持 01–16）。"
        case .emptyFile:
            return "文件为空，无法上传。"
        case .fileTooLarge(let n):
            return "文件过大（\(n) 字节），超过 65 MiB 上限。"
        case .notYf4File(let name):
            return "相机只识别转换后的 .YF4 文件，当前文件是：\(name)。"
        case .cameraNotPatched(let detail):
            return "相机未开启 Wonder Lantern ptp-xfer 通道（\(detail)）。请把带 --ptp-xfer 的 WL.PATCH 放到 SD 卡 Z30/ 目录后重启相机。"
        case .cancelled:
            return "已取消上传，相机临时文件已清理。"
        case .ptpFailed(let stage, let code, let detail):
            let codeText = code.map { String(format: "0x%04X", $0) } ?? "无回执"
            return "\(stage)失败（\(codeText)）：\(detail)"
        }
    }
}

public final class WonderLanternLutUploader: ObservableObject {
    public static let shared = WonderLanternLutUploader()

    /// 与 Yuan 自定义 -ptp WL.PATCH 的 ptp_xfer.py 对应：wl-patch = 0, lut01 = 7 ... lut16 = 22
    public static let wlPatchTargetId: UInt32 = 0
    public static let firstLutTargetId: UInt32 = 7
    public static let maxFileSize: Int = 65 * 1024 * 1024
    /// 单块 512 KiB：兼顾 USB 吞吐与 iOS ImageCaptureCore 内存安全
    public static let chunkSize: Int = 512 * 1024

    @Published public private(set) var isUploading = false
    @Published public private(set) var progressValue: Double = 0
    @Published public private(set) var statusText: String = ""

    private let cancelLock = NSLock()
    private var cancelRequested = false
    private let workQueue = DispatchQueue(label: "com.z30control.wl-lut-upload", qos: .userInitiated)

    private init() {}

    public func cancel() {
        setCancelRequested(true)
    }

    private func setCancelRequested(_ value: Bool) {
        cancelLock.lock()
        cancelRequested = value
        cancelLock.unlock()
    }

    private func isCancelRequested() -> Bool {
        cancelLock.lock()
        defer { cancelLock.unlock() }
        return cancelRequested
    }

    // MARK: - CRC-32（支持内存 Data 与流式更新）

    public static func crc32(_ data: Data) -> UInt32 {
        return crc32Update(crc: 0xFFFF_FFFF, chunk: data) ^ 0xFFFF_FFFF
    }

    private static func crc32Update(crc initial: UInt32, chunk: Data) -> UInt32 {
        var crc = initial
        chunk.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            for b in bytes {
                let idx = Int((crc ^ UInt32(b)) & 0xFF)
                crc = (crc >> 8) ^ crcTable[idx]
            }
        }
        return crc
    }

    private static let crcTable: [UInt32] = {
        (0..<256).map { i -> UInt32 in
            var c = UInt32(i)
            for _ in 0..<8 {
                if (c & 1) != 0 {
                    c = 0xEDB8_8320 ^ (c >> 1)
                } else {
                    c >>= 1
                }
            }
            return c
        }
    }()

    /// 流式计算文件大小与 IEEE 802.3 CRC-32（峰值内存仅 chunkSize = 512 KiB）
    private static func streamFileCrc32(url: URL) throws -> (size: Int, crc: UInt32) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var crc: UInt32 = 0xFFFF_FFFF
        var total = 0
        while true {
            let chunk: Data = autoreleasepool {
                handle.readData(ofLength: chunkSize)
            }
            if chunk.isEmpty { break }
            total += chunk.count
            if total > maxFileSize {
                throw WonderLanternUploadError.fileTooLarge(total)
            }
            crc = crc32Update(crc: crc, chunk: chunk)
        }
        return (total, crc ^ 0xFFFF_FFFF)
    }

    // MARK: - 公开上传入口

    /// 将本地 .YF4 文件经 USB 流式上传到相机 Z30/LUT/LUT01..16.YF4
    public func uploadYf4(
        fileURL: URL,
        slot: Int,
        onProgress: @escaping (Double, String) -> Void,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        guard (1...16).contains(slot) else {
            completion(.failure(WonderLanternUploadError.invalidSlot(slot)))
            return
        }
        guard fileURL.pathExtension.uppercased() == "YF4" else {
            completion(.failure(WonderLanternUploadError.notYf4File(fileURL.lastPathComponent)))
            return
        }
        let targetId = Self.firstLutTargetId + UInt32(slot - 1)
        let slotName = String(format: "LUT%02d.YF4", slot)
        streamUpload(
            fileURL: fileURL,
            targetId: targetId,
            remoteLabel: slotName,
            displayName: fileURL.lastPathComponent,
            onProgress: onProgress,
            completion: completion
        )
    }

    /// 进阶：将新的 WL.PATCH 经 USB 流式更新到相机 Z30/WL.PATCH（重启生效）
    public func uploadWlPatch(
        fileURL: URL,
        onProgress: @escaping (Double, String) -> Void,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        streamUpload(
            fileURL: fileURL,
            targetId: Self.wlPatchTargetId,
            remoteLabel: "Z30/WL.PATCH",
            displayName: fileURL.lastPathComponent,
            onProgress: onProgress,
            completion: completion
        )
    }

    // MARK: - 流式传输状态机

    private func streamUpload(
        fileURL: URL,
        targetId: UInt32,
        remoteLabel: String,
        displayName: String,
        onProgress: @escaping (Double, String) -> Void,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        let usb = UsbCameraManager.shared
        guard usb.isUsbConnected else {
            completion(.failure(WonderLanternUploadError.notUsbConnected))
            return
        }

        setCancelRequested(false)
        DispatchQueue.main.async {
            self.isUploading = true
            self.progressValue = 0
            self.statusText = "正在流式计算 CRC-32 校验…"
            onProgress(0, self.statusText)
        }

        workQueue.async { [weak self] in
            guard let self = self else { return }

            let total: Int
            let crc: UInt32
            do {
                let info = try Self.streamFileCrc32(url: fileURL)
                total = info.size
                crc = info.crc
            } catch let err as WonderLanternUploadError {
                DispatchQueue.main.async {
                    self.isUploading = false
                    self.statusText = err.localizedDescription
                    completion(.failure(err))
                }
                return
            } catch {
                let wrapped = WonderLanternUploadError.ptpFailed(stage: "读取文件", code: nil, detail: error.localizedDescription)
                DispatchQueue.main.async {
                    self.isUploading = false
                    self.statusText = wrapped.localizedDescription
                    completion(.failure(wrapped))
                }
                return
            }

            guard total > 0 else {
                let err = WonderLanternUploadError.emptyFile
                DispatchQueue.main.async {
                    self.isUploading = false
                    self.statusText = err.localizedDescription
                    completion(.failure(err))
                }
                return
            }

            let readHandle: FileHandle
            do {
                readHandle = try FileHandle(forReadingFrom: fileURL)
            } catch {
                let wrapped = WonderLanternUploadError.ptpFailed(stage: "打开文件", code: nil, detail: error.localizedDescription)
                DispatchQueue.main.async {
                    self.isUploading = false
                    self.statusText = wrapped.localizedDescription
                    completion(.failure(wrapped))
                }
                return
            }

            DispatchQueue.main.async {
                usb.pauseLiveViewFetching()
                self.statusText = "正在通知相机准备写入 \(remoteLabel)…"
                onProgress(0.01, self.statusText)
            }

            // v1.0.52：finish 只执行一次，任何阶段超时/迟到回调都不会重复收尾，
            // isUploading 在所有出口（成功/失败/取消/超时）必复位。
            var finishedOnce = false
            let finishLock = NSLock()
            let finish: (Result<String, Error>) -> Void = { result in
                finishLock.lock()
                let first = !finishedOnce
                finishedOnce = true
                finishLock.unlock()
                guard first else { return }
                try? readHandle.close()
                DispatchQueue.main.async {
                    usb.resumeLiveViewFetching()
                    self.isUploading = false
                    switch result {
                    case .success(let msg):
                        self.progressValue = 1.0
                        self.statusText = msg
                    case .failure(let err):
                        self.statusText = err.localizedDescription
                    }
                    completion(result)
                }
            }

            // 带超时的 PTP 发送：回调永不回来时按超时失败收尾，isUploading 不卡死。
            func sendTimed(opCode: UInt16, params: [UInt32], outData: Data?, timeout: TimeInterval,
                           stage: String, done: @escaping (UInt16?, String) -> Void) {
                var doneOnce = false
                let lock = NSLock()
                func fire(_ code: UInt16?, _ detail: String) {
                    lock.lock(); let first = !doneOnce; doneOnce = true; lock.unlock()
                    if first { done(code, detail) }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
                    fire(nil, "\(stage) 超时（\(Int(timeout)) 秒无响应）")
                }
                usb.sendRawPTPCommand(opCode: opCode, params: params, outData: outData) { _, code, _, detail in
                    fire(code, detail)
                }
            }
            func abortThenFinish(_ error: Error) {
                sendTimed(opCode: PtpOperationCode.wlAbortWrite.rawValue, params: [], outData: nil,
                          timeout: 10, stage: "AbortWrite(0x9FF5)") { _, _ in
                    finish(.failure(error))
                }
            }

            // 1) 0x9FF2 BeginWrite(target_id, total_size, expected_crc32)
            sendTimed(opCode: PtpOperationCode.wlBeginWrite.rawValue,
                      params: [targetId, UInt32(total), crc], outData: nil,
                      timeout: 15, stage: "BeginWrite(0x9FF2)") { code, detail in
                guard code == PtpResponseCode.ok.rawValue else {
                    if code == PtpResponseCode.operationNotSupported.rawValue {
                        finish(.failure(WonderLanternUploadError.cameraNotPatched("0x2005 OperationNotSupported")))
                    } else {
                        finish(.failure(WonderLanternUploadError.ptpFailed(stage: "BeginWrite(0x9FF2)", code: code, detail: detail)))
                    }
                    return
                }

                // 2) 0x9FF3 WriteChunk(offset) 流式分块上传（峰值内存 512 KiB）
                let startTime = CFAbsoluteTimeGetCurrent()
                func sendNextChunk(offset: Int) {
                    if self.isCancelRequested() {
                        abortThenFinish(WonderLanternUploadError.cancelled)
                        return
                    }

                    if offset >= total {
                        // 3) 0x9FF4 CommitWrite()
                        DispatchQueue.main.async {
                            self.statusText = "传输完成，等待相机校验并落地 \(remoteLabel)…"
                            onProgress(0.99, self.statusText)
                        }
                        sendTimed(opCode: PtpOperationCode.wlCommitWrite.rawValue, params: [], outData: nil,
                                  timeout: 60, stage: "CommitWrite(0x9FF4)") { commitCode, commitDetail in
                            if commitCode == PtpResponseCode.ok.rawValue {
                                let elapsed = max(0.1, CFAbsoluteTimeGetCurrent() - startTime)
                                let mb = Double(total) / 1024 / 1024
                                let speed = mb / elapsed
                                finish(.success(String(format: "已上传 %@ → %@（%.1f MB，%.1f MB/s，校验通过）", displayName, remoteLabel, mb, speed)))
                            } else {
                                abortThenFinish(WonderLanternUploadError.ptpFailed(stage: "CommitWrite(0x9FF4)", code: commitCode, detail: commitDetail))
                            }
                        }
                        return
                    }

                    let toRead = min(Self.chunkSize, total - offset)
                    let chunk: Data = autoreleasepool {
                        readHandle.readData(ofLength: toRead)
                    }
                    guard !chunk.isEmpty else {
                        abortThenFinish(WonderLanternUploadError.ptpFailed(stage: "读取分块", code: nil, detail: "文件读取提前结束"))
                        return
                    }

                    let end = offset + chunk.count
                    let pct = Double(end) / Double(total)
                    let elapsed = max(0.05, CFAbsoluteTimeGetCurrent() - startTime)
                    let sentMB = Double(end) / 1024 / 1024
                    let totalMB = Double(total) / 1024 / 1024
                    let speed = sentMB / elapsed

                    sendTimed(opCode: PtpOperationCode.wlWriteChunk.rawValue, params: [UInt32(offset)],
                              outData: chunk, timeout: 30, stage: "WriteChunk(0x9FF3)") { chunkCode, chunkDetail in
                        guard chunkCode == PtpResponseCode.ok.rawValue else {
                            abortThenFinish(WonderLanternUploadError.ptpFailed(stage: "WriteChunk(0x9FF3)", code: chunkCode, detail: chunkDetail))
                            return
                        }
                        DispatchQueue.main.async {
                            self.progressValue = pct * 0.98
                            self.statusText = String(format: "正在上传 %@：%.1f / %.1f MB（%.1f MB/s）", remoteLabel, sentMB, totalMB, speed)
                            onProgress(self.progressValue, self.statusText)
                        }
                        sendNextChunk(offset: end)
                    }
                }

                sendNextChunk(offset: 0)
            }
        }
    }
}
