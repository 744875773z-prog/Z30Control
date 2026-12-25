//
//  ColorGradeView.swift
//  Z30Control
//
//  v1.0.54：底部「调色」标签。PHPicker 导入手机照片（多选、免整本相册授权），
//  图库照片也可送进来。滑杆拖动实时渲染，长按看原图，撤销/重做，
//  直方图+溢出警告，预设自存/批量套用，原尺寸导出保留 EXIF。
//  选择器全部走 UIKit 直呈（v1.0.51 验证过的呈现方式），不套 SwiftUI sheet。
//

import SwiftUI
import UIKit
import PhotosUI
import UniformTypeIdentifiers

/// v1.0.59：调色页深色主题（LR 式），只作用于调色页。
private enum GradeDark {
    static let bgPure = Color(red: 0.07, green: 0.07, blue: 0.08)
    static let surfaceCard = Color(red: 0.13, green: 0.13, blue: 0.14)
    static let bgSubtle = Color(red: 0.20, green: 0.20, blue: 0.22)
    static let borderDim = Color.white.opacity(0.14)
    static let textPrimary = Color.white
    static let textSecondary = Color.white.opacity(0.72)
    static let textTertiary = Color.white.opacity(0.5)
    static let accentBlueLight = Color(red: 0.16, green: 0.28, blue: 0.45)
}

struct GradePhoto: Identifiable {
    let id: UUID
    let filename: String
    var fileURL: URL?
    private var fallbackData: Data?
    var thumb: UIImage?
    var recipe = GradeRecipe()

    init(filename: String, data: Data, id: UUID = UUID()) {
        self.id = id
        self.filename = filename
        if let url = ColorGradeEngine.saveTempSource(data: data, id: id, filename: filename) {
            self.fileURL = url
            self.fallbackData = nil
        } else {
            self.fileURL = nil
            self.fallbackData = data
        }
    }

    func makeSource() -> ColorGradeEngine.Source? {
        if let url = fileURL, let data = try? Data(contentsOf: url, options: .mappedIfSafe) {
            return ColorGradeEngine.Source(id: id, filename: filename, data: data)
        }
        if let data = fallbackData {
            return ColorGradeEngine.Source(id: id, filename: filename, data: data)
        }
        return nil
    }
}

private enum GradeTool: String, CaseIterable {
    case crop = "裁剪"
    case basic = "调节"
    case color = "色彩"
    case hsl = "HSL"
    case curves = "曲线"
    case wheels = "色轮"
    case local = "局部"
    case detail = "细节"
    case effects = "效果"
    case lut = "LUT"
    case presets = "预设"

    var icon: String {
        switch self {
        case .basic: return "sun.max"
        case .color: return "paintpalette"
        case .hsl: return "circle.grid.3x3"
        case .curves: return "chart.xyaxis.line"
        case .wheels: return "record.circle"
        case .local: return "circle.lefthalf.fill"
        case .crop: return "crop"
        case .detail: return "wand.and.stars"
        case .effects: return "sparkles"
        case .lut: return "film"
        case .presets: return "bookmark"
        }
    }
}

/// 调色会话常驻：切标签页面会重建，照片和配方放这里不丢。
final class GradeSession: ObservableObject {
    static let shared = GradeSession()
    @Published var photos: [GradePhoto] = []
    @Published var selectedID: UUID?
    private init() {}
}

public struct ColorGradeView: View {
    @ObservedObject private var inbox = GradeInbox.shared
    @ObservedObject private var session = GradeSession.shared
    private var photos: [GradePhoto] {
        get { session.photos }
        nonmutating set { session.photos = newValue }
    }
    private var selectedID: UUID? {
        get { session.selectedID }
        nonmutating set { session.selectedID = newValue }
    }
    @State private var tool: GradeTool = .basic
    @State private var preview: UIImage?
    @State private var originalPreview: UIImage?
    @State private var histogram = ColorGradeEngine.Histogram()
    @State private var showOriginal = false
    @State private var message: String?
    @State private var busyText: String?
    @State private var undoStack: [GradeRecipe] = []
    @State private var redoStack: [GradeRecipe] = []
    @State private var renderToken = 0
    @State private var renderTokenBox = RenderTokenBox()
    @State private var hslColor = 0
    @State private var curveChannel = 0 // 0 RGB 1 R 2 G 3 B
    @State private var wheelTarget = 0  // 0 阴影 1 中间调 2 高光
    @State private var presets: [GradePreset] = []
    @State private var newPresetName = ""
    @State private var builtinPresets: [BuiltinLutPreset] = []
    // v1.0.55：大图预览/缩放/局部/裁剪
    @State private var chromeVisible = true
    @State private var panelCollapsed = false
    @State private var selectedMaskID: String?
    @State private var showMaskOverlay = true
    @State private var brushRadius: Double = 0.06
    @State private var brushErase = false
    @State private var hiResPreview = false
    @State private var resetZoomToken = 0
    @State private var showExportSheet = false
    private static let renderQueue = DispatchQueue(label: "grade.render", qos: .userInitiated)

    public init() {}

    private var selectedIndex: Int? { photos.firstIndex { $0.id == selectedID } }
    private var previewMaxDimension: CGFloat {
        ProcessInfo.processInfo.physicalMemory <= 3_221_225_472 ? 1024 : 1400
    }

    public var body: some View {
        Group {
            if photos.isEmpty {
                VStack(spacing: 0) {
                    headerBar
                    emptyState
                }
            } else if chromeVisible {
                // v1.0.58 Lightroom 式：顶栏/照片/胶片/面板/工具条全在流内，
                // 面板展开照片让位缩小（完整可见），收起照片变大，绝不浮盖。
                GeometryReader { geo in
                    VStack(spacing: 0) {
                        headerBar
                        photoArea
                        if photos.count > 1 { photoStrip }
                        if !panelCollapsed {
                            toolPanel(height: geo.size.height * 0.32)
                        }
                        toolBar
                    }
                }
            } else {
                // 单击照片纯看图：全屏，再点一下恢复
                photoArea
            }
        }
        .background(GradeDark.bgPure.ignoresSafeArea())
        .onAppear {
            presets = ColorGradeEngine.shared.loadPresets()
            if builtinPresets.isEmpty {
                builtinPresets = CubeToYf4Converter.shared.loadPresets()
            }
            consumeInbox()
            if preview == nil { scheduleRender() }
        }
        .onChange(of: inbox.pending?.filename) { _ in consumeInbox() }
        .alert(item: Binding(get: { message.map { GradeMessage(text: $0) } },
                             set: { _ in message = nil })) { item in
            Alert(title: Text("调色"), message: Text(item.text),
                  dismissButton: .default(Text("知道了")))
        }
        .actionSheet(isPresented: $showExportSheet) {
            var buttons: [ActionSheet.Button] = [
                .default(Text("当前张 · 原尺寸 (100% 质量)")) {
                    exportCurrent(maxDimension: nil, quality: 1.0)
                },
                .default(Text("当前张 · 原尺寸 (92% 均衡体积)")) {
                    exportCurrent(maxDimension: nil, quality: 0.92)
                },
                .default(Text("当前张 · 长边 2048px (社交分享)")) {
                    exportCurrent(maxDimension: 2048, quality: 0.92)
                }
            ]
            if photos.count > 1 {
                buttons.append(.default(Text("全部 \(photos.count) 张 · 原尺寸 (92%)")) {
                    exportPhotos(photos, maxDimension: nil, quality: 0.92)
                })
            }
            buttons.append(.cancel(Text("取消")))
            return ActionSheet(title: Text("导出成片到相册"), message: Text("原图不会被修改，均保留拍摄参数"), buttons: buttons)
        }
    }

    // MARK: 顶栏

