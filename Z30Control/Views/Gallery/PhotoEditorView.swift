import SwiftUI
import UIKit

public struct PhotoEditorView: View {
    public let filename: String
    public let data: Data
    @Environment(\.presentationMode) var presentationMode
    @State private var source: UIImage?
    @State private var preview: UIImage?
    @State private var adjustments = ImageProcessingService.Adjustments()
    @State private var showOriginal = false
    @State private var message: String?
    @State private var saving = false
    @State private var cropName = "原图"

    public init(filename: String, data: Data) {
        self.filename = filename
        self.data = data
    }

    public var body: some View {
        NavigationView {
            ScrollView(showsIndicators: false) {
                VStack(spacing: 16) {
                    Group {
                        if let image = showOriginal ? source : preview {
                            Image(uiImage: image).resizable().scaledToFit()
                                .frame(maxWidth: .infinity).frame(maxHeight: 430)
                                .background(Color.black).cornerRadius(14)
                        } else {
                            RoundedRectangle(cornerRadius: 14).fill(NikonTheme.bgSubtle)
                                .frame(height: 320)
                                .overlay(Text(message ?? "正在解码…").foregroundColor(NikonTheme.textSecondary))
                        }
                    }
                    HStack(spacing: 10) {
                        Button(showOriginal ? "看效果" : "看原图") { showOriginal.toggle() }
                        Button("旋转 90°") {
                            adjustments.rotationQuarterTurns += 1; refresh()
                        }
                        Button("重置") {
                            adjustments = ImageProcessingService.Adjustments(); cropName = "原图"; refresh()
                        }
                        Spacer()
                        Button(saving ? "保存中…" : "保存副本") { save() }
                            .font(.system(size: 15, weight: .bold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 16).padding(.vertical, 9)
                            .background(NikonTheme.accentBlue).cornerRadius(10)
                            .disabled(source == nil || saving)
                    }
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(NikonTheme.accentBlue)

                    cropRow
                    slider("曝光", value: $adjustments.exposure, range: -2...2)
                    slider("对比度", value: $adjustments.contrast, range: 0.5...1.5)
                    slider("高光", value: $adjustments.highlights, range: 0...1)
                    slider("阴影", value: $adjustments.shadows, range: -1...1)
                    slider("饱和度", value: $adjustments.saturation, range: 0...2)
                    slider("色温", value: $adjustments.temperature, range: -1...1)
                    slider("色调", value: $adjustments.tint, range: -1...1)
                    slider("锐化", value: $adjustments.sharpness, range: 0...1)
                    slider("暗角", value: $adjustments.vignette, range: 0...1)
                    Text("导出为 JPEG 最高质量，长边最多 4096px；原图不改。")
                        .font(.system(size: 12)).foregroundColor(NikonTheme.textTertiary)
                }
                .padding(18)
            }
            .background(NikonTheme.bgPure.ignoresSafeArea())
            .navigationTitle("编辑")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { presentationMode.wrappedValue.dismiss() }
                }
            }
            .onAppear { load() }
            .alert(item: Binding(get: { message.map { EditorMessage(text: $0) } }, set: { _ in message = nil })) { item in
                Alert(title: Text("编辑"), message: Text(item.text), dismissButton: .default(Text("知道了")))
            }
        }
    }

    private var cropRow: some View {
        HStack(spacing: 8) {
            Text("裁切").font(.system(size: 13, weight: .bold)).frame(width: 44, alignment: .leading)
            ForEach(["原图", "1:1", "4:5", "16:9"], id: \.self) { name in
                Button(name) {
                    cropName = name
                    adjustments.cropAspect = name == "1:1" ? 1 : name == "4:5" ? 0.8 : name == "16:9" ? 16.0/9.0 : nil
                    refresh()
                }
                .font(.system(size: 13, weight: .bold))
                .foregroundColor(cropName == name ? .white : NikonTheme.textSecondary)
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(cropName == name ? NikonTheme.accentBlue : NikonTheme.bgSubtle)
                .cornerRadius(14)
            }
            Spacer()
        }
    }

    private func slider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        HStack(spacing: 10) {
            Text(title).font(.system(size: 13, weight: .bold)).frame(width: 52, alignment: .leading)
            Slider(value: value, in: range, onEditingChanged: { editing in if !editing { refresh() } })
            Text(String(format: "%.2f", value.wrappedValue))
                .font(.system(size: 11, design: .monospaced)).frame(width: 42, alignment: .trailing)
        }
    }

    private func load() {
        guard source == nil else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let image = ImageProcessingService.decodeImage(data: data, filename: filename)
            DispatchQueue.main.async {
                if let image = image {
                    source = image
                    preview = ImageProcessingService.render(ImageProcessingService.downscale(image, maxDimension: 1400), adjustments: adjustments)
                } else {
                    message = "这张照片解不出来。NEF 可能不受当前 iOS RAW 引擎支持，请先在相机里转一张 JPEG 再编辑。"
                }
            }
        }
    }

    private func refresh() {
        guard let source = source else { return }
        let small = ImageProcessingService.downscale(source, maxDimension: 1400)
        DispatchQueue.global(qos: .userInitiated).async {
            let rendered = ImageProcessingService.render(small, adjustments: adjustments)
            DispatchQueue.main.async { preview = rendered }
        }
    }

    private func save() {
        guard let source = source else { return }
        saving = true
        DispatchQueue.global(qos: .userInitiated).async {
            let rendered = ImageProcessingService.render(source, adjustments: adjustments)
            guard let jpeg = rendered?.jpegData(compressionQuality: 1.0) else {
                DispatchQueue.main.async { saving = false; message = "导出失败，内存可能不够。" }
                return
            }
            let base = (filename as NSString).deletingPathExtension
            MediaSyncService.shared.saveImageDataToPhotos(jpeg, filename: base + "_edited.jpg") { ok in
                DispatchQueue.main.async {
                    saving = false
                    if ok {
                        UserDefaults.standard.set(true, forKey: "z30.edited.\(filename)")
                        message = "已保存副本到相册，原图没动。"
                    } else {
                        message = "保存失败，请检查相册权限。"
                    }
                }
            }
        }
    }
}

private struct EditorMessage: Identifiable {
    let text: String
    var id: String { text }
}
