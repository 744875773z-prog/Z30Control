import SwiftUI
import UIKit
import UniformTypeIdentifiers

public struct LutSlotRecord: Codable, Identifiable {
    public var id: String { "\(kind)-\(index)" }
    public var kind: String
    public var index: Int
    public var name: String
    public var fileName: String?
    public var fileSize: Int64?
    /// v1.0.52：已成功上传到相机的本机文件名。与 fileName 相同则不再提示「待上传」。
    public var uploadedFileName: String?
}

/// v1.0.52：上传 commit 成功后通知 LUT 主页自动重读槽位名字（userInfo["slot"] = 槽位号）。
extension Notification.Name {
    static let lutUploadDidFinish = Notification.Name("Z30Control.lutUploadDidFinish")
}

/// 上次从相机只读扫描到的 LUT 槽位（与本机导入记录分开存，互不覆盖）。
public struct LutCameraScan: Codable {
    public var photoFiles: [String: String] = [:]   // "1"..."16" -> LUT01.YF4
    public var cloudFiles: [String: String] = [:]   // "1"..."16" -> B01.YF4
    public var objectCount: Int = 0
    public var transport: String = ""
    public var scannedAt: Date = Date()
    public var deepReport: String?
    /// ptp-xfer 读回的槽位名字（"1"..."16" -> 显示名），与探针结果分开存。
    public var photoNames: [String: String]?
    /// 每槽读取状态 rawValue（named/empty/failed/needsPatch）。
    public var photoNameStates: [String: String]?
    public var namesReadAt: Date?
    /// PTP 有没有露出任何 .YF4；没露时槽位是“未知”，不能报空槽位。
    public var ptpVisible: Bool { !photoFiles.isEmpty || !cloudFiles.isEmpty }
}

public final class LutLibraryStore: ObservableObject {
    public static let shared = LutLibraryStore()
    @Published public var photoSlots: [LutSlotRecord] = []
    @Published public var cloudSlots: [LutSlotRecord] = []
    @Published public var lastCameraScan: LutCameraScan?
    /// v1.0.51 备用导入通道：从「文件」App 共享/打开进来的 .YF4 先落到
    /// Documents/InboxImports，槽位详情里点「导入已接收文件」即可，不依赖文件选择器。
    @Published public var pendingImportName: String?

    private init() { load(); loadCameraScan(); refreshPendingImport() }

    public var inboxDir: URL {
        let dir = documents.appendingPathComponent("InboxImports", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    public var pendingImportURL: URL? {
        guard let name = pendingImportName else { return nil }
        return inboxDir.appendingPathComponent(name)
    }
    public func refreshPendingImport() {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: inboxDir.path)) ?? []
        pendingImportName = files.filter { ["YF4", "CUBE", "NP3"].contains(($0 as NSString).pathExtension.uppercased()) }.sorted().first
    }
    /// onOpenURL 入口：把外部打开的文件拷进 InboxImports（64MB 后台拷贝，不卡主线程）。
    public func receiveExternalFile(_ url: URL) {
        let ext = url.pathExtension.uppercased()
        guard ["YF4", "CUBE", "NP3"].contains(ext) else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        let dest = inboxDir.appendingPathComponent(url.lastPathComponent)
        DispatchQueue.global(qos: .userInitiated).async {
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                if FileManager.default.fileExists(atPath: dest.path) { try FileManager.default.removeItem(at: dest) }
                try FileManager.default.copyItem(at: url, to: dest)
                DispatchQueue.main.async { self.pendingImportName = dest.lastPathComponent }
            } catch {
                DispatchQueue.main.async { self.refreshPendingImport() }
            }
        }
    }
    public func clearPendingImport() {
        if let url = pendingImportURL { try? FileManager.default.removeItem(at: url) }
        refreshPendingImport()
    }

    private var documents: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }
    public var libraryDir: URL {
        let dir = documents.appendingPathComponent("LUTLibrary", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    private var storeURL: URL { libraryDir.appendingPathComponent("slots.json") }
    private var scanURL: URL { libraryDir.appendingPathComponent("camera-scan.json") }

    private func loadCameraScan() {
        guard let data = try? Data(contentsOf: scanURL) else { return }
        lastCameraScan = try? JSONDecoder().decode(LutCameraScan.self, from: data)
    }

    /// 把一次探针结果解析成相机槽位状态并持久化。只认 LUT01–16 / LUT1–9 与 B01–16 / B1–9，
    /// 不认 C1–9，避免和机身滤镜槽位混淆。本机导入记录不在这里动。
    public func applyCameraScan(_ result: LutProbeResult) {
        var scan = LutCameraScan(objectCount: result.objectCount, transport: result.transport, scannedAt: Date(), deepReport: result.deepReport.isEmpty ? nil : result.deepReport)
        for name in result.filenames {
            let base = (name as NSString).lastPathComponent.uppercased()
            if let index = Self.slotIndex(base, prefix: "LUT") {
                scan.photoFiles[String(index)] = base
            } else if let index = Self.slotIndex(base, prefix: "B") {
                scan.cloudFiles[String(index)] = base
            }
        }
        // 探针不覆盖已读回的槽位名字。
        scan.photoNames = lastCameraScan?.photoNames
        scan.photoNameStates = lastCameraScan?.photoNameStates
        scan.namesReadAt = lastCameraScan?.namesReadAt
        lastCameraScan = scan
        if let data = try? JSONEncoder().encode(scan) { try? data.write(to: scanURL) }
    }

    /// 保存 ptp-xfer 读回的 16 个槽位名字/状态，带读取时间，断开后仍显示上次结果。
    public func applySlotNames(_ results: [LutSlotNameResult]) {
        var scan = lastCameraScan ?? LutCameraScan()
        var names: [String: String] = [:]
        var states: [String: String] = [:]
        for r in results {
            states[String(r.index)] = r.state.rawValue
            if let name = r.name { names[String(r.index)] = name }
        }
        scan.photoNames = names
        scan.photoNameStates = states
        scan.namesReadAt = Date()
        lastCameraScan = scan
        if let data = try? JSONEncoder().encode(scan) { try? data.write(to: scanURL) }
    }

    private static func slotIndex(_ base: String, prefix: String) -> Int? {
        guard base.hasPrefix(prefix), base.hasSuffix(".YF4") else { return nil }
        let digits = String(base.dropFirst(prefix.count).dropLast(4))
        guard !digits.isEmpty, digits.count <= 2, digits.allSatisfy({ $0.isNumber }),
              let value = Int(digits), (1...16).contains(value) else { return nil }
        // LUT01 与 LUT1 都认；LUT001 这种三位不认。
        if digits.count == 2 && digits.hasPrefix("0") && value > 9 { return nil }
        return value
    }

    private func defaults(kind: String) -> [LutSlotRecord] {
        (1...16).map { LutSlotRecord(kind: kind, index: $0, name: "", fileName: nil, fileSize: nil) }
    }
    private func load() {
        photoSlots = defaults(kind: "photo")
        cloudSlots = defaults(kind: "cloud")
        guard let data = try? Data(contentsOf: storeURL),
              let decoded = try? JSONDecoder().decode([LutSlotRecord].self, from: data) else { return }
        for record in decoded {
            if record.kind == "photo", (1...16).contains(record.index) { photoSlots[record.index - 1] = record }
            if record.kind == "cloud", (1...16).contains(record.index) { cloudSlots[record.index - 1] = record }
        }
    }
    public func save() {
        let all = photoSlots + cloudSlots
        if let data = try? JSONEncoder().encode(all) { try? data.write(to: storeURL) }
    }
    public func update(_ record: LutSlotRecord) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { self.update(record) }
            return
        }
        if record.kind == "photo" { photoSlots[record.index - 1] = record }
        else { cloudSlots[record.index - 1] = record }
        save()
    }
    /// v1.0.52：上传成功后记下已上传文件名，主页不再把该槽标为「待上传」。
    public func markUploaded(kind: String, index: Int, fileName: String?) {
        var record = kind == "photo" ? photoSlots[index - 1] : cloudSlots[index - 1]
        record.uploadedFileName = fileName
        update(record)
    }
    @discardableResult
    public func importFile(from url: URL, kind: String, index: Int, displayName: String? = nil) -> Bool {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let prefix = kind == "photo" ? String(format: "LUT%02d", index) : String(format: "B%02d", index)
        let stored = prefix + "_" + url.lastPathComponent
        let dest = libraryDir.appendingPathComponent(stored)
        do {
            if FileManager.default.fileExists(atPath: dest.path) { try FileManager.default.removeItem(at: dest) }
            try FileManager.default.copyItem(at: url, to: dest)
        } catch { return false }
        let size = (try? FileManager.default.attributesOfItem(atPath: dest.path)[.size] as? NSNumber)?.int64Value ?? 0
        var record = kind == "photo" ? photoSlots[index - 1] : cloudSlots[index - 1]
        record.fileName = stored
        record.uploadedFileName = nil
        record.fileSize = size
        record.name = displayName ?? (url.lastPathComponent as NSString).deletingPathExtension
        update(record)
        return true
    }
    @discardableResult
    public func importData(_ data: Data, fileName: String, kind: String, index: Int, displayName: String? = nil) -> Bool {
        let prefix = kind == "photo" ? String(format: "LUT%02d", index) : String(format: "B%02d", index)
        let ext = (fileName as NSString).pathExtension
        let stored = prefix + "_" + fileName
        let dest = libraryDir.appendingPathComponent(stored)
        do { try data.write(to: dest) } catch { return false }
        var record = kind == "photo" ? photoSlots[index - 1] : cloudSlots[index - 1]
        record.fileName = stored
        record.uploadedFileName = nil
        record.fileSize = Int64(data.count)
        record.name = displayName ?? (fileName as NSString).deletingPathExtension
        _ = ext
        update(record)
        return true
    }
}