    private var headerBar: some View {
        HStack(spacing: 6) {
            Spacer()
            if !photos.isEmpty {
                headerButton(icon: "arrow.uturn.backward", enabled: !undoStack.isEmpty) { undo() }
                headerButton(icon: "arrow.uturn.forward", enabled: !redoStack.isEmpty) { redo() }
                headerButton(icon: "arrow.counterclockwise", enabled: true) {
                    // v1.0.61：一键清全部配方（含几何）+ 清自动恢复记录 + 回全图，
                    // 否则重进这张图旧配方又被恢复回来
                    pushUndo()
                    if let idx = selectedIndex {
                        ColorGradeEngine.shared.clearSavedRecipe(for: photos[idx].filename)
                    }
                    originalPreview = nil
                    mutateRecipe { $0 = GradeRecipe() }
                    resetZoomToken += 1
                }
                // 按住看原图（LR 对比），松手恢复
                Image(systemName: "eye")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundColor(showOriginal ? .white : NikonTheme.accentBlue)
                    .frame(width: 36, height: 36)
                    .background(showOriginal ? NikonTheme.accentBlue : GradeDark.accentBlueLight)
                    .cornerRadius(10)
                    .gesture(DragGesture(minimumDistance: 0)
                        .onChanged { _ in showOriginal = true }
                        .onEnded { _ in showOriginal = false })
                HistogramView(histogram: histogram)
                    .frame(width: 84, height: 34)
                    .background(Color.black.opacity(0.85))
                    .cornerRadius(8)
            }
            Button(action: { importFromLibrary() }) {
                HStack(spacing: 4) {
                    Image(systemName: "plus")
                    if photos.isEmpty { Text("导入") }
                }
                .font(.system(size: 14, weight: .bold))
                .foregroundColor(.white)
                .padding(.horizontal, photos.isEmpty ? 14 : 10).padding(.vertical, 8)
                .background(NikonTheme.accentBlue).cornerRadius(10)
            }
            if !photos.isEmpty {
                Button(action: { showExportSheet = true }) {
                    Text(busyText == nil ? "导出" : "导出中…")
                        .font(.system(size: 14, weight: .bold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundColor(.white)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(busyText == nil ? NikonTheme.readyGreen : GradeDark.textTertiary)
                        .cornerRadius(10)
                }
                .disabled(busyText != nil)
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 8)
        .padding(.bottom, 10)
        .background(GradeDark.bgPure)
    }

    private func headerButton(icon: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .bold))
                .foregroundColor(enabled ? NikonTheme.accentBlue : GradeDark.textTertiary.opacity(0.4))
                .frame(width: 36, height: 36)
                .background(GradeDark.accentBlueLight)
                .cornerRadius(10)
        }
        .disabled(!enabled)
    }

