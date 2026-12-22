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
}

public final class LutLibraryStore: ObservableObject {
    public static let shared = LutLibraryStore()
    @Published public var photoSlots: [LutSlotRecord] = []
    @Published public var cloudSlots: [LutSlotRecord] = []

    private init() { load() }

    private var documents: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }
    public var libraryDir: URL {
        let dir = documents.appendingPathComponent("LUTLibrary", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    private var storeURL: URL { libraryDir.appendingPathComponent("slots.json") }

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
        if record.kind == "photo" { photoSlots[record.index - 1] = record }
        else { cloudSlots[record.index - 1] = record }
        save()
    }
    @discardableResult
    public func importFile(from url: URL, kind: String, index: Int, displayName: String? = nil) -> Bool {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else { return false }
        return importData(data, fileName: url.lastPathComponent, kind: kind, index: index, displayName: displayName)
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
    @State private var segment = 0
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

    private let photoPresets = [
        "富士 NC 经典负片", "富士 CC 经典正片", "富士 NN 怀旧负片", "富士 REALA ACE",
        "柯达 Portra 400", "柯达 5207 电影卷", "柯达 5219 / 800T 夜景", "柯达 ColorPlus 200", "柯达金 200",
        "徕卡 M Tone", "徕卡 Q Classic", "理光 GR3 正片", "理光 GR3 负片", "理光 GR3 高反差黑白",
        "干净冷白皮人像", "索尼 FL 胶片", "富士 Pro 400H", "富士 Velvia 50", "富士 Acros 100 黑白",
        "柯达 Ektar 100", "柯达 Kodachrome 64", "柯达 Tri-X 400 黑白", "徕卡 CCD", "徕卡黑白",
        "哈苏自然", "哈苏人像", "电影青橙", "日系空气", "电影质感", "夜景风光",
        "风光自然", "复古人像", "柔和哑光", "月光冷调"
    ]

    public init() {}

    public var body: some View {
        NavigationView {
            VStack(spacing: 12) {
                Picker("LUT", selection: $segment) {
                    Text("照片 LUT").tag(0)
                    Text("云创色彩").tag(1)
                    Text("下载库").tag(2)
                }
                .pickerStyle(SegmentedPickerStyle())
                .padding(.horizontal, 18).padding(.top, 10)

                if segment == 0 {
                    slotGrid(kind: "photo", slots: store.photoSlots)
                } else if segment == 1 {
                    slotGrid(kind: "cloud", slots: store.cloudSlots)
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
            .sheet(item: $selectedSlot) { slot in
                LutSlotDetailView(slot: slot)
            }
            .alert(item: Binding(get: { message.map { LutMessage(text: $0) } }, set: { _ in message = nil })) { item in
                Alert(title: Text("LUT"), message: Text(item.text), dismissButton: .default(Text("知道了")))
            }
        }
    }

    private func slotGrid(kind: String, slots: [LutSlotRecord]) -> some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 14) {
                Text(kind == "photo"
                     ? "WonderLantern 照片 LUT，16 个槽位。点槽位导入 .cube / .YF4 并记名字；直连上传待探针验证。"
                     : "尼康云创色彩，16 个槽位。点槽位导入 .NP3 / .YF4，或去下载库一键装；直连上传待探针验证。")
                    .font(.system(size: 13)).foregroundColor(NikonTheme.textSecondary)
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                    ForEach(slots) { slot in
                        Button { selectedSlot = slot } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text(kind == "photo" ? String(format: "LUT %02d", slot.index) : String(format: "B%02d", slot.index))
                                        .font(.system(size: 13, weight: .black, design: .monospaced))
                                    Spacer()
                                    Image(systemName: slot.fileName == nil ? "plus.circle" : "checkmark.circle.fill")
                                        .foregroundColor(slot.fileName == nil ? NikonTheme.textTertiary : NikonTheme.readyGreen)
                                }
                                Text(slot.name.isEmpty ? "空槽位" : slot.name)
                                    .font(.system(size: 14, weight: .bold)).foregroundColor(NikonTheme.textPrimary)
                                    .lineLimit(1)
                                Text(slot.fileName == nil ? "点这里导入" : "\(slot.fileName ?? "") · \(formatBytes(slot.fileSize ?? 0))")
                                    .font(.system(size: 11)).foregroundColor(NikonTheme.textTertiary).lineLimit(1)
                            }
                            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                            .background(NikonTheme.surfaceCard).cornerRadius(14)
                            .overlay(RoundedRectangle(cornerRadius: 14).stroke(NikonTheme.borderDim, lineWidth: 1))
                        }
                        .buttonStyle(PlainButtonStyle())
                    }
                }
                Button(probeRunning ? "探针运行中…" : "直连探针（只读）") { runProbe() }
                    .font(.system(size: 15, weight: .bold)).foregroundColor(.white)
                    .frame(maxWidth: .infinity).frame(height: 46)
                    .background(probeRunning ? NikonTheme.textTertiary : NikonTheme.accentBlue).cornerRadius(12)
                    .disabled(probeRunning)
                Text("探针只列相机对象名，不上传、不删除。确认 PTP 能看见 Z30/LUT 或 Z30/NP3 后，下一版再做真上传。")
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

    private var downloadLibrary: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 14) {
                Text("云创配方").font(.system(size: 18, weight: .black))
                Text("点配方下载单个 .NP3 并装到选中的云创槽位（本机记录）。文件来自公开仓库 shouryan01/Nikon-Recipes，不打包进软件。")
                    .font(.system(size: 13)).foregroundColor(NikonTheme.textSecondary)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(1...16, id: \.self) { index in
                            Button(String(format: "B%02d", index)) { targetCloudSlot = index }
                                .font(.system(size: 13, weight: .bold, design: .monospaced))
                                .foregroundColor(targetCloudSlot == index ? .white : NikonTheme.textSecondary)
                                .padding(.horizontal, 12).padding(.vertical, 7)
                                .background(targetCloudSlot == index ? NikonTheme.accentBlue : NikonTheme.bgSubtle)
                                .cornerRadius(14)
                        }
                    }
                }
                TextField("搜索配方", text: $search)
                    .textFieldStyle(RoundedBorderTextFieldStyle())
                if recipesLoading {
                    HStack { ProgressView(); Text("正在拉配方目录…") }
                } else if let recipeError = recipeError {
                    Text(recipeError).foregroundColor(.red).font(.system(size: 13))
                    Button("重新加载") { loadRecipes() }
                } else {
                    ForEach(filteredRecipes.prefix(80)) { recipe in
                        Button { download(recipe) } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(recipe.name).font(.system(size: 14, weight: .bold)).foregroundColor(NikonTheme.textPrimary)
                                    Text("\(recipe.group) · \(formatBytes(Int64(recipe.size)))")
                                        .font(.system(size: 11)).foregroundColor(NikonTheme.textTertiary).lineLimit(1)
                                }
                                Spacer()
                                if downloadingPath == recipe.path { ProgressView() }
                                else { Image(systemName: "arrow.down.circle").foregroundColor(NikonTheme.accentBlue) }
                            }
                            .padding(12).background(NikonTheme.surfaceCard).cornerRadius(12)
                            .overlay(RoundedRectangle(cornerRadius: 12).stroke(NikonTheme.borderDim, lineWidth: 1))
                        }
                        .buttonStyle(PlainButtonStyle())
                        .disabled(downloadingPath != nil)
                    }
                    if filteredRecipes.count > 80 {
                        Text("只显示前 80 个，搜名字缩小范围。共 \(filteredRecipes.count) 个。")
                            .font(.system(size: 12)).foregroundColor(NikonTheme.textTertiary)
                    }
                }

                Divider()
                Text("照片 LUT 预设（34 款）").font(.system(size: 18, weight: .black))
                Text("WonderLantern 打包器内置目录。预览版不冒充可下载：有 .cube 文件时，去「照片 LUT」槽位导入。")
                    .font(.system(size: 13)).foregroundColor(NikonTheme.textSecondary)
                ForEach(photoPresets, id: \.self) { name in
                    HStack {
                        Image(systemName: "paintpalette").foregroundColor(NikonTheme.accentBlue)
                        Text(name).font(.system(size: 14, weight: .semibold))
                        Spacer()
                        Text("需导入 .cube").font(.system(size: 11)).foregroundColor(NikonTheme.textTertiary)
                    }
                    .padding(12).background(NikonTheme.surfaceCard).cornerRadius(12)
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(NikonTheme.borderDim, lineWidth: 1))
                }
                Spacer(minLength: 30)
            }
            .padding(.horizontal, 18).padding(.top, 6)
        }
        .onAppear { if recipes.isEmpty && !recipesLoading { loadRecipes() } }
    }

    private var filteredRecipes: [CloudRecipe] {
        if search.isEmpty { return recipes }
        return recipes.filter { $0.name.localizedCaseInsensitiveContains(search) || $0.group.localizedCaseInsensitiveContains(search) }
    }

    private func runProbe() {
        probeRunning = true
        MediaSyncService.shared.probeLutFolders { report in
            DispatchQueue.main.async {
                probeRunning = false
                message = report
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
                    message = "已下载并装到 B\(String(format: "%02d", targetCloudSlot))（本机记录）。直连上传相机待探针验证。"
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
    @Environment(\.presentationMode) var presentationMode
    @State private var showPicker = false
    @State private var message: String?

    var body: some View {
        NavigationView {
            VStack(alignment: .leading, spacing: 16) {
                Text(slot.kind == "photo" ? String(format: "LUT %02d", slot.index) : String(format: "B%02d", slot.index))
                    .font(.system(size: 24, weight: .black, design: .monospaced))
                TextField("名字", text: $slot.name)
                    .textFieldStyle(RoundedBorderTextFieldStyle())
                Text(slot.fileName == nil ? "还没有文件" : "文件：\(slot.fileName ?? "")")
                    .font(.system(size: 13)).foregroundColor(NikonTheme.textSecondary)
                Button(slot.kind == "photo" ? "导入 .cube / .YF4" : "导入 .NP3 / .YF4") { showPicker = true }
                    .font(.system(size: 15, weight: .bold)).foregroundColor(.white)
                    .frame(maxWidth: .infinity).frame(height: 46)
                    .background(NikonTheme.accentBlue).cornerRadius(12)
                Button("保存名字") {
                    store.update(slot)
                    presentationMode.wrappedValue.dismiss()
                }
                .font(.system(size: 15, weight: .bold)).foregroundColor(NikonTheme.accentBlue)
                .frame(maxWidth: .infinity).frame(height: 46)
                .background(NikonTheme.accentBlueLight).cornerRadius(12)
                Button("清空本机记录") {
                    slot.name = ""; slot.fileName = nil; slot.fileSize = nil
                    store.update(slot)
                    presentationMode.wrappedValue.dismiss()
                }
                .foregroundColor(.red)
                Text("这里只记本机槽位和文件，不会改相机。直连上传待探针验证。")
                    .font(.system(size: 12)).foregroundColor(NikonTheme.textTertiary)
                Spacer()
            }
            .padding(18)
            .navigationTitle("槽位")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { presentationMode.wrappedValue.dismiss() }
                }
            }
            .sheet(isPresented: $showPicker) {
                DocumentPicker { url in
                    if store.importFile(from: url, kind: slot.kind, index: slot.index) {
                        slot = slot.kind == "photo" ? store.photoSlots[slot.index - 1] : store.cloudSlots[slot.index - 1]
                        message = "已导入并保存到本机 LUTLibrary。"
                    } else {
                        message = "导入失败，文件可能读不了。"
                    }
                }
            }
            .alert(item: Binding(get: { message.map { LutMessage(text: $0) } }, set: { _ in message = nil })) { item in
                Alert(title: Text("LUT"), message: Text(item.text), dismissButton: .default(Text("知道了")))
            }
        }
    }
}

private struct DocumentPicker: UIViewControllerRepresentable {
    let onPick: (URL) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [UTType.data], asCopy: true)
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = false
        return picker
    }
    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL) -> Void
        init(onPick: @escaping (URL) -> Void) { self.onPick = onPick }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            if let url = urls.first { onPick(url) }
        }
    }
}

private struct LutMessage: Identifiable {
    let text: String
    var id: String { text }
}