private struct CloudRecipe: Identifiable {
    let path: String
    let size: Int
    var id: String { path }
    var name: String { ((path as NSString).lastPathComponent as NSString).deletingPathExtension }
    var group: String { (path as NSString).deletingLastPathComponent }
}

public struct LutCenterView: View {
    @ObservedObject var store = LutLibraryStore.shared
    @ObservedObject var connection = CameraConnectionService.shared
    @ObservedObject var usb = UsbCameraManager.shared
    @ObservedObject var nameReader = WonderLanternLutNameReader.shared
    @State private var segment = 0
    @State private var scanIsLive = false
    @State private var probeError: String?
    @State private var autoProbeArmed = true
    @State private var selectedSlot: LutSlotRecord?
    @State private var showPictCtrl = false
    @State private var probeRunning = false
    @State private var message: String?
    @State private var recipes: [CloudRecipe] = []
    @State private var recipesLoading = false
    @State private var recipeError: String?
    @State private var search = ""
    @State private var targetCloudSlot = 1
    @State private var downloadingPath: String?
    @State private var probeReport: String = ""
    @State private var showProbeDetail = false
    @State private var copiedReport = false
    @State private var writeRunning = false
    @State private var writeProgress: String = ""
    @State private var showWriteConfirm = false
    @State private var writeReport: String = ""
    @State private var showWriteDetail = false
    @State private var copiedWriteReport = false
    @State private var namesLive = false
    @State private var autoNamesArmed = true
    @State private var pendingNamesRead = false
    @State private var namesSummary = ""
    @State private var namesReport = ""
    @State private var showNamesDetail = false
    @State private var copiedNamesReport = false
    @State private var probeGeneration = 0
    @State private var writeGeneration = 0
    @State private var installPreset: BuiltinLutPreset?
    private let builtinPresets = CubeToYf4Converter.shared.loadPresets()


    public init() {}