    private var emptyState: some View {
        VStack(spacing: 18) {
            Spacer()
            Image(systemName: "slider.horizontal.3")
                .font(.system(size: 54))
                .foregroundColor(NikonTheme.accentBlue.opacity(0.45))
            Text("还没有照片")
                .font(.system(size: 18, weight: .black))
                .foregroundColor(GradeDark.textPrimary)
            Text("从手机相册选照片进来调色，可多选批量套用；\n相机图库里点照片的「调色」也能送进来。")
                .font(.system(size: 13))
                .foregroundColor(GradeDark.textSecondary)
                .multilineTextAlignment(.center)
            Button(action: { importFromLibrary() }) {
                HStack(spacing: 6) {
                    Image(systemName: "photo.on.rectangle.angled")
                    Text("从相册选照片")
                }
                .font(.system(size: 16, weight: .bold))
                .foregroundColor(.white)
                .padding(.horizontal, 26).padding(.vertical, 13)
                .background(NikonTheme.accentBlue).cornerRadius(13)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 24)
    }

    // MARK: 照片区 + 直方图

    private var overlayMode: GradeOverlayMode {
        if tool == .local, let mask = selectedMask {
            return .mask(mask, showOverlay: showMaskOverlay,
                         brushRadius: brushRadius, brushErase: brushErase)
        }
        if tool == .crop {
            return .crop(currentRecipe.crop)
        }
        return .none
    }

    private var photoArea: some View {
        ZStack(alignment: .topTrailing) {
            GradePhotoCanvas(
                image: showOriginal ? originalPreview : preview,
                photoID: selectedID,
                overlayMode: overlayMode,
                resetZoomToken: resetZoomToken,
                onTapChrome: {
                    withAnimation(.easeInOut(duration: 0.2)) { chromeVisible.toggle() }
                },
                onLongPressOriginal: { showOriginal = $0 },
                onZoomRatio: { ratio in
                    if ratio > 1.6, !hiResPreview {
                        hiResPreview = true
                        scheduleRender()
                    } else if ratio <= 1.05, hiResPreview {
                        hiResPreview = false
                        scheduleRender()
                    }
                },
                onEditBegin: { if dragStartRecipe == nil { dragStartRecipe = currentRecipe } },
                onMaskChange: { mask, commit in
                    mutateRecipe(render: mask.hasAdjustment) { recipe in
                        if let i = recipe.masks.firstIndex(where: { $0.id == mask.id }) {
                            recipe.masks[i] = mask
                        }
                    }
                    if commit { pushUndoSnapshot() }
                },
                onCropChange: { crop, commit in
                    // 裁剪工具里预览不套 rect，只重绘框；离开工具才重渲染
                    mutateRecipe(render: false) { $0.crop = crop }
                    if commit {
                        originalPreview = nil
                        pushUndoSnapshot()
                    }
                }
            )
            .background(Color.black)
            if preview == nil {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if chromeVisible {
                VStack {
                    HStack(spacing: 6) {
                        if histogram.clipShadowPct > 0.05 {
                            clipBadge(text: "暗部溢出 \(String(format: "%.1f", histogram.clipShadowPct))%",
                                      color: .blue)
                        }
                        if histogram.clipHighlightPct > 0.05 {
                            clipBadge(text: "高光溢出 \(String(format: "%.1f", histogram.clipHighlightPct))%",
                                      color: .red)
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 10)
                    .padding(.top, 8)
                    Spacer()
                }
                VStack {
                    Spacer()
                    HStack {
                        if showOriginal {
                            Text("原图")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 8).padding(.vertical, 4)
                                .background(Color.black.opacity(0.5)).cornerRadius(6)
                        }
                        Button(action: { resetZoomToken += 1 }) {
                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundColor(.white)
                                .frame(width: 30, height: 30)
                                .background(Color.black.opacity(0.45)).cornerRadius(8)
                        }
                        Spacer()
                        if let busyText = busyText {
                            Text(busyText)
                                .font(.system(size: 11, weight: .bold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 8).padding(.vertical, 4)
                                .background(Color.black.opacity(0.5)).cornerRadius(6)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 10)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
    }

    private func clipBadge(text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .bold))
            .foregroundColor(.white)
            .padding(.horizontal, 6).padding(.vertical, 3)
            .background(color.opacity(0.85)).cornerRadius(5)
    }

    private var photoStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(photos) { photo in
                    Button(action: { select(photo.id) }) {
                        Group {
                            if let thumb = photo.thumb {
                                Image(uiImage: thumb).resizable().scaledToFill()
                            } else {
                                Rectangle().fill(GradeDark.bgSubtle)
                            }
                        }
                        .frame(width: 44, height: 44)
                        .clipped().cornerRadius(8)
                        .overlay(RoundedRectangle(cornerRadius: 8)
                            .stroke(photo.id == selectedID ? NikonTheme.accentBlue : Color.clear, lineWidth: 2.5))
                    }
                }
                Button(action: { importFromLibrary() }) {
                    Image(systemName: "plus")
                        .font(.system(size: 18, weight: .bold))
                        .foregroundColor(NikonTheme.accentBlue)
                        .frame(width: 44, height: 44)
                        .background(GradeDark.accentBlueLight).cornerRadius(8)
                }
                if photos.count > 1 {
                    Button(action: { exportAll() }) {
                        Text("全部导出")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundColor(NikonTheme.accentBlue)
                            .padding(.horizontal, 12).frame(height: 44)
                            .background(GradeDark.accentBlueLight).cornerRadius(8)
                    }
                    .disabled(busyText != nil)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
        .background(GradeDark.bgPure)
    }

    // MARK: 工具区

    private func toolPanel(height: CGFloat) -> some View {
        VStack(spacing: 0) {
            HStack {
                Text(tool.rawValue)
                    .font(.system(size: 15, weight: .black))
                    .foregroundColor(GradeDark.textPrimary)
                Spacer()
                Button(action: {
                    withAnimation(.easeInOut(duration: 0.25)) { panelCollapsed = true }
                }) {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundColor(NikonTheme.accentBlue)
                        .frame(width: 36, height: 28)
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 8)
            ScrollView(showsIndicators: false) {
            VStack(spacing: 14) {
                switch tool {
                case .basic: basicPanel
                case .color: colorPanel
                case .hsl: hslPanel
                case .curves: curvesPanel
                case .wheels: wheelsPanel
                case .local: localPanel
                case .crop: cropPanel
                case .detail: detailPanel
                case .effects: effectsPanel
                case .lut: lutPanel
                case .presets: presetsPanel
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            }
        }
        .frame(height: height)
        .background(GradeDark.surfaceCard)
        .overlay(Rectangle().frame(height: 1).foregroundColor(GradeDark.borderDim), alignment: .top)
    }

    private var toolBar: some View {
        HStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    ForEach(GradeTool.allCases, id: \.self) { item in
                        Button(action: {
                            NikonTheme.triggerHaptic(style: .light)
                            let old = tool
                            withAnimation(.easeInOut(duration: 0.25)) {
                                if item == tool && !panelCollapsed {
                                    panelCollapsed = true
                                } else {
                                    tool = item
                                    panelCollapsed = false
                                }
                            }
                            if old == .crop || item == .crop {
                                originalPreview = nil
                                scheduleRender()
                            }
                        }) {
                            VStack(spacing: 3) {
                                Image(systemName: item.icon)
                                    .font(.system(size: 19, weight: tool == item ? .bold : .medium))
                                Text(item.rawValue)
                                    .font(.system(size: 10, weight: tool == item ? .bold : .medium))
                            }
                            .foregroundColor(tool == item ? NikonTheme.accentBlue : GradeDark.textTertiary)
                            .frame(width: 56)
                            .padding(.vertical, 7)
                            .background(tool == item ? GradeDark.accentBlueLight : Color.clear)
                            .cornerRadius(10)
                        }
                    }
                }
                .padding(.horizontal, 8)
            }
            Button(action: {
                withAnimation(.easeInOut(duration: 0.2)) { panelCollapsed.toggle() }
            }) {
                Image(systemName: panelCollapsed ? "chevron.up" : "chevron.down")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(NikonTheme.accentBlue)
                    .frame(width: 38, height: 44)
            }
        }
        .padding(.vertical, 4)
        .background(GradeDark.surfaceCard)
        .overlay(Rectangle().frame(height: 1).foregroundColor(GradeDark.borderDim), alignment: .top)
    }

    // MARK: 各工具组

    private var basicPanel: some View {
        VStack(spacing: 14) {
            sliderRow("曝光", keyPath: \.exposure, range: -5...5, format: "%+.2f EV")
            sliderRow("对比度", keyPath: \.contrast)
            sliderRow("高光", keyPath: \.highlights)
            sliderRow("阴影", keyPath: \.shadows)
            sliderRow("白色", keyPath: \.whites)
            sliderRow("黑色", keyPath: \.blacks)
        }
    }

    private var colorPanel: some View {
        VStack(spacing: 14) {
            sliderRow("色温", keyPath: \.temperatureK, range: 2500...10000, format: "%.0f K", resetValue: 6500)
            sliderRow("色调", keyPath: \.tint)
            sliderRow("自然饱和", keyPath: \.vibrance)
            sliderRow("饱和度", keyPath: \.saturation)
            Divider()
            HStack {
                Text("黑白").font(.system(size: 14, weight: .bold))
                    .foregroundColor(GradeDark.textPrimary)
                Spacer()
                Toggle("", isOn: recipeBinding(\.bwEnabled))
                    .labelsHidden()
            }
            if currentRecipe.bwEnabled {
                ForEach(Array(["红", "黄", "绿", "青", "蓝", "品红"].enumerated()), id: \.offset) { pair in
                    sliderRow(pair.element, value: bwWeightBinding(pair.offset))
                }
                sliderRow("染色色相", keyPath: \.bwTintHue, range: 0...360, format: "%.0f°", resetValue: 40)
                sliderRow("染色强度", keyPath: \.bwTintSat, range: 0...100, format: "%.0f")
            }
        }
    }

    private var hslPanel: some View {
        VStack(spacing: 14) {
            HStack(spacing: 8) {
                ForEach(Array(["红", "橙", "黄", "绿", "青", "蓝", "紫", "品红"].enumerated()), id: \.offset) { pair in
                    Button(action: { hslColor = pair.offset }) {
                        Text(pair.element)
                            .font(.system(size: 13, weight: .bold))
                            .foregroundColor(hslColor == pair.offset ? .white : GradeDark.textSecondary)
                            .frame(maxWidth: .infinity).padding(.vertical, 8)
                            .background(hslColor == pair.offset ? hslDotColor(pair.offset) : GradeDark.bgSubtle)
                            .cornerRadius(9)
                    }
                }
            }
            sliderRow("色相", value: hslBinding(0))
            sliderRow("饱和度", value: hslBinding(1))
            sliderRow("明度", value: hslBinding(2))
            Text("只动选中的颜色范围，交界羽化过渡；肤色在橙色里。")
                .font(.system(size: 12)).foregroundColor(GradeDark.textTertiary)
        }
    }

    private func hslDotColor(_ index: Int) -> Color {
        [Color.red, .orange, .yellow, .green, Color(red: 0, green: 0.8, blue: 0.9), .blue, .purple, .pink][index]
    }

    private var curvesPanel: some View {
        VStack(spacing: 14) {
            HStack(spacing: 8) {
                ForEach(Array(["RGB", "红", "绿", "蓝"].enumerated()), id: \.offset) { pair in
                    Button(action: { curveChannel = pair.offset }) {
                        Text(pair.element)
                            .font(.system(size: 13, weight: .bold))
                            .foregroundColor(curveChannel == pair.offset ? .white : GradeDark.textSecondary)
                            .frame(maxWidth: .infinity).padding(.vertical, 8)
                            .background(curveChannel == pair.offset ? NikonTheme.accentBlue : GradeDark.bgSubtle)
                            .cornerRadius(9)
                    }
                }
                Button("重置曲线") {
                    pushUndo()
                    mutateRecipe { recipe in
                        let identity = [CurvePoint(x: 0, y: 0), CurvePoint(x: 1, y: 1)]
                        recipe.curveRGB = identity; recipe.curveR = identity
                        recipe.curveG = identity; recipe.curveB = identity
                    }
                }
                .font(.system(size: 13, weight: .bold))
                .foregroundColor(NikonTheme.accentBlue)
            }
            CurveEditorView(points: curveBinding, histogram: histogram,
                            onBegin: { if dragStartRecipe == nil { dragStartRecipe = currentRecipe } },
                            onCommit: { pushUndoSnapshot() })
                .frame(height: 240)
            Text("拖点调曲线，点空白加点，双击点删点。")
                .font(.system(size: 12)).foregroundColor(GradeDark.textTertiary)
            Divider()
            Text("色阶").font(.system(size: 14, weight: .black))
                .foregroundColor(GradeDark.textPrimary)
                .frame(maxWidth: .infinity, alignment: .leading)
            sliderRow("输入黑点", keyPath: \.levelsBlack, range: 0...100, format: "%.0f")
            sliderRow("输入白点", keyPath: \.levelsWhite, range: 0...100, format: "%.0f")
            sliderRow("中间调", keyPath: \.levelsGamma)
            sliderRow("输出黑点", keyPath: \.levelsOutBlack, range: 0...100, format: "%.0f")
            sliderRow("输出白点", keyPath: \.levelsOutWhite, range: 0...100, format: "%.0f")
        }
    }

    private var wheelsPanel: some View {
        VStack(spacing: 14) {
            HStack(spacing: 8) {
                ForEach(Array(["阴影", "中间调", "高光"].enumerated()), id: \.offset) { pair in
                    Button(action: { wheelTarget = pair.offset }) {
                        Text(pair.element)
                            .font(.system(size: 13, weight: .bold))
                            .foregroundColor(wheelTarget == pair.offset ? .white : GradeDark.textSecondary)
                            .frame(maxWidth: .infinity).padding(.vertical, 8)
                            .background(wheelTarget == pair.offset ? NikonTheme.accentBlue : GradeDark.bgSubtle)
                            .cornerRadius(9)
                    }
                }
            }
            ColorWheelView(hue: wheelHueBinding, saturation: wheelSatBinding,
                           onBegin: { if dragStartRecipe == nil { dragStartRecipe = currentRecipe } },
                           onCommit: { pushUndoSnapshot() })
                .frame(width: 210, height: 210)
            sliderRow("平衡", keyPath: \.splitBalance)
            Button("清除色轮") {
                pushUndo()
                mutateRecipe { recipe in
                    recipe.splitShadowSat = 0; recipe.splitMidSat = 0; recipe.splitHighSat = 0
                }
            }
            .font(.system(size: 13, weight: .bold))
            .foregroundColor(NikonTheme.accentBlue)
            Text("在色轮上拖：方向选颜色，离中心越远染色越重。")
                .font(.system(size: 12)).foregroundColor(GradeDark.textTertiary)
        }
    }

    // MARK: 局部调整

    private var selectedMask: LocalMask? {
        currentRecipe.masks.first { $0.id == selectedMaskID } ?? currentRecipe.masks.first
    }

    private func addMask(kind: String) {
        pushUndo()
        var mask = LocalMask()
        mask.kind = kind
        let names = ["linear": "线性渐变", "radial": "径向", "brush": "画笔"]
        let count = currentRecipe.masks.filter { $0.kind == kind }.count + 1
        mask.name = "\(names[kind] ?? "蒙版")\(count)"
        mutateRecipe(render: false) { $0.masks.append(mask) }
        selectedMaskID = mask.id
    }

    private func maskBinding(_ keyPath: WritableKeyPath<LocalMask, Double>) -> Binding<Double> {
        Binding(
            get: { selectedMask?[keyPath: keyPath] ?? 0 },
            set: { v in
                guard let id = selectedMask?.id else { return }
                mutateRecipe { recipe in
                    if let i = recipe.masks.firstIndex(where: { $0.id == id }) {
                        recipe.masks[i][keyPath: keyPath] = v
                    }
                }
            }
        )
    }

    private var localPanel: some View {
        VStack(spacing: 14) {
            HStack(spacing: 8) {
                ForEach(Array([("linear", "线性渐变"), ("radial", "径向"), ("brush", "画笔")].enumerated()),
                        id: \.offset) { pair in
                    Button(action: { addMask(kind: pair.element.0) }) {
                        HStack(spacing: 4) {
                            Image(systemName: "plus")
                            Text(pair.element.1)
                        }
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(NikonTheme.accentBlue)
                        .frame(maxWidth: .infinity).padding(.vertical, 8)
                        .background(GradeDark.accentBlueLight).cornerRadius(9)
                    }
                }
            }
            if currentRecipe.masks.isEmpty {
                Text("还没有蒙版。加一个线性渐变压暗天空、径向提亮主体，或用画笔涂抹局部，再拉下面的滑杆只调这一块。")
                    .font(.system(size: 13)).foregroundColor(GradeDark.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(currentRecipe.masks) { mask in
                            Button(action: { selectedMaskID = mask.id }) {
                                Text(mask.name + (mask.inverted ? " · 反选" : ""))
                                    .font(.system(size: 13, weight: .bold))
                                    .foregroundColor(selectedMask?.id == mask.id ? .white : GradeDark.textSecondary)
                                    .padding(.horizontal, 12).padding(.vertical, 8)
                                    .background(selectedMask?.id == mask.id ? NikonTheme.accentBlue : GradeDark.bgSubtle)
                                    .cornerRadius(9)
                            }
                        }
                    }
                }
                if let mask = selectedMask {
                    HStack(spacing: 10) {
                        Toggle("显示蒙版", isOn: $showMaskOverlay)
                            .font(.system(size: 13, weight: .bold))
                        Toggle("反选", isOn: Binding(
                            get: { mask.inverted },
                            set: { v in
                                pushUndo()
                                mutateRecipe { recipe in
                                    if let i = recipe.masks.firstIndex(where: { $0.id == mask.id }) {
                                        recipe.masks[i].inverted = v
                                    }
                                }
                            }))
                            .font(.system(size: 13, weight: .bold))
                        Spacer()
                        Button(action: {
                            pushUndo()
                            mutateRecipe { $0.masks.removeAll { $0.id == mask.id } }
                            selectedMaskID = currentRecipe.masks.first?.id
                        }) {
                            Image(systemName: "trash").foregroundColor(.red)
                        }
                    }
                    Text(mask.kind == "brush"
                         ? "在照片上涂抹要调整的区域（双指可缩放）。"
                         : mask.kind == "linear"
                            ? "拖照片上的两个圆点定渐变范围，拖中间整体移动。"
                            : "拖中心移动，拖右/下圆点改椭圆大小。")
                        .font(.system(size: 12)).foregroundColor(GradeDark.textTertiary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if mask.kind == "brush" {
                        sliderRow("画笔大小", value: $brushRadius, range: 0.01...0.2,
                                  format: "%.2f", resetValue: 0.06)
                        HStack(spacing: 8) {
                            ForEach(Array([("涂抹", false), ("擦除", true)].enumerated()), id: \.offset) { pair in
                                Button(action: { brushErase = pair.element.1 }) {
                                    Text(pair.element.0)
                                        .font(.system(size: 13, weight: .bold))
                                        .foregroundColor(brushErase == pair.element.1 ? .white : GradeDark.textSecondary)
                                        .frame(maxWidth: .infinity).padding(.vertical, 8)
                                        .background(brushErase == pair.element.1 ? NikonTheme.accentBlue : GradeDark.bgSubtle)
                                        .cornerRadius(9)
                                }
                            }
                            Button("清空涂抹") {
                                pushUndo()
                                mutateRecipe { recipe in
                                    if let i = recipe.masks.firstIndex(where: { $0.id == mask.id }) {
                                        recipe.masks[i].strokes = []
                                    }
                                }
                            }
                            .font(.system(size: 13, weight: .bold))
                            .foregroundColor(NikonTheme.accentBlue)
                        }
                    }
                    sliderRow("羽化", value: maskBinding(\.feather), range: 0...100, format: "%.0f", resetValue: 50)
                    Divider()
                    sliderRow("曝光", value: maskBinding(\.exposure))
                    sliderRow("对比度", value: maskBinding(\.contrast))
                    sliderRow("高光", value: maskBinding(\.highlights))
                    sliderRow("阴影", value: maskBinding(\.shadows))
                    sliderRow("饱和度", value: maskBinding(\.saturation))
                    sliderRow("色温", value: maskBinding(\.temperature))
                    sliderRow("清晰度", value: maskBinding(\.clarity))
                    sliderRow("锐化", value: maskBinding(\.sharpen), range: 0...100, format: "%.0f")
                }
            }
        }
    }

    // MARK: 裁剪

    private func applyCropRatio(_ ratio: Double?) {
        pushUndo()
        let aspect: Double
        if let preview = preview, preview.size.height > 0 {
            aspect = Double(preview.size.width / preview.size.height)
        } else {
            aspect = 1.5
        }
        mutateRecipe(render: false) { recipe in
            guard let ratio = ratio else {
                recipe.crop.x = 0; recipe.crop.y = 0; recipe.crop.w = 1; recipe.crop.h = 1
                return
            }
            // 归一化 w/h = 像素比 / 图宽高比
            let k = ratio / aspect
            if k >= 1 {
                recipe.crop.w = 1; recipe.crop.h = 1 / k
            } else {
                recipe.crop.h = 1; recipe.crop.w = k
            }
            recipe.crop.x = (1 - recipe.crop.w) / 2
            recipe.crop.y = (1 - recipe.crop.h) / 2
        }
    }

    private var cropPanel: some View {
        VStack(spacing: 14) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Array([("自由", 0.0), ("1:1", 1.0), ("4:5", 0.8), ("3:2", 1.5),
                                   ("4:3", 4.0 / 3.0), ("16:9", 16.0 / 9.0), ("9:16", 9.0 / 16.0)].enumerated()),
                            id: \.offset) { pair in
                        Button(action: { applyCropRatio(pair.element.1 == 0 ? nil : pair.element.1) }) {
                            Text(pair.element.0)
                                .font(.system(size: 13, weight: .bold))
                                .foregroundColor(GradeDark.textPrimary)
                                .padding(.horizontal, 14).padding(.vertical, 8)
                                .background(GradeDark.bgSubtle).cornerRadius(9)
                        }
                    }
                }
            }
            HStack(spacing: 8) {
                Button(action: {
                    pushUndo()
                    originalPreview = nil
                    mutateRecipe { $0.crop.rotation90 = ($0.crop.rotation90 + 1) % 4 }
                }) {
                    HStack(spacing: 4) {
                        Image(systemName: "rotate.right")
                        Text("旋转 90°")
                    }
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(NikonTheme.accentBlue)
                    .frame(maxWidth: .infinity).padding(.vertical, 9)
                    .background(GradeDark.accentBlueLight).cornerRadius(9)
                }
                Button(action: {
                    pushUndo()
                    originalPreview = nil
                    mutateRecipe { $0.crop.flipH.toggle() }
                }) {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.left.and.right")
                        Text("水平翻转")
                    }
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(NikonTheme.accentBlue)
                    .frame(maxWidth: .infinity).padding(.vertical, 9)
                    .background(GradeDark.accentBlueLight).cornerRadius(9)
                }
                Button(action: {
                    pushUndo()
                    originalPreview = nil
                    mutateRecipe { $0.crop = CropSettings() }
                }) {
                    Text("重置裁剪")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(NikonTheme.accentBlue)
                        .frame(maxWidth: .infinity).padding(.vertical, 9)
                        .background(GradeDark.accentBlueLight).cornerRadius(9)
                }
            }
            sliderRow("拉直", value: Binding(
                get: { currentRecipe.crop.straighten },
                set: { v in
                    originalPreview = nil
                    mutateRecipe { $0.crop.straighten = v }
                }), range: -45...45, format: "%+.1f°")
            Text("拖裁剪框四角改大小，拖框内移动；比例按钮居中套框后再微调。裁剪非破坏性，导出才真正切。")
                .font(.system(size: 12)).foregroundColor(GradeDark.textTertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var detailPanel: some View {
        VStack(spacing: 14) {
            sliderRow("清晰度", keyPath: \.clarity)
            sliderRow("去雾", keyPath: \.dehaze)
            sliderRow("锐化", keyPath: \.sharpen, range: 0...100, format: "%.0f")
            sliderRow("降噪", keyPath: \.noise, range: 0...100, format: "%.0f")
        }
    }

    private var effectsPanel: some View {
        VStack(spacing: 14) {
            sliderRow("暗角", keyPath: \.vignette)
            sliderRow("颗粒", keyPath: \.grain, range: 0...100, format: "%.0f")
            Divider()
            Text("渐变映射").font(.system(size: 14, weight: .black))
                .foregroundColor(GradeDark.textPrimary)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 8) {
                ForEach(Array(["关", "暖双色调", "冷双色调", "胶片青橙"].enumerated()), id: \.offset) { pair in
                    Button(action: {
                        pushUndo()
                        mutateRecipe { $0.gradientIndex = pair.offset }
                    }) {
                        Text(pair.element)
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(currentRecipe.gradientIndex == pair.offset ? .white : GradeDark.textSecondary)
                            .frame(maxWidth: .infinity).padding(.vertical, 8)
                            .background(currentRecipe.gradientIndex == pair.offset ? NikonTheme.accentBlue : GradeDark.bgSubtle)
                            .cornerRadius(9)
                    }
                }
            }
            if currentRecipe.gradientIndex > 0 {
                sliderRow("强度", keyPath: \.gradientStrength, range: 0...100, format: "%.0f", resetValue: 60)
            }
        }
    }

    private var lutPanel: some View {
        VStack(spacing: 14) {
            HStack(spacing: 8) {
                Button(action: {
                    pushUndo()
                    mutateRecipe { $0.lutPresetID = nil; $0.lutCustomFile = nil }
                }) {
                    Text("无 LUT")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(!currentRecipe.hasLUT ? .white : GradeDark.textSecondary)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(!currentRecipe.hasLUT ? NikonTheme.accentBlue : GradeDark.bgSubtle)
                        .cornerRadius(9)
                }
                Button(action: { importCube() }) {
                    HStack(spacing: 4) {
                        Image(systemName: "square.and.arrow.down")
                        Text("导入 .cube")
                    }
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(NikonTheme.accentBlue)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(GradeDark.accentBlueLight).cornerRadius(9)
                }
                Spacer()
            }
            if let custom = currentRecipe.lutCustomFile {
                Text("当前自带 LUT：\(custom)")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(GradeDark.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                ForEach(builtinPresets) { preset in
                    Button(action: {
                        pushUndo()
                        mutateRecipe { recipe in
                            recipe.lutPresetID = preset.id
                            recipe.lutCustomFile = nil
                        }
                    }) {
                        Text(preset.zh)
                            .font(.system(size: 13, weight: .bold))
                            .foregroundColor(currentRecipe.lutPresetID == preset.id ? .white : GradeDark.textPrimary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 12).padding(.vertical, 10)
                            .background(currentRecipe.lutPresetID == preset.id ? NikonTheme.accentBlue : GradeDark.bgSubtle)
                            .cornerRadius(10)
                    }
                }
            }
            if currentRecipe.hasLUT {
                sliderRow("LUT 强度", keyPath: \.lutStrength, range: 0...100, format: "%.0f", resetValue: 100)
            }
        }
    }

    private var presetsPanel: some View {
        VStack(spacing: 14) {
            HStack(spacing: 8) {
                TextField("预设名字", text: $newPresetName)
                    .font(.system(size: 14))
                    .foregroundColor(GradeDark.textPrimary)
                    .colorScheme(.dark)
                    .padding(.horizontal, 12).padding(.vertical, 10)
                    .background(GradeDark.bgSubtle).cornerRadius(10)
                Button("存当前配方") { savePreset() }
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(NikonTheme.accentBlue).cornerRadius(10)
            }
            if presets.isEmpty {
                Text("还没有自存预设。调好一张，存下来就能一键套到其他照片。")
                    .font(.system(size: 13)).foregroundColor(GradeDark.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            ForEach(presets) { preset in
                HStack(spacing: 10) {
                    Button(action: {
                        pushUndo()
                        mutateRecipe { $0 = preset.recipe }
                    }) {
                        Text(preset.name)
                            .font(.system(size: 14, weight: .bold))
                            .foregroundColor(GradeDark.textPrimary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 12).padding(.vertical, 11)
                            .background(GradeDark.bgSubtle).cornerRadius(10)
                    }
                    Button(action: { deletePreset(preset) }) {
                        Image(systemName: "trash")
                            .foregroundColor(.red)
                            .frame(width: 40, height: 40)
                            .background(Color.red.opacity(0.08)).cornerRadius(10)
                    }
                }
            }
            Divider()
            Button(action: { applyCurrentToAll() }) {
                HStack(spacing: 6) {
                    Image(systemName: "square.stack.3d.up")
                    Text("把当前配方套到全部 \(photos.count) 张")
                }
                .font(.system(size: 14, weight: .bold))
                .foregroundColor(.white)
                .frame(maxWidth: .infinity).padding(.vertical, 12)
                .background(photos.count > 1 ? NikonTheme.accentBlue : GradeDark.textTertiary.opacity(0.5))
                .cornerRadius(11)
            }
            .disabled(photos.count <= 1)
            Text("导出在右上角；多张时照片条右侧有「全部导出」。原图不动，导出存相册副本并保留拍摄参数。")
                .font(.system(size: 12)).foregroundColor(GradeDark.textTertiary)
        }
    }

    // MARK: 滑杆（拖动实时渲染、双击数值复位、松手入撤销栈）

    private var currentRecipe: GradeRecipe {
        guard let idx = selectedIndex else { return GradeRecipe() }
        return photos[idx].recipe
    }

    private func recipeBinding<T>(_ keyPath: WritableKeyPath<GradeRecipe, T>) -> Binding<T> {
        Binding(
            get: { currentRecipe[keyPath: keyPath] },
            set: { newValue in mutateRecipe(render: true) { $0[keyPath: keyPath] = newValue } }
        )
    }

    private func sliderRow(_ title: String, keyPath: WritableKeyPath<GradeRecipe, Double>,
                           range: ClosedRange<Double> = -100...100,
                           format: String = "%+.0f", resetValue: Double = 0) -> some View {
        sliderRow(title, value: recipeBinding(keyPath), range: range, format: format, resetValue: resetValue)
    }

    private func sliderRow(_ title: String, value: Binding<Double>,
                           range: ClosedRange<Double> = -100...100,
                           format: String = "%+.0f", resetValue: Double = 0) -> some View {
        HStack(spacing: 10) {
            Text(title)
                .font(.system(size: 14, weight: .bold))
                .foregroundColor(GradeDark.textPrimary)
                .frame(width: 62, alignment: .leading)
            CenterZeroSlider(value: value, range: range, zero: resetValue,
                             onEditingChanged: { editing in
                                 if editing { dragStartRecipe = currentRecipe } else { pushUndoSnapshot() }
                             })
            Text(String(format: format, value.wrappedValue))
                .font(.system(size: 15, weight: .bold, design: .monospaced))
                .foregroundColor(GradeDark.textPrimary)
                .frame(width: 72, alignment: .trailing)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    pushUndo()
                    value.wrappedValue = resetValue
                }
        }
    }

    private func hslBinding(_ component: Int) -> Binding<Double> {
        Binding(
            get: { currentRecipe.hsl[hslColor][component] },
            set: { v in mutateRecipe { $0.hsl[hslColor][component] = v } }
        )
    }

    private func bwWeightBinding(_ index: Int) -> Binding<Double> {
        Binding(
            get: { currentRecipe.bwWeights[index] },
            set: { v in mutateRecipe { $0.bwWeights[index] = v } }
        )
    }

    private var curveBinding: Binding<[CurvePoint]> {
        Binding(
            get: {
                switch curveChannel {
                case 1: return currentRecipe.curveR
                case 2: return currentRecipe.curveG
                case 3: return currentRecipe.curveB
                default: return currentRecipe.curveRGB
                }
            },
            set: { points in
                mutateRecipe { recipe in
                    switch curveChannel {
                    case 1: recipe.curveR = points
                    case 2: recipe.curveG = points
                    case 3: recipe.curveB = points
                    default: recipe.curveRGB = points
                    }
                }
            }
        )
    }

    private var wheelHueBinding: Binding<Double> {
        Binding(
            get: {
                switch wheelTarget {
                case 1: return currentRecipe.splitMidHue
                case 2: return currentRecipe.splitHighHue
                default: return currentRecipe.splitShadowHue
                }
            },
            set: { v in
                mutateRecipe { recipe in
                    switch wheelTarget {
                    case 1: recipe.splitMidHue = v
                    case 2: recipe.splitHighHue = v
                    default: recipe.splitShadowHue = v
                    }
                }
            }
        )
    }

    private var wheelSatBinding: Binding<Double> {
        Binding(
            get: {
                switch wheelTarget {
                case 1: return currentRecipe.splitMidSat
                case 2: return currentRecipe.splitHighSat
                default: return currentRecipe.splitShadowSat
                }
            },
            set: { v in
                mutateRecipe { recipe in
                    switch wheelTarget {
                    case 1: recipe.splitMidSat = v
                    case 2: recipe.splitHighSat = v
                    default: recipe.splitShadowSat = v
                    }
                }
            }
        )
    }

    // MARK: 状态变更 / 撤销

    private var lastCommittedRecipe: GradeRecipe { undoStack.last ?? currentRecipe }

    private func mutateRecipe(render: Bool = true, _ change: (inout GradeRecipe) -> Void) {
        guard let idx = selectedIndex else { return }
        change(&photos[idx].recipe)
        if render { scheduleRender() }
    }

    /// 离散动作前调用：当前配方入撤销栈。
    private func pushUndo() {
        undoStack.append(currentRecipe)
        if undoStack.count > 50 { undoStack.removeFirst() }
        redoStack.removeAll()
    }

    /// 滑杆/曲线/色轮松手时调用：把拖动前的配方入栈。
    /// 拖动开始的配方由 dragStartRecipe 在首次变更时记录。
    @State private var dragStartRecipe: GradeRecipe?
    private func pushUndoSnapshot() {
        if let start = dragStartRecipe, start != currentRecipe {
            undoStack.append(start)
            if undoStack.count > 50 { undoStack.removeFirst() }
            redoStack.removeAll()
            persistCurrentRecipe()
        }
        dragStartRecipe = nil
    }

    private func persistCurrentRecipe() {
        guard let idx = selectedIndex else { return }
        ColorGradeEngine.shared.saveLastRecipe(photos[idx].recipe, for: photos[idx].filename)
    }

    private func undo() {
        guard let prev = undoStack.popLast(), let idx = selectedIndex else { return }
        redoStack.append(photos[idx].recipe)
        photos[idx].recipe = prev
        persistCurrentRecipe()
        scheduleRender()
    }

    private func redo() {
        guard let next = redoStack.popLast(), let idx = selectedIndex else { return }
        undoStack.append(photos[idx].recipe)
        photos[idx].recipe = next
        persistCurrentRecipe()
        scheduleRender()
    }

    private func select(_ id: UUID) {
        selectedID = id
        undoStack.removeAll(); redoStack.removeAll()
        preview = nil; originalPreview = nil
        selectedMaskID = nil
        hiResPreview = false
        chromeVisible = true
        scheduleRender()
    }

    // MARK: 渲染调度（拖动实时，节流丢弃过期帧）

    private func scheduleRender() {
        guard let idx = selectedIndex else { return }
        renderToken += 1
        let token = renderToken
        let tokenBox = renderTokenBox
        tokenBox.set(token)
        let photo = photos[idx]
        var recipe = photo.recipe
        // 裁剪工具里显示未裁全图（保留旋转/翻转/拉直），框画在上面
        if tool == .crop {
            recipe.crop.x = 0; recipe.crop.y = 0; recipe.crop.w = 1; recipe.crop.h = 1
        }
        var originalRecipe = GradeRecipe()
        originalRecipe.crop = recipe.crop
        // 放大看细节时渲染更高清（真实像素，不是拉伸模糊）
        let maxDim = hiResPreview ? previewMaxDimension * 2 : previewMaxDimension
        let needOriginal = originalPreview == nil
        let inCropTool = tool == .crop
        // v1.0.56 性能：串行渲染队列 + 过期帧开工前跳过（通过线程安全 tokenBox，
        // 避免后台队列 DispatchQueue.main.sync 回主线程等待）。
        Self.renderQueue.async {
            if tokenBox.get() != token { return }
            guard let source = photo.makeSource() else { return }
            let rendered = ColorGradeEngine.shared.render(source: source, recipe: recipe, maxDimension: maxDim, cropPreview: inCropTool)
            let original = needOriginal
                ? ColorGradeEngine.shared.render(source: source, recipe: originalRecipe, maxDimension: maxDim, cropPreview: inCropTool)
                : nil
            let hist = rendered.map { ColorGradeEngine.shared.histogram(of: $0) }
            DispatchQueue.main.async {
                guard tokenBox.get() == token else { return }
                if let rendered = rendered { preview = rendered }
                if let original = original { originalPreview = original }
                if let hist = hist { histogram = hist }
            }
        }
    }

    // MARK: 导入

    private func consumeInbox() {
        guard let pending = inbox.pending else { return }
        inbox.pending = nil
        addPhoto(filename: pending.filename, data: pending.data)
    }

    private func addPhoto(filename: String, data: Data) {
        var photo = GradePhoto(filename: filename, data: data)
        if let saved = ColorGradeEngine.shared.loadLastRecipe(for: filename) {
            photo.recipe = saved
        }
        photo.thumb = ImageProcessingService.decodeImage(data: data, filename: filename, maxDimension: 160)
        photos.append(photo)
        select(photo.id)
    }

    private func importFromLibrary() {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        GradePhotoPickerPresenter.shared.present { items in
            guard !items.isEmpty else { return }
            busyText = "正在导入 \(items.count) 张…"
            var loaded: [(String, Data)] = []
            let group = DispatchGroup()
            for provider in items {
                group.enter()
                let typeID = provider.registeredTypeIdentifiers.first {
                    UTType($0)?.conforms(to: .image) == true
                } ?? UTType.image.identifier
                provider.loadDataRepresentation(forTypeIdentifier: typeID) { data, _ in
                    if let data = data {
                        let ext = UTType(typeID)?.preferredFilenameExtension ?? "jpg"
                        let name = provider.suggestedName ?? "IMG_\(loaded.count + 1)"
                        let filename = (name as NSString).pathExtension.isEmpty ? "\(name).\(ext)" : name
                        DispatchQueue.main.async { loaded.append((filename, data)) }
                    }
                    group.leave()
                }
            }
            group.notify(queue: .main) {
                busyText = nil
                if loaded.isEmpty {
                    message = "照片没导进来，可能还在 iCloud 里没下载完，联网再试。"
                    return
                }
                for (filename, data) in loaded {
                    var photo = GradePhoto(filename: filename, data: data)
                    if let saved = ColorGradeEngine.shared.loadLastRecipe(for: filename) {
                        photo.recipe = saved
                    }
                    photo.thumb = ImageProcessingService.decodeImage(data: data, filename: filename, maxDimension: 160)
                    photos.append(photo)
                }
                if let first = photos.suffix(loaded.count).first {
                    select(first.id)
                }
            }
        }
    }

    private func importCube() {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        GradeDocumentPickerPresenter.shared.present { url, error in
            if let error = error { message = error; return }
            guard let url = url else { return }
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let text = try String(contentsOf: url, encoding: .utf8)
                    _ = try CubeToYf4Converter.shared.parseCube(text: text)
                    let dest = ColorGradeEngine.gradeLutDirectory()
                        .appendingPathComponent(url.lastPathComponent)
                    try text.write(to: dest, atomically: true, encoding: .utf8)
                    DispatchQueue.main.async {
                        pushUndo()
                        mutateRecipe { recipe in
                            recipe.lutCustomFile = url.lastPathComponent
                            recipe.lutPresetID = nil
                        }
                        message = "已导入并套用 \(url.lastPathComponent)。"
                    }
                } catch {
                    DispatchQueue.main.async {
                        message = "cube 读不了：\(error.localizedDescription)"
                    }
                }
            }
        }
    }

    // MARK: 预设 / 批量 / 导出

    private func savePreset() {
        let name = newPresetName.trimmingCharacters(in: .whitespaces)
        let preset = GradePreset(name: name.isEmpty ? "预设 \(presets.count + 1)" : name,
                                 recipe: currentRecipe)
        presets.append(preset)
        ColorGradeEngine.shared.savePresets(presets)
        newPresetName = ""
        message = "已存预设「\(preset.name)」。"
    }

    private func deletePreset(_ preset: GradePreset) {
        presets.removeAll { $0.id == preset.id }
        ColorGradeEngine.shared.savePresets(presets)
    }

    private func applyCurrentToAll() {
        let recipe = currentRecipe
        for i in photos.indices { photos[i].recipe = recipe }
        message = "已把当前配方套到全部 \(photos.count) 张。"
        scheduleRender()
    }

    private func exportCurrent(maxDimension: CGFloat? = nil, quality: CGFloat = 1.0) {
        guard let idx = selectedIndex else { return }
        exportPhotos([photos[idx]], maxDimension: maxDimension, quality: quality)
    }

    private func exportAll() {
        exportPhotos(photos, maxDimension: nil, quality: 1.0)
    }

    private func exportPhotos(_ list: [GradePhoto], maxDimension: CGFloat? = nil, quality: CGFloat = 1.0) {
        guard busyText == nil, !list.isEmpty else { return }
        busyText = "正在导出 0/\(list.count)…"
        DispatchQueue.global(qos: .userInitiated).async {
            var done = 0
            var failed = 0
            let semaphore = DispatchSemaphore(value: 0)
            for photo in list {
              autoreleasepool {
                if let source = photo.makeSource(),
                   let jpeg = ColorGradeEngine.shared.exportJPEG(
                    source: source, recipe: photo.recipe,
                    maxDimension: maxDimension, quality: quality
                   ) {
                    let base = (photo.filename as NSString).deletingPathExtension
                    MediaSyncService.shared.saveImageDataToPhotos(jpeg, filename: base + "_graded.jpg") { ok in
                        if ok { done += 1 } else { failed += 1 }
                        semaphore.signal()
                    }
                    semaphore.wait()
                } else {
                    failed += 1
                }
              }
                let finished = done + failed
                DispatchQueue.main.async { busyText = "正在导出 \(finished)/\(list.count)…" }
            }
            let sizeHint = maxDimension == nil ? "原尺寸" : "长边 \(Int(maxDimension!))px"
            DispatchQueue.main.async {
                busyText = nil
                message = failed == 0
                    ? "已导出 \(done) 张到相册（\(sizeHint)、质量 \(Int(quality * 100))%），保留拍摄参数，原图没动。"
                    : "导出 \(done) 张，失败 \(failed) 张（内存或相册权限问题）。"
            }
        }
    }
}

private struct GradeMessage: Identifiable {
    let text: String
    var id: String { text }
}

// MARK: - 中心零点滑杆（v1.0.59：0 值无填充，正值中心向右、负值中心向左）

private struct CenterZeroSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    let zero: Double
    let onEditingChanged: (Bool) -> Void
    @State private var dragging = false

    private func fraction(_ v: Double) -> CGFloat {
        let span = range.upperBound - range.lowerBound
        guard span > 0 else { return 0 }
        return CGFloat(min(max((v - range.lowerBound) / span, 0), 1))
    }

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let thumbX = fraction(value) * w
            let zeroX = fraction(zero) * w
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.22)).frame(height: 4)
                Capsule().fill(NikonTheme.accentBlue)
                    .frame(width: abs(thumbX - zeroX), height: 4)
                    .offset(x: min(thumbX, zeroX))
                Rectangle().fill(Color.white.opacity(0.55))
                    .frame(width: 2, height: 12)
                    .offset(x: zeroX - 1)
                Circle().fill(Color.white)
                    .frame(width: 22, height: 22)
                    .shadow(color: .black.opacity(0.4), radius: 2)
                    .offset(x: thumbX - 11)
            }
            .frame(height: 28)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { g in
                    if !dragging { dragging = true; onEditingChanged(true) }
                    let f = min(max(g.location.x / max(w, 1), 0), 1)
                    var v = range.lowerBound + Double(f) * (range.upperBound - range.lowerBound)
                    // 靠近零点吸附，方便归零
                    let snap = (range.upperBound - range.lowerBound) * 0.012
                    if abs(v - zero) < snap { v = zero }
                    value = v
                }
                .onEnded { _ in
                    dragging = false
                    onEditingChanged(false)
                })
        }
        .frame(height: 28)
    }
}

