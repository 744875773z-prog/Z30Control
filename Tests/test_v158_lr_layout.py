"""v1.0.60: 调色页 Lightroom 式布局（面板不浮盖照片）。"""
import pathlib, plistlib, sys
root = pathlib.Path(__file__).resolve().parent.parent
view = (root/"Z30Control/Views/Grade/ColorGradeView.swift").read_text()
canvas = (root/"Z30Control/Views/Grade/GradePhotoCanvas.swift").read_text()
plist = plistlib.loads((root/"Z30Control/Info.plist").read_bytes())
yml = (root/"project.yml").read_text()
fails=[]
def check(name, cond):
    print(("PASS " if cond else "FAIL ")+name)
    if not cond: fails.append(name)
check("版本 1.0.60/61", plist["CFBundleShortVersionString"]=="1.0.60" and plist["CFBundleVersion"]=="61")
check("project.yml 一致", "MARKETING_VERSION: 1.0.60" in yml and "CURRENT_PROJECT_VERSION: 61" in yml)
check("LR流式布局无浮盖", "GeometryReader { geo in" in view and "toolPanel(height: geo.size.height * 0.35)" in view
      and "面板浮在上下" not in view and "330" not in view)
check("工具条顺序裁剪打头调节", view.index('case crop = "裁剪"') < view.index('case basic = "调节"')
      < view.index('case color = "色彩"') < view.index('case presets = "预设"'))
check("十一工具齐全", all(x in view for x in ["裁剪","调节","色彩","HSL","曲线","色轮","局部","细节","效果","LUT","预设"]))
check("顶栏撤销重做对比直方图导出", all(x in view for x in ["arrow.uturn.backward","arrow.uturn.forward",
      '"eye"',"HistogramView(histogram: histogram)","showExportSheet = true"]))
check("按住对比原图", "showOriginal = true" in view and "showOriginal = false" in view)
check("点已选工具收起面板", "item == tool && !panelCollapsed" in view)
check("面板头工具名+收起", "Text(tool.rawValue)" in view and "panelCollapsed = true" in view)
check("滑杆数值大字右对齐", "size: 15, weight: .bold, design: .monospaced" in view and "alignment: .trailing" in view)
check("多图胶片单图不占位", "if photos.count > 1 { photoStrip }" in view)
check("单击纯看图全屏", "else {\n                // 单击照片纯看图" in view and "onTapChrome" in canvas)
check("适应屏幕图标按钮", "arrow.up.left.and.arrow.down.right" in view and ".padding(.bottom, 10)" in view)
check("进出裁剪局部缩放不回归", "handleOverlayTransition" in canvas and "savedZoomRatio" in canvas and "forceFit()" in canvas and "overlayKind" in canvas)
check("无手势提示文字", "双指缩放 · 双击放大" not in view)
check("功能保留", all(x in view for x in ["localPanel","cropPanel","lutPanel","presetsPanel","hslPanel",
      "curvesPanel","wheelsPanel","detailPanel","effectsPanel","colorPanel","basicPanel",
      "saveLastRecipe","exportPhotos","applyCurrentToAll"]))
check("iOS14护栏", all(x not in view for x in [".tint(","Canvas {","Color.cyan","Button(role:"]))
sys.exit(1 if fails else 0)