    public var body: some View {
        NavigationView {
            VStack(spacing: 12) {
                Picker("LUT", selection: $segment) {
                    Text("照片 LUT").tag(0)
                    Text("下载库").tag(1)
                }
                .pickerStyle(SegmentedPickerStyle())
                .padding(.horizontal, 18).padding(.top, 10)

                cameraStatusCard
                    .padding(.horizontal, 18)

                if let pending = store.pendingImportName {
                    Text("已收到文件 \(pending)，点任意槽位进去，点「导入已接收文件」。")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(NikonTheme.accentBlue)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(NikonTheme.accentBlueLight)
                        .cornerRadius(10)
                        .padding(.horizontal, 18)
                }

                if segment == 0 {
                    slotGrid(kind: "photo", slots: store.photoSlots)
                } else {
                    downloadLibrary
                }
            }
            .background(NikonTheme.bgPure.ignoresSafeArea())
            .navigationTitle("LUT")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("C1–C9") { showPictCtrl = true }
                }
            }
            .sheet(isPresented: $showPictCtrl) { PictCtrlView() }
            .sheet(isPresented: $showProbeDetail) { probeDetailSheet }
            .sheet(isPresented: $showWriteDetail) { writeDetailSheet }
            .sheet(isPresented: $showNamesDetail) { namesDetailSheet }
            .actionSheet(isPresented: $showWriteConfirm) {
                ActionSheet(
                    title: Text("写入测试（可逆）"),
                    message: Text("将通过 USB 分三阶段上传唯一命名的 64 字节测试文件（ZWLTEST1.TXT、ZWLTEST2.TXT、WLTEST99.YF4），逐个读回校验，只删除本测试创建并核对过名字的对象。不会碰现有照片和 LUT，永不删除 Z30/LUT 文件夹。任一阶段失败即停，并清理残留测试对象。"),
                    buttons: [
                        .destructive(Text("开始写入测试")) { runWriteTest() },
                        .cancel(Text("取消"))
                    ])
            }
            .sheet(item: $selectedSlot) { slot in
                LutSlotDetailView(slot: slot)
            }
            .sheet(item: $installPreset) { preset in
                PresetInstallView(preset: preset)
            }
            .onAppear {
                if probeReport.isEmpty { probeReport = store.lastCameraScan?.deepReport ?? "" }
                scanIsLive = false
                namesLive = false
                autoProbeArmed = true
                autoNamesArmed = true
                autoReadNamesIfConnected()
            }
            .onDisappear { autoProbeArmed = true }
            .onReceive(connection.$isConnected) { connected in
                if connected { autoProbeIfConnected() } else { autoProbeArmed = true; scanIsLive = false }
            }
            .onReceive(NotificationCenter.default.publisher(for: .lutUploadDidFinish)) { note in
                // v1.0.52：上传成功后自动重读 16 个槽位名字，卡片/缓存时间戳随之刷新，
                // 不再停在上传前的旧名字（如 Night Scenery）。
                let slot = note.userInfo?["slot"] as? Int
                runReadNames(afterUploadSlot: slot)
            }
            .onReceive(usb.$isUsbConnected) { connected in
                if connected { autoReadNamesIfConnected() } else { autoProbeArmed = true; autoNamesArmed = true; scanIsLive = false; namesLive = false }
            }
        }
    }

    private var isCameraConnected: Bool { usb.isUsbConnected || connection.isConnected }
    private var transportLabel: String { usb.isUsbConnected ? "USB" : "Wi-Fi" }

    private var statusTitle: String {
        if nameReader.isReading { return nameReader.progressText }
        if probeRunning { return "正在读取相机 LUT…" }
        if let probeError = probeError { return "读取失败：\(probeError)" }
        if isCameraConnected {
            if scanIsLive, let scan = store.lastCameraScan {
                if scan.ptpVisible {
                    return "读取完成：照片 LUT \(scan.photoFiles.count)/16"
                }
                return "已连接 \(transportLabel)，标准 PTP 枚举没露 Z30 文件夹（唯一句柄 \(scan.objectCount) 个，点探针详情）"
            }
            return "已连接 \(transportLabel)，点右边读取相机 LUT"
        }
        if let scan = store.lastCameraScan {
            return "未连接相机，显示的是本机记录（上次读取 \(Self.timeText(scan.scannedAt))：照片 LUT \(scan.photoFiles.count)/16）"
        }
        return "未连接相机，显示的是本机记录"
    }

    private static func timeText(_ date: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "MM-dd HH:mm"; return f.string(from: date)
    }

    /// 首屏状态卡：连接状态 + 读取按钮 + 写入测试按钮，不用滚到槽位下面才找得到。
    private var cameraStatusCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: isCameraConnected ? "camera.fill" : "camera")
                    .foregroundColor(isCameraConnected ? NikonTheme.readyGreen : NikonTheme.textTertiary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(writeRunning ? writeProgress : statusTitle)
                        .font(.system(size: 13, weight: .bold)).foregroundColor(NikonTheme.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("读取槽位名字走 ptp-xfer 只读文件头（需 ptp2 补丁）；深探针/写入测试见下")
                        .font(.system(size: 11)).foregroundColor(NikonTheme.textTertiary)
                    if !namesSummary.isEmpty {
                        Text(namesSummary)
                            .font(.system(size: 12, weight: .bold)).foregroundColor(NikonTheme.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 14) {
                        if !namesReport.isEmpty {
                            Button("读名字详情") { showNamesDetail = true }
                                .font(.system(size: 12, weight: .bold)).foregroundColor(NikonTheme.readyGreen)
                        }
                        if !probeReport.isEmpty {
                            Button("探针详情") { showProbeDetail = true }
                                .font(.system(size: 12, weight: .bold)).foregroundColor(NikonTheme.accentBlue)
                        }
                        if !writeReport.isEmpty {
                            Button("写入测试详情") { showWriteDetail = true }
                                .font(.system(size: 12, weight: .bold)).foregroundColor(.orange)
                        }
                    }
                }
                Spacer(minLength: 6)
                Button(probeRunning ? "读取中…" : "读取相机 LUT") { runProbe() }
                    .font(.system(size: 14, weight: .bold)).foregroundColor(.white)
                    .padding(.horizontal, 14).frame(height: 40)
                    .background(probeRunning || writeRunning ? NikonTheme.textTertiary : NikonTheme.accentBlue)
                    .cornerRadius(11)
                    .disabled(probeRunning || writeRunning)
            }
            // v1.0.52：绿按钮永远可点——忙时排队+横幅反馈，没连 USB 也给提示，
            // 绝不再出现「点不动」且无任何反应。
            Button(nameReader.isReading ? "读取名字中…（点我排队再读）" : "读取槽位名字") {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                runReadNames()
            }
                .font(.system(size: 14, weight: .bold)).foregroundColor(.white)
                .frame(maxWidth: .infinity).frame(height: 40)
                .background(usb.isUsbConnected ? NikonTheme.readyGreen : NikonTheme.textTertiary)
                .cornerRadius(11)
            Button(writeRunning ? "写入测试进行中…" : "写入测试（可逆）") { showWriteConfirm = true }
                .font(.system(size: 14, weight: .bold))
                .foregroundColor(usb.isUsbConnected && !writeRunning && !probeRunning ? .orange : NikonTheme.textTertiary)
                .frame(maxWidth: .infinity).frame(height: 40)
                .background(Color.orange.opacity(0.12)).cornerRadius(11)
                .overlay(RoundedRectangle(cornerRadius: 11).stroke(Color.orange.opacity(0.5), lineWidth: 1))
                .disabled(!usb.isUsbConnected || writeRunning || probeRunning)
            if !usb.isUsbConnected {
                Text("写入测试需要 USB 连接相机后才能点。")
                    .font(.system(size: 11)).foregroundColor(NikonTheme.textTertiary)
            }
        }
        .padding(12)
        .background(NikonTheme.surfaceCard).cornerRadius(14)
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(NikonTheme.borderDim, lineWidth: 1))
    }

    /// 探针详情：纯文本报告，可复制或截图。TextEditor 在 iOS 14 可用。
    private var probeDetailSheet: some View {
        NavigationView {
            VStack(alignment: .leading, spacing: 12) {
                TextEditor(text: .constant(probeReport.isEmpty ? "还没有探针报告。连上相机后点「读取相机 LUT」。" : probeReport))
                    .font(.system(size: 12, design: .monospaced))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                Button(copiedReport ? "已复制" : "复制探针报告") {
                    UIPasteboard.general.string = probeReport
                    copiedReport = true
                }
                .font(.system(size: 15, weight: .bold)).foregroundColor(.white)
                .frame(maxWidth: .infinity).frame(height: 46)
                .background(NikonTheme.accentBlue).cornerRadius(12)
                .disabled(probeReport.isEmpty)
            }
            .padding(18)
            .background(NikonTheme.bgPure.ignoresSafeArea())
            .navigationTitle("探针详情")
            .navigationBarTitleDisplayMode(.inline)
        }
    }


    /// 读名字详情：纯文本报告，可复制。
    private var namesDetailSheet: some View {
        NavigationView {
            VStack(alignment: .leading, spacing: 12) {
                TextEditor(text: .constant(namesReport.isEmpty ? "还没有读名字报告。USB 连上相机后点「读取槽位名字」。" : namesReport))
                    .font(.system(size: 12, design: .monospaced))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                Button(copiedNamesReport ? "已复制" : "复制读名字报告") {
                    UIPasteboard.general.string = namesReport
                    copiedNamesReport = true
                }
                .font(.system(size: 15, weight: .bold)).foregroundColor(.white)
                .frame(maxWidth: .infinity).frame(height: 46)
                .background(NikonTheme.readyGreen).cornerRadius(12)
                .disabled(namesReport.isEmpty)
            }
            .padding(18)
            .background(NikonTheme.bgPure.ignoresSafeArea())
            .navigationTitle("读名字详情")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    /// 写入测试详情：纯文本报告，可复制或截图。
    private var writeDetailSheet: some View {
        NavigationView {
            VStack(alignment: .leading, spacing: 12) {
                TextEditor(text: .constant(writeReport.isEmpty ? "还没有写入测试报告。USB 连上相机后点「写入测试（可逆）」。" : writeReport))
                    .font(.system(size: 12, design: .monospaced))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                Button(copiedWriteReport ? "已复制" : "复制写入测试报告") {
                    UIPasteboard.general.string = writeReport
                    copiedWriteReport = true
                }
                .font(.system(size: 15, weight: .bold)).foregroundColor(.white)
                .frame(maxWidth: .infinity).frame(height: 46)
                .background(Color.orange).cornerRadius(12)
                .disabled(writeReport.isEmpty)
            }
            .padding(18)
            .background(NikonTheme.bgPure.ignoresSafeArea())
            .navigationTitle("写入测试详情")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private func runWriteTest() {
        guard usb.isUsbConnected, !writeRunning, !probeRunning else { return }
        writeRunning = true
        writeGeneration += 1
        let gen = writeGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 120) {
            if writeRunning && writeGeneration == gen {
                writeRunning = false
                writeProgress = "写入测试超时已复位"
                if pendingNamesRead { runReadNames() }
            }
        }
        copiedWriteReport = false
        writeProgress = "写入测试：准备…"
        MediaSyncService.shared.runLutWriteTest(progress: { text in
            DispatchQueue.main.async { writeProgress = text }
        }, completion: { result in
            DispatchQueue.main.async {
                writeRunning = false
                writeReport = result.report
                writeProgress = result.summary
                showWriteDetail = true
            }
        })
    }

    private func autoProbeIfConnected() {
        guard autoProbeArmed, isCameraConnected, !probeRunning, !nameReader.isReading else { return }
        autoProbeArmed = false
        runProbe()
    }

    private func slotGrid(kind: String, slots: [LutSlotRecord]) -> some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 14) {
                Text(kind == "photo"
                     ? "WonderLantern 照片 LUT，16 个槽位。点槽位导入 .cube / .YF4 并记名字；相机里已有的会标「相机已有」。"
                     : "尼康云创色彩，16 个槽位（本机暂存）。点槽位导入 .NP3 / .YF4，或去下载库先存本机。")
                    .font(.system(size: 13)).foregroundColor(NikonTheme.textSecondary)
                if kind == "cloud" {
                    Text("你的当前固件未启用云创色彩，只有照片 LUT。B01–B16 现在装不进相机；下载库配方先存本机，升级/启用云创后再装。")
                        .font(.system(size: 13, weight: .bold)).foregroundColor(.orange)
                        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.orange.opacity(0.12)).cornerRadius(12)
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.orange.opacity(0.5), lineWidth: 1))
                }
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                    ForEach(slots) { slot in
                        Button { selectedSlot = slot } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text(kind == "photo" ? String(format: "LUT %02d", slot.index) : String(format: "B%02d", slot.index))
                                        .font(.system(size: 13, weight: .black, design: .monospaced))
                                    Spacer()
                                    Image(systemName: slotIcon(kind: kind, slot: slot))
                                        .foregroundColor(slotIconColor(kind: kind, slot: slot))
                                }
                                Text(slotTitle(kind: kind, slot: slot))
                                    .font(.system(size: 14, weight: .bold)).foregroundColor(NikonTheme.textPrimary)
                                    .lineLimit(1)
                                Text(slotSubtitle(kind: kind, slot: slot))
                                    .font(.system(size: 11)).foregroundColor(NikonTheme.textTertiary).lineLimit(1)
                            }
                            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                            .background(NikonTheme.surfaceCard).cornerRadius(14)
                            .overlay(RoundedRectangle(cornerRadius: 14).stroke(NikonTheme.borderDim, lineWidth: 1))
                        }
                        .buttonStyle(PlainButtonStyle())
                    }
                }
                Text("顶部「读取相机 LUT」做只读深探针：查支持操作、全部存储、四种枚举变体和文件夹父目录。详情可复制发给 Madao。")
                    .font(.system(size: 12)).foregroundColor(NikonTheme.textTertiary)
                Button("机身滤镜 C1–C9") { showPictCtrl = true }
                    .font(.system(size: 15, weight: .bold)).foregroundColor(NikonTheme.accentBlue)
                    .frame(maxWidth: .infinity).frame(height: 46)
                    .background(NikonTheme.accentBlueLight).cornerRadius(12)
                Spacer(minLength: 30)
            }
            .padding(.horizontal, 18).padding(.top, 6)
        }
    }

    /// 下载库：34 款内置预设点选直装（v1.0.53，手机端转 .YF4 后 USB 上传）。
    private var downloadLibrary: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 14) {
                Text("照片 LUT 预设（34 款）").font(.system(size: 18, weight: .black))
                Text("点一款选槽位，手机直接生成 .YF4 并 USB 上传进相机，不用电脑打包。")
                    .font(.system(size: 13)).foregroundColor(NikonTheme.textSecondary)
                ForEach(builtinPresets) { preset in
                    Button { installPreset = preset } label: {
                        HStack {
                            Image(systemName: "paintpalette").foregroundColor(NikonTheme.accentBlue)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(preset.zh).font(.system(size: 14, weight: .semibold))
                                    .foregroundColor(NikonTheme.textPrimary)
                                Text(preset.title).font(.system(size: 11))
                                    .foregroundColor(NikonTheme.textTertiary)
                            }
                            Spacer()
                            Text("装到槽位").font(.system(size: 12, weight: .bold))
                                .foregroundColor(NikonTheme.readyGreen)
                        }
                        .padding(12).background(NikonTheme.surfaceCard).cornerRadius(12)
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(NikonTheme.borderDim, lineWidth: 1))
                    }
                    .buttonStyle(PlainButtonStyle())
                }
                Spacer(minLength: 30)
            }
            .padding(.horizontal, 18).padding(.top, 6)
        }
    }

    private var filteredRecipes: [CloudRecipe] {
        if search.isEmpty { return recipes }
        return recipes.filter { $0.name.localizedCaseInsensitiveContains(search) || $0.group.localizedCaseInsensitiveContains(search) }
    }

    private func cameraFile(kind: String, index: Int) -> String? {
        guard let scan = store.lastCameraScan else { return nil }
        return kind == "photo" ? scan.photoFiles[String(index)] : scan.cloudFiles[String(index)]
    }
    /// 扫描过但 PTP 没露 .YF4：槽位状态未知，不能误报空槽位。
    private var cameraStateUnknown: Bool {
        guard let scan = store.lastCameraScan else { return false }
        return !scan.ptpVisible
    }
    private func slotIcon(kind: String, slot: LutSlotRecord) -> String {
        if kind == "photo", cameraName(index: slot.index) != nil { return "checkmark.circle.fill" }
        if kind == "photo", cameraNameState(index: slot.index) == .empty { return "circle" }
        if kind == "photo", cameraNameState(index: slot.index) == .failed { return "exclamationmark.circle" }
        if cameraFile(kind: kind, index: slot.index) != nil { return "checkmark.circle.fill" }
        if hasPendingUpload(slot) { return "arrow.up.circle.fill" }
        if cameraStateUnknown { return "questionmark.circle" }
        return "plus.circle"
    }
    private func slotIconColor(kind: String, slot: LutSlotRecord) -> Color {
        if kind == "photo", cameraName(index: slot.index) != nil { return NikonTheme.readyGreen }
        if kind == "photo", cameraNameState(index: slot.index) == .failed { return .orange }
        if cameraFile(kind: kind, index: slot.index) != nil { return NikonTheme.readyGreen }
        if hasPendingUpload(slot) { return NikonTheme.accentBlue }
        return NikonTheme.textTertiary
    }
    private func slotTitle(kind: String, slot: LutSlotRecord) -> String {
        if kind == "photo", let name = cameraName(index: slot.index) { return "相机: \(name)" }
        if kind == "photo", cameraNameState(index: slot.index) == .empty { return "空槽位（相机）" }
        if kind == "photo", cameraNameState(index: slot.index) == .failed { return "读取失败" }
        if kind == "photo", cameraNameState(index: slot.index) == .needsPatch { return "需更新 WL.PATCH" }
        if cameraFile(kind: kind, index: slot.index) != nil {
            return slot.name.isEmpty ? "相机已有" : slot.name
        }
        if slot.fileName != nil { return slot.name.isEmpty ? "本机已导入" : slot.name }
        if cameraStateUnknown { return "未知 · PTP 不可见" }
        return "空槽位"
    }
    /// 本机文件还没传进相机才算待上传；刚传完的那个文件不再提示（v1.0.52）。
    private func hasPendingUpload(_ slot: LutSlotRecord) -> Bool {
        guard let fileName = slot.fileName else { return false }
        return fileName != slot.uploadedFileName
    }
    private func slotSubtitle(kind: String, slot: LutSlotRecord) -> String {
        if kind == "photo", cameraNameState(index: slot.index) != nil {
            let when = namesLive ? "刚读取" : "上次读取 \(store.lastCameraScan?.namesReadAt.map(Self.timeText) ?? "")"
            if hasPendingUpload(slot) { return "\(when) · 本机另有待上传文件" }
            return "\(when) · LUT\(String(format: "%02d", slot.index)).YF4"
        }
        if let file = cameraFile(kind: kind, index: slot.index) {
            if hasPendingUpload(slot) { return "相机已有 · \(file)；本机另有待上传文件" }
            return "相机已有 · \(file)\(scanIsLive ? "" : "（上次读取）")"
        }
        if slot.fileName != nil {
            return "本机已导入待上传 · \(slot.fileName ?? "") · \(formatBytes(slot.fileSize ?? 0))"
        }
        if cameraStateUnknown { return "PTP 没露 LUT 文件，读不到槽位" }
        return "点这里导入"
    }

    private func autoReadNamesIfConnected() {
        guard autoNamesArmed, usb.isUsbConnected, !nameReader.isReading else { return }
        // v1.0.49：探针/写入测试在跑时排队等它结束，绝不静默吞掉自动读取
        // （v1.0.48 就是探针先跑、autoNamesArmed 已清、runReadNames 直接 return）。
        autoNamesArmed = false
        runReadNames()
    }

    private func runReadNames(afterUploadSlot: Int? = nil) {
        let uploadPrefix = afterUploadSlot.map { String(format: "LUT%02d 上传成功，", $0) } ?? ""
        guard usb.isUsbConnected else {
            namesSummary = uploadPrefix + "没连 USB，先用线连上相机再读槽位名字。"
            return
        }
        if nameReader.isReading {
            // 上传后刷新绝不静默丢弃：排队，等当前读取结束在回调里补跑。
            pendingNamesRead = true
            namesSummary = uploadPrefix + "正在读取槽位名字，读完自动再刷新…"
            return
        }
        if probeRunning || writeRunning {
            pendingNamesRead = true
            namesSummary = uploadPrefix + "正在读取相机 LUT，读完自动接着读槽位名字…"
            return
        }
        pendingNamesRead = false
        probeError = nil
        namesSummary = uploadPrefix + "正在自动刷新槽位名字…"
        copiedNamesReport = false
        nameReader.readAllSlotNames { results in
            store.applySlotNames(results)
            namesLive = true
            namesSummary = uploadPrefix + WonderLanternLutNameReader.summary(results)
            if pendingNamesRead { runReadNames() }
            namesReport = WonderLanternLutNameReader.report(results)
            autoProbeIfConnected()
            if results.first?.state == .needsPatch {
                message = "相机回 0x201D：卡上还是旧 WL.PATCH，没有槽位读取目标。请把桌面 WonderLantern-Z30-v0.8.2-ptp2 里的 Z30/WL.PATCH 拷到卡上，重启相机后再读。"
            }
        }
    }

    private func cameraName(index: Int) -> String? {
        store.lastCameraScan?.photoNames?[String(index)]
    }
    private func cameraNameState(index: Int) -> LutSlotReadState? {
        guard let raw = store.lastCameraScan?.photoNameStates?[String(index)] else { return nil }
        return LutSlotReadState(rawValue: raw)
    }

    private func runProbe() {
        guard !probeRunning, !writeRunning else { return }
        probeRunning = true
        probeError = nil
        probeGeneration += 1
        let gen = probeGeneration
        // v1.0.52 看门狗：探针 90 秒没回来强制复位，排队的读名字照常补跑。
        DispatchQueue.main.asyncAfter(deadline: .now() + 90) {
            if probeRunning && probeGeneration == gen {
                probeRunning = false
                probeError = "探针超时已复位"
                if pendingNamesRead { runReadNames() }
            }
        }
        MediaSyncService.shared.probeLutFoldersStructured { result in
            DispatchQueue.main.async {
                probeRunning = false
                if let error = result.errorMessage {
                    probeError = error
                    scanIsLive = false
                } else {
                    store.applyCameraScan(result)
                    probeReport = result.report
                    copiedReport = false
                    scanIsLive = true
                }
                if pendingNamesRead { runReadNames() }
            }
        }
    }

    private func loadRecipes() {
        recipesLoading = true
        recipeError = nil
        guard let url = URL(string: "https://api.github.com/repos/shouryan01/Nikon-Recipes/git/trees/main?recursive=1") else { return }
        var request = URLRequest(url: url)
        request.setValue("Z30Control", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: request) { data, _, error in
            DispatchQueue.main.async {
                recipesLoading = false
                guard let data = data, error == nil,
                      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let tree = object["tree"] as? [[String: Any]] else {
                    recipeError = "配方目录没拉下来，检查网络后重试。"
                    return
                }
                recipes = tree.compactMap { item in
                    guard let path = item["path"] as? String,
                          item["type"] as? String == "blob" else { return nil }
                    let lower = path.lowercased()
                    guard lower.hasSuffix(".np3") || lower.hasSuffix(".ncp") else { return nil }
                    return CloudRecipe(path: path, size: item["size"] as? Int ?? 0)
                }.sorted { $0.name < $1.name }
                if recipes.isEmpty { recipeError = "目录里没找到 .NP3/.NCP 配方。" }
            }
        }.resume()
    }

    private func download(_ recipe: CloudRecipe) {
        downloadingPath = recipe.path
        let encoded = recipe.path.split(separator: "/").map {
            String($0).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0)
        }.joined(separator: "/")
        guard let url = URL(string: "https://raw.githubusercontent.com/shouryan01/Nikon-Recipes/main/\(encoded)") else {
            downloadingPath = nil; return
        }
        URLSession.shared.dataTask(with: url) { data, _, error in
            DispatchQueue.main.async {
                downloadingPath = nil
                guard let data = data, error == nil, !data.isEmpty else {
                    message = "下载失败，检查网络后重试。"
                    return
                }
                let fileName = (recipe.path as NSString).lastPathComponent
                if store.importData(data, fileName: fileName, kind: "cloud", index: targetCloudSlot, displayName: recipe.name) {
                    message = "已下载并暂存到 B\(String(format: "%02d", targetCloudSlot))（本机记录）。你的当前固件未启用云创色彩，还装不进相机；升级/启用云创后再装。"
                } else {
                    message = "下载到了，但保存失败。"
                }
            }
        }.resume()
    }

    private func formatBytes(_ bytes: Int64) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        if bytes < 1024 * 1024 { return String(format: "%.1f KB", Double(bytes) / 1024) }
        return String(format: "%.1f MB", Double(bytes) / 1024 / 1024)
    }
}