// MARK: - 直方图

private struct HistogramView: View {
    let histogram: ColorGradeEngine.Histogram

    var body: some View {
        GeometryReader { geo in
            ZStack {
                binsPath(histogram.luma, in: geo.size).fill(Color.white.opacity(0.35))
                binsPath(histogram.red, in: geo.size).fill(Color.red.opacity(0.45))
                binsPath(histogram.green, in: geo.size).fill(Color.green.opacity(0.45))
                binsPath(histogram.blue, in: geo.size).fill(Color.blue.opacity(0.45))
            }
        }
    }

    private func binsPath(_ bins: [Double], in size: CGSize) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: 0, y: size.height))
        for (i, v) in bins.enumerated() {
            let x = size.width * CGFloat(i) / CGFloat(max(1, bins.count - 1))
            p.addLine(to: CGPoint(x: x, y: size.height * (1 - CGFloat(min(1, v)))))
        }
        p.addLine(to: CGPoint(x: size.width, y: size.height))
        p.closeSubpath()
        return p
    }
}

// MARK: - 曲线编辑器

private struct CurveEditorView: View {
    @Binding var points: [CurvePoint]
    let histogram: ColorGradeEngine.Histogram
    let onBegin: () -> Void
    let onCommit: () -> Void
    @State private var draggingIndex: Int?

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            ZStack {
                RoundedRectangle(cornerRadius: 10).fill(Color.black.opacity(0.92))
                // 网格
                Path { p in
                    for i in 1..<4 {
                        let t = CGFloat(i) / 4
                        p.move(to: CGPoint(x: size.width * t, y: 0))
                        p.addLine(to: CGPoint(x: size.width * t, y: size.height))
                        p.move(to: CGPoint(x: 0, y: size.height * t))
                        p.addLine(to: CGPoint(x: size.width, y: size.height * t))
                    }
                }
                .stroke(Color.white.opacity(0.15), lineWidth: 1)
                // 直方图底图
                Path { p in
                    p.move(to: CGPoint(x: 0, y: size.height))
                    for (i, v) in histogram.luma.enumerated() {
                        let x = size.width * CGFloat(i) / CGFloat(max(1, histogram.luma.count - 1))
                        p.addLine(to: CGPoint(x: x, y: size.height * (1 - CGFloat(min(1, v)) * 0.9)))
                    }
                    p.addLine(to: CGPoint(x: size.width, y: size.height))
                    p.closeSubpath()
                }
                .fill(Color.white.opacity(0.18))
                // 对角线
                Path { p in
                    p.move(to: CGPoint(x: 0, y: size.height))
                    p.addLine(to: CGPoint(x: size.width, y: 0))
                }
                .stroke(Color.white.opacity(0.25), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                // 曲线
                Path { p in
                    for i in 0...64 {
                        let x = Double(i) / 64
                        let y = ColorGradeEngine.evalCurve(points, x)
                        let pt = CGPoint(x: size.width * CGFloat(x),
                                         y: size.height * (1 - CGFloat(min(max(y, 0), 1))))
                        if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
                    }
                }
                .stroke(Color.white, lineWidth: 2.5)
                // 控制点
                ForEach(Array(points.enumerated()), id: \.offset) { pair in
                    Circle()
                        .fill(Color.white)
                        .overlay(Circle().stroke(NikonTheme.accentBlue, lineWidth: 2.5))
                        .frame(width: 20, height: 20)
                        .position(x: size.width * CGFloat(pair.element.x),
                                  y: size.height * (1 - CGFloat(pair.element.y)))
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { value in
                                    onBegin()
                                    draggingIndex = pair.offset
                                    movePoint(pair.offset, to: value.location, in: size)
                                }
                                .onEnded { _ in
                                    draggingIndex = nil
                                    onCommit()
                                }
                        )
                        .onTapGesture(count: 2) {
                            deletePoint(pair.offset)
                        }
                }
            }
            .contentShape(Rectangle())
            .simultaneousGesture(
                DragGesture(minimumDistance: 0)
                    .onEnded { value in
                        // 没拖到现有点、且位移很小 = 点空白加点
                        let moved = hypot(value.translation.width, value.translation.height)
                        guard moved < 6, draggingIndex == nil else { return }
                        let x = Double(value.location.x / size.width)
                        let y = 1 - Double(value.location.y / size.height)
                        guard x > 0.02, x < 0.98 else { return }
                        let nearExisting = points.contains { abs($0.x - x) < 0.06 }
                        if !nearExisting {
                            points.append(CurvePoint(x: min(max(x, 0), 1), y: min(max(y, 0), 1)))
                            points.sort { $0.x < $1.x }
                            onCommit()
                        }
                    }
            )
        }
    }

    private func movePoint(_ index: Int, to location: CGPoint, in size: CGSize) {
        guard points.indices.contains(index) else { return }
        var x = Double(location.x / size.width)
        let y = min(max(1 - Double(location.y / size.height), 0), 1)
        // 首尾点 x 固定在 0/1，中间点不能越过邻居
        if index == 0 { x = 0 }
        else if index == points.count - 1 { x = 1 }
        else {
            x = min(max(x, points[index - 1].x + 0.02), points[index + 1].x - 0.02)
        }
        points[index] = CurvePoint(x: min(max(x, 0), 1), y: y)
    }

    private func deletePoint(_ index: Int) {
        guard points.count > 2, index > 0, index < points.count - 1 else { return }
        points.remove(at: index)
        onCommit()
    }
}

// MARK: - 色轮

private struct ColorWheelView: View {
    @Binding var hue: Double
    @Binding var saturation: Double
    let onBegin: () -> Void
    let onCommit: () -> Void

    var body: some View {
        GeometryReader { geo in
            let size = min(geo.size.width, geo.size.height)
            let center = CGPoint(x: geo.size.width / 2, y: geo.size.height / 2)
            ZStack {
                Circle()
                    .fill(AngularGradient(
                        gradient: Gradient(colors: [.red, .yellow, .green, Color(red: 0, green: 0.8, blue: 0.9), .blue, .purple, .red]),
                        center: .center))
                    .frame(width: size, height: size)
                Circle()
                    .fill(RadialGradient(
                        gradient: Gradient(colors: [Color.white, Color.white.opacity(0)]),
                        center: .center, startRadius: 0, endRadius: size / 2))
                    .frame(width: size, height: size)
                Circle()
                    .fill(Color.white)
                    .overlay(Circle().stroke(Color.black.opacity(0.35), lineWidth: 1.5))
                    .frame(width: 22, height: 22)
                    .position(knobPosition(center: center, radius: size / 2))
                    .shadow(color: .black.opacity(0.3), radius: 3)
            }
            .contentShape(Circle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        onBegin()
                        let dx = value.location.x - center.x
                        let dy = value.location.y - center.y
                        let dist = hypot(dx, dy)
                        saturation = min(100, Double(dist / (size / 2)) * 100)
                        var angle = atan2(-dy, dx) * 180 / Double.pi
                        if angle < 0 { angle += 360 }
                        hue = Double(angle)
                    }
                    .onEnded { _ in onCommit() }
            )
        }
    }

    private func knobPosition(center: CGPoint, radius: CGFloat) -> CGPoint {
        let angle = hue * Double.pi / 180
        let dist = radius * CGFloat(min(max(saturation, 0), 100) / 100)
        return CGPoint(x: center.x + dist * CGFloat(cos(angle)),
                       y: center.y - dist * CGFloat(sin(angle)))
    }
}