private struct LutSlotDetailView: View {
    @State var slot: LutSlotRecord
    @ObservedObject var store = LutLibraryStore.shared
    @ObservedObject var usb = UsbCameraManager.shared
    @ObservedObject var uploader = WonderLanternLutUploader.shared
    @Environment(\.presentationMode) var presentationMode
    @State private var message: String?
    @State private var showUploadConfirm = false
    @State private var uploadProgress: Double = 0
    @State private var uploadText: String = ""
    /// v1.0.52：上传 commit 成功的时刻；之后读回的名字才算刷新后的新名字。
    @State private var uploadDoneAt: Date?

    private var localFileURL: URL? {
        guard let fileName = slot.fileName else { return nil }
        return store.libraryDir.appendingPathComponent(fileName)
    }

    private var canUploadYf4: Bool {
        guard slot.kind == "photo", let url = localFileURL else { return false }
        return url.pathExtension.uppercased() == "YF4"
    }
    private var isCubeFile: Bool {
        guard slot.kind == "photo", let url = localFileURL else { return false }
        return url.pathExtension.uppercased() == "CUBE"
    }
    @State private var converting = false
    @State private var convertProgress: Double = 0

    var body: some View {
        NavigationView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .firstTextBaseline) {
                    Text(slot.kind == "photo" ? String(format: "LUT %02d", slot.index) : String(format: "B%02d", slot.index))
                        .font(.system(size: 24, weight: .black, design: .monospaced))
                    Spacer()
                    Text(Self.appVersionLabel)
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundColor(NikonTheme.textTertiary)
                }
                TextField("名字", text: $slot.name)
                    .textFieldStyle(RoundedBorderTextFieldStyle())
                Text(slot.fileName == nil ? "还没有文件" : "文件：\(slot.fileName ?? "")")
                    .font(.system(size: 13)).foregroundColor(NikonTheme.textSecondary)
                Button(slot.kind == "photo" ? "导入 .cube / .YF4" : "导入 .NP3 / .YF4") { presentPicker() }
                    .font(.system(size: 15, weight: .bold)).foregroundColor(.white)
                    .frame(maxWidth: .infinity).frame(height: 46)
                    .background(NikonTheme.accentBlue).cornerRadius(12)
                    .disabled(uploader.isUploading)
                if let doneAt = uploadDoneAt {
                    Text(uploadSuccessText(doneAt: doneAt))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(NikonTheme.readyGreen)
                        .cornerRadius(10)
                }
                if let message = message {
                    Text(message)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(NikonTheme.accentBlue)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(NikonTheme.accentBlueLight)
                        .cornerRadius(10)
                }