// MARK: - UIKit 直呈选择器（v1.0.51 呈现方式：顶层 VC + 重试 + 失败回横幅）

private enum GradePresenterHelper {
    static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let ordered = scenes.sorted {
            $0.activationState == .foregroundActive && $1.activationState != .foregroundActive
        }
        for scene in ordered {
            let windows = scene.windows.sorted { $0.isKeyWindow && !$1.isKeyWindow }
            for window in windows where !window.isHidden && window.rootViewController != nil {
                var top = window.rootViewController
                while let presented = top?.presentedViewController { top = presented }
                if let top = top { return top }
            }
        }
        return nil
    }
}

private final class GradePhotoPickerPresenter: NSObject, PHPickerViewControllerDelegate {
    static let shared = GradePhotoPickerPresenter()
    private var onResult: (([NSItemProvider]) -> Void)?
    private var presenting = false

    func present(onResult: @escaping ([NSItemProvider]) -> Void) {
        if presenting { return }
        self.onResult = onResult
        presenting = true
        attempt(retries: 6)
    }

    private func attempt(retries: Int) {
        guard let top = GradePresenterHelper.topViewController(),
              !top.isBeingPresented, !top.isBeingDismissed else {
            if retries > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.attempt(retries: retries - 1) }
            } else {
                presenting = false
                onResult?([])
                onResult = nil
            }
            return
        }
        var config = PHPickerConfiguration()
        config.selectionLimit = 0
        config.filter = .images
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = self
        picker.modalPresentationStyle = .fullScreen
        top.present(picker, animated: true)
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        presenting = false
        let cb = onResult
        onResult = nil
        cb?(results.map { $0.itemProvider })
    }
}

private final class GradeDocumentPickerPresenter: NSObject, UIDocumentPickerDelegate {
    static let shared = GradeDocumentPickerPresenter()
    private var onResult: ((URL?, String?) -> Void)?
    private var presenting = false

    func present(onResult: @escaping (URL?, String?) -> Void) {
        if presenting {
            onResult(nil, "文件选择器已经打开了，请先选文件或取消。")
            return
        }
        self.onResult = onResult
        presenting = true
        attempt(retries: 6)
    }

    private func attempt(retries: Int) {
        guard let top = GradePresenterHelper.topViewController(),
              !top.isBeingPresented, !top.isBeingDismissed else {
            if retries > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.attempt(retries: retries - 1) }
            } else {
                finish(nil, "打开失败：找不到可呈现的窗口，请重试。")
            }
            return
        }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [UTType.data], asCopy: true)
        picker.delegate = self
        picker.allowsMultipleSelection = false
        picker.modalPresentationStyle = .fullScreen
        top.present(picker, animated: true) { [weak self, weak picker] in
            if picker?.presentingViewController == nil {
                self?.finish(nil, "打开失败：系统拒绝呈现文件选择器，请重试。")
            }
        }
    }

    private func finish(_ url: URL?, _ error: String?) {
        presenting = false
        let cb = onResult
        onResult = nil
        cb?(url, error)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        finish(urls.first, nil)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        finish(nil, nil)
    }
}

/// 线程安全渲染令牌容器，避免后台 renderQueue 使用 DispatchQueue.main.sync 回主线程查询。
private final class RenderTokenBox {
    private let lock = NSLock()
    private var value: Int = 0

    func set(_ newValue: Int) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    func get() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}