                if let pending = store.pendingImportName, let pendingURL = store.pendingImportURL {
                    Button("导入已接收文件：\(pending)") {
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        importPickedFile(pendingURL, clearPendingOnSuccess: true)
                    }
                    .font(.system(size: 15, weight: .bold)).foregroundColor(.white)
                    .frame(maxWidth: .infinity).frame(height: 46)
                    .background(Color.green).cornerRadius(12)
                    .disabled(uploader.isUploading)
                }

                if slot.kind == "photo" {
                    if uploader.isUploading {
                        VStack(alignment: .leading, spacing: 8) {
                            ProgressView(value: uploadProgress)
                                .accentColor(NikonTheme.accentBlue)
                            HStack {
                                Text(uploadText.isEmpty ? "正在上传…" : uploadText)
                                    .font(.system(size: 12))
                                    .foregroundColor(NikonTheme.textSecondary)
                                Spacer()
                                Button("取消") { uploader.cancel() }
                                    .font(.system(size: 13, weight: .bold))
                                    .foregroundColor(.red)
                            }
                        }
                        .padding(12)
                        .background(NikonTheme.accentBlueLight)
                        .cornerRadius(12)
                    } else if converting {
                        VStack(alignment: .leading, spacing: 8) {
                            ProgressView(value: convertProgress).accentColor(NikonTheme.accentBlue)
                            Text("正在把 .cube 转换为 .YF4（64MB）… \(Int(convertProgress * 100))%")
                                .font(.system(size: 12)).foregroundColor(NikonTheme.textSecondary)
                        }
                        .padding(12).background(NikonTheme.accentBlueLight).cornerRadius(12)
                    } else {
                        Button(action: { showUploadConfirm = true }) {
                            Text(isCubeFile ? String(format: "转换 .cube 并上传到 LUT%02d", slot.index)
                                            : String(format: "USB 上传到相机 LUT%02d.YF4", slot.index))
                                .font(.system(size: 15, weight: .bold))
                                .foregroundColor(.white)
                                .frame(maxWidth: .infinity).frame(height: 46)
                                .background((canUploadYf4 || isCubeFile) && usb.isUsbConnected ? Color.green : Color.gray.opacity(0.45))
                                .cornerRadius(12)
                        }
                        .disabled(!(canUploadYf4 || isCubeFile) || !usb.isUsbConnected)
                    }
                    Text("仅适用于卡上已刷自定义 -ptp WL.PATCH（含 lut01–16 写入目标）。原版补丁白名单没有 LUT 目标，id 7/8 会误写到 TEST.PAT / wl-skip，切勿在原版补丁上使用。")
                        .font(.system(size: 12, weight: .semibold)).foregroundColor(.orange)
                    if !usb.isUsbConnected {
                        Text("需先用 USB 线连接尼康 Z30。")
                            .font(.system(size: 12)).foregroundColor(NikonTheme.textTertiary)
                    } else if isCubeFile {
                        Text("自带 .cube 会在手机上转成 .YF4 再上传；取景预览为原厂效果，拍照直出为 LUT 效果。")
                            .font(.system(size: 12)).foregroundColor(NikonTheme.textTertiary)
                    } else if !canUploadYf4 {
                        Text("请先导入 .cube 或 .YF4 文件。")
                            .font(.system(size: 12)).foregroundColor(NikonTheme.textTertiary)
                    }
                }

                Button("保存名字") {
                    store.update(slot)
                    presentationMode.wrappedValue.dismiss()
                }
                .font(.system(size: 15, weight: .bold)).foregroundColor(NikonTheme.accentBlue)
                .frame(maxWidth: .infinity).frame(height: 46)
                .background(NikonTheme.accentBlueLight).cornerRadius(12)
                .disabled(uploader.isUploading)
                Button("清空本机记录") {
                    slot.name = ""; slot.fileName = nil; slot.fileSize = nil; slot.uploadedFileName = nil
                    store.update(slot)
                    presentationMode.wrappedValue.dismiss()
                }
                .foregroundColor(.red)
                .disabled(uploader.isUploading)
                Text("导入没反应时的备用办法：在「文件」App 里长按 .YF4 → 共享 → Z30 影控，再回这里点「导入已接收文件」。")
                    .font(.system(size: 12)).foregroundColor(NikonTheme.textTertiary)
                Text("USB 上传走 Wonder Lantern 私有 ptp-xfer 通道（0x9FF2–0x9FF5），需卡上是带 lut01–16 目标的自定义 -ptp WL.PATCH。传完带 CRC-32 校验并自动替换目标槽位。")
                    .font(.system(size: 12)).foregroundColor(NikonTheme.textTertiary)
                Spacer()
            }
            .padding(18)
            .navigationTitle("槽位")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { presentationMode.wrappedValue.dismiss() }
                        .disabled(uploader.isUploading)
                }
            }
            .actionSheet(isPresented: $showUploadConfirm) {
                ActionSheet(
                    title: Text(String(format: "覆盖相机 LUT%02d.YF4？", slot.index)),
                    message: Text(String(format: "将把本机文件上传并覆盖相机 Z30/LUT/LUT%02d.YF4，原槽位文件会被替换。请确认卡上是自定义 -ptp WL.PATCH。", slot.index)),
                    buttons: [
                        .destructive(Text(String(format: "确认覆盖 LUT%02d", slot.index))) { startUsbUpload() },
                        .cancel(Text("取消"))
                    ]
                )
            }
        }
    }

    /// 详情页右上角版本号，直接读 Bundle，截图就能确认装的是哪一版。
    private static var appVersionLabel: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "v\(v) (\(b))"
    }

    private func presentPicker() {
        // 先震动+横幅，证明点击已触发；延后呈现，让横幅先渲染、sheet 动画先落稳。
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        message = "正在打开文件选择…"
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            LutDocumentPickerPresenter.shared.present { url, error in
                DispatchQueue.main.async {
                    if let error = error { message = error; return }
                    guard let url = url else { message = "已取消选择文件。"; return }
                    importPickedFile(url)
                }
            }
        }
    }

    private func importPickedFile(_ url: URL, clearPendingOnSuccess: Bool = false) {
        message = "正在导入 \(url.lastPathComponent)…"
        DispatchQueue.global(qos: .userInitiated).async {
            let ok = store.importFile(from: url, kind: slot.kind, index: slot.index)
            DispatchQueue.main.async {
                if ok {
                    slot = slot.kind == "photo" ? store.photoSlots[slot.index - 1] : store.cloudSlots[slot.index - 1]
                    if clearPendingOnSuccess { store.clearPendingImport() }
                    message = "已导入 \(url.lastPathComponent)，点下面绿色按钮上传。"
                } else {
                    message = "导入失败，文件可能读不了，请重试。"
                }
            }
        }
    }

    /// 上传成功横幅：刷新读回前显示「正在自动刷新」，读回后直接显示相机里的新名字。
    private func uploadSuccessText(doneAt: Date) -> String {
        let label = String(format: "LUT%02d", slot.index)
        if let scan = store.lastCameraScan, let readAt = scan.namesReadAt, readAt > doneAt,
           let name = scan.photoNames?[String(slot.index)] {
            return "上传成功，相机 \(label) 现在是：\(name)"
        }
        return "上传成功，正在自动刷新槽位名字…"
    }

    private func startUsbUpload() {
        guard let url = localFileURL else { return }
        if isCubeFile {
            convertCubeThenUpload(cubeURL: url)
            return
        }
        uploadLocalYf4(url: url, uploadedFileName: slot.fileName, tempToDelete: nil)
    }

    /// v1.0.53：自带 .cube 手机端转 .YF4 后上传，传完删临时文件并自动刷新名字。
    private func convertCubeThenUpload(cubeURL: URL) {
        converting = true
        convertProgress = 0
        message = nil
        uploadDoneAt = nil
        let fallbackTitle = (cubeURL.lastPathComponent as NSString).deletingPathExtension
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let text = try String(contentsOf: cubeURL, encoding: .utf8)
                let parsed = try CubeToYf4Converter.shared.parseCube(text: text)
                let grid = CubeToYf4Converter.shared.resampleTo65(size: parsed.size, rows: parsed.rows)
                let tmp = FileManager.default.temporaryDirectory
                    .appendingPathComponent(String(format: "LUT%02d-cube.YF4", slot.index))
                try? FileManager.default.removeItem(at: tmp)
                try CubeToYf4Converter.shared.writeYf4(
                    grid65: grid, title: parsed.title ?? fallbackTitle, headerTemplate: nil, to: tmp,
                    progress: { pct in DispatchQueue.main.async { convertProgress = pct } })
                DispatchQueue.main.async {
                    converting = false
                    uploadLocalYf4(url: tmp, uploadedFileName: slot.fileName, tempToDelete: tmp)
                }
            } catch {
                DispatchQueue.main.async {
                    converting = false
                    message = error.localizedDescription
                }
            }
        }
    }

    private func uploadLocalYf4(url: URL, uploadedFileName: String?, tempToDelete: URL?) {
        uploadProgress = 0
        uploadText = "准备上传…"
        uploadDoneAt = nil
        message = nil
        uploader.uploadYf4(
            fileURL: url,
            slot: slot.index,
            onProgress: { pct, text in
                uploadProgress = pct
                uploadText = text
            },
            completion: { result in
                if let tempToDelete = tempToDelete { try? FileManager.default.removeItem(at: tempToDelete) }
                switch result {
                case .success:
                    // v1.0.52：记已上传（清待上传提示）+ 通知主页自动重读 16 槽名字。
                    store.markUploaded(kind: slot.kind, index: slot.index, fileName: uploadedFileName)
                    slot.uploadedFileName = uploadedFileName
                    uploadDoneAt = Date()
                    message = nil
                    NotificationCenter.default.post(name: .lutUploadDidFinish, object: nil,
                                                    userInfo: ["slot": slot.index])
                case .failure(let err):
                    message = err.localizedDescription
                }
            }
        )
    }
}

/// UIKit 直呈文件选择器：槽位详情本身是 sheet，里面再套 SwiftUI .sheet 会无反应，
/// 所以从最顶层 VC 直接 present UIDocumentPickerViewController。
/// v1.0.51 加固：呈现失败/取消都通过回调把原因写回横幅，绝不静默无反应。
private final class LutDocumentPickerPresenter: NSObject, UIDocumentPickerDelegate {
    static let shared = LutDocumentPickerPresenter()
    private var onResult: ((URL?, String?) -> Void)?
    private var presenting = false

    private static let fallbackHint = "可用备用办法：在「文件」App 里长按 .YF4 → 共享 → Z30 影控，再回槽位页点「导入已接收文件」。"

    func present(onResult: @escaping (URL?, String?) -> Void) {
        if presenting {
            onResult(nil, "文件选择器已经打开了，请先选文件或取消。")
            return
        }
        self.onResult = onResult
        presenting = true
        attemptPresent(retries: 6)
    }

    private func attemptPresent(retries: Int) {
        guard let top = Self.topViewController() else {
            if retries > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.attemptPresent(retries: retries - 1) }
            } else {
                finish(nil, "打开失败：找不到可呈现的窗口。" + Self.fallbackHint)
            }
            return
        }
        // 顶层 VC 还在呈现/消失动画中时 present 会被系统静默吞掉，等它落稳再试。
        if top.isBeingPresented || top.isBeingDismissed || top is UIAlertController {
            if retries > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.attemptPresent(retries: retries - 1) }
            } else {
                finish(nil, "打开失败：当前页面正忙（\(type(of: top))）。" + Self.fallbackHint)
            }
            return
        }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [UTType.data], asCopy: true)
        picker.delegate = self
        picker.allowsMultipleSelection = false
        picker.modalPresentationStyle = .fullScreen
        top.present(picker, animated: true) { [weak self, weak picker] in
            guard let self = self else { return }
            if picker?.presentingViewController == nil {
                self.finish(nil, "打开失败：系统拒绝呈现文件选择器。" + Self.fallbackHint)
            }
        }
    }

    private func finish(_ url: URL?, _ error: String?) {
        presenting = false
        let cb = onResult
        onResult = nil
        cb?(url, error)
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let orderedScenes = scenes.sorted {
            $0.activationState == .foregroundActive && $1.activationState != .foregroundActive
        }
        for scene in orderedScenes {
            let windows = scene.windows.sorted { $0.isKeyWindow && !$1.isKeyWindow }
            for window in windows where !window.isHidden && window.rootViewController != nil {
                var top = window.rootViewController
                while let presented = top?.presentedViewController { top = presented }
                if let top = top { return top }
            }
        }
        return nil
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        finish(urls.first, nil)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        finish(nil, "已取消选择文件。")
    }
}

private struct LutMessage: Identifiable {
    let text: String
    var id: String { text }
}

/// v1.0.53 下载库直装：选槽位（显示相机当前名字）-> 确认覆盖 ->
/// 手机生成临时 .YF4 -> USB 上传 -> 通知主页自动重读名字 -> 删临时文件。
private struct PresetInstallView: View {
    let preset: BuiltinLutPreset
    @ObservedObject var store = LutLibraryStore.shared
    @ObservedObject var usb = UsbCameraManager.shared
    @ObservedObject var uploader = WonderLanternLutUploader.shared
    @Environment(\.presentationMode) var presentationMode
    @State private var confirmSlot: Int?
    @State private var phase = ""
    @State private var progress: Double = 0
    @State private var busy = false
    @State private var doneText: String?
    @State private var errorText: String?

    private func cameraName(_ index: Int) -> String {
        store.lastCameraScan?.photoNames?[String(index)] ?? "未知（未读取）"
    }

    var body: some View {
        NavigationView {
            VStack(alignment: .leading, spacing: 12) {
                Text(preset.zh).font(.system(size: 20, weight: .black))
                Text("装到哪个槽位？括号里是相机当前名字，覆盖后原 LUT 被替换。")
                    .font(.system(size: 13)).foregroundColor(NikonTheme.textSecondary)
                if !usb.isUsbConnected {
                    Text("先用 USB 线连上相机再装。")
                        .font(.system(size: 13, weight: .bold)).foregroundColor(.orange)
                }
                if busy {
                    VStack(alignment: .leading, spacing: 8) {
                        ProgressView(value: progress).accentColor(NikonTheme.accentBlue)
                        Text(phase).font(.system(size: 13)).foregroundColor(NikonTheme.textSecondary)
                    }
                    .padding(12).background(NikonTheme.accentBlueLight).cornerRadius(12)
                }
                if let doneText = doneText {
                    Text(doneText)
                        .font(.system(size: 13, weight: .semibold)).foregroundColor(.white)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10).background(NikonTheme.readyGreen).cornerRadius(10)
                }
                if let errorText = errorText {
                    Text(errorText)
                        .font(.system(size: 13, weight: .semibold)).foregroundColor(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10).background(Color.red.opacity(0.1)).cornerRadius(10)
                }
                ScrollView(showsIndicators: false) {
                    VStack(spacing: 8) {
                        ForEach(1...16, id: \.self) { index in
                            Button { confirmSlot = index } label: {
                                HStack {
                                    Text(String(format: "LUT %02d", index))
                                        .font(.system(size: 14, weight: .black, design: .monospaced))
                                        .foregroundColor(NikonTheme.textPrimary)
                                    Text(cameraName(index))
                                        .font(.system(size: 13)).foregroundColor(NikonTheme.textSecondary)
                                        .lineLimit(1)
                                    Spacer()
                                    Image(systemName: "arrow.up.circle.fill")
                                        .foregroundColor(usb.isUsbConnected && !busy ? NikonTheme.readyGreen : NikonTheme.textTertiary)
                                }
                                .padding(12).background(NikonTheme.surfaceCard).cornerRadius(12)
                                .overlay(RoundedRectangle(cornerRadius: 12).stroke(NikonTheme.borderDim, lineWidth: 1))
                            }
                            .buttonStyle(PlainButtonStyle())
                            .disabled(!usb.isUsbConnected || busy || uploader.isUploading)
                        }
                    }
                }
            }
            .padding(18)
            .navigationTitle("装到槽位")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { presentationMode.wrappedValue.dismiss() }.disabled(busy)
                }
            }
            .actionSheet(item: Binding(
                get: { confirmSlot.map { LutMessage(text: String($0)) } },
                set: { _ in confirmSlot = nil })) { item in
                let slot = Int(item.text) ?? 1
                return ActionSheet(
                    title: Text(String(format: "把「%@」装到 LUT%02d？", preset.title, slot)),
                    message: Text(String(format: "将覆盖相机 LUT%02d.YF4（当前：%@）。手机生成 .YF4 后 USB 上传，传完自动刷新槽位名字。", slot, cameraName(slot))),
                    buttons: [
                        .destructive(Text(String(format: "确认覆盖 LUT%02d", slot))) { install(slot: slot) },
                        .cancel(Text("取消"))
                    ])
            }
        }
    }

    private func install(slot: Int) {
        busy = true
        doneText = nil
        errorText = nil
        progress = 0
        phase = "正在生成 .YF4（64MB）…"
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let (size, rows) = try CubeToYf4Converter.shared.presetRows(preset)
                let grid = CubeToYf4Converter.shared.resampleTo65(size: size, rows: rows)
                let tmp = FileManager.default.temporaryDirectory
                    .appendingPathComponent(String(format: "LUT%02d-%@.YF4", slot, preset.id))
                try? FileManager.default.removeItem(at: tmp)
                try CubeToYf4Converter.shared.writeYf4(
                    grid65: grid, title: preset.title,
                    headerTemplate: CubeToYf4Converter.dataFromHex(preset.header), to: tmp,
                    progress: { pct in
                        DispatchQueue.main.async {
                            progress = pct * 0.4
                            phase = "正在生成 .YF4（64MB）… \(Int(pct * 100))%"
                        }
                    })
                DispatchQueue.main.async {
                    phase = "正在 USB 上传到相机…"
                    uploader.uploadYf4(fileURL: tmp, slot: slot, onProgress: { pct, text in
                        progress = 0.4 + pct * 0.6
                        phase = text
                    }, completion: { result in
                        try? FileManager.default.removeItem(at: tmp)
                        busy = false
                        switch result {
                        case .success:
                            progress = 1
                            doneText = String(format: "已装到 LUT%02d：%@，正在自动刷新槽位名字…", slot, preset.title)
                            NotificationCenter.default.post(name: .lutUploadDidFinish, object: nil,
                                                            userInfo: ["slot": slot])
                        case .failure(let err):
                            errorText = err.localizedDescription
                        }
                    })
                }
            } catch {
                DispatchQueue.main.async {
                    busy = false
                    errorText = error.localizedDescription
                }
            }
        }
    }
}
