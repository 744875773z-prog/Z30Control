"""v1.0.57: 全量调色标签（PhotoCraft 算法思路）+ 图库旧编辑入口撤掉。"""
import pathlib, plistlib, sys, os
root = pathlib.Path(__file__).resolve().parent.parent
def read(rel): return (root / rel).read_text()
eng = read("Z30Control/Services/ColorGradeEngine.swift")
view = read("Z30Control/Views/Grade/ColorGradeView.swift")
tabs = read("Z30Control/App/RootTabView.swift")
gal = read("Z30Control/Views/Gallery/CameraGalleryView.swift")
fails = []
def check(name, cond):
    print(("PASS " if cond else "FAIL ") + name)
    if not cond: fails.append(name)

check("五标签 控制/取景/图库/调色/LUT",
      all(x in tabs for x in ["case control = 0", "case liveView = 1", "case gallery = 2",
                              "case grade = 3", "case lut = 4", "ColorGradeView()"]))
check("底栏纯图标滑动胶囊保留", ".spring(response: 0.34" in tabs and "accessibilityLabel(Text(tab.title))" in tabs)
check("图库旧编辑入口已撤", "PhotoEditorView" not in gal and "GradeInbox.shared.send" in gal)
check("旧编辑器文件已删", not (root / "Z30Control/Views/Gallery/PhotoEditorView.swift").exists())
check("PHPicker 多选导入", "PHPickerViewController" in view and "selectionLimit = 0" in view
      and "config.filter = .images" in view)
check("选择器 UIKit 直呈带重试", "topViewController()" in view and "attempt(retries: 6)" in view)
check("九工具组齐全", all(x in view for x in ["调节", "色彩", "HSL", "曲线", "色轮",
                                             "细节", "效果", "LUT", "预设"]))
check("调节六项曝光±5EV", "range: -5...5" in view and all(
    x in view for x in ["对比度", "高光", "阴影", "白色", "黑色"]))
check("色彩真实K色温", "temperatureK" in eng and "2500...10000" in view and "kelvinRGB" in eng)
check("HSL八色羽化烘cube", "hslCenters" in eng and "hueWeight" in eng and "33" in eng)
check("曲线单调插值+色阶", "evalCurve" in eng and "levelsBlack" in eng and "CurveEditorView" in view)
check("色轮分离色调折叠", "splitToneOffset" in eng and "ColorWheelView" in view)
check("黑白混色+渐变映射", "bwWeights" in eng and "gradientMap" in eng)
check("细节清晰度双尺度/去雾/锐化/降噪",
      eng.count("CIUnsharpMask") >= 2 and "dehaze" in eng
      and "CISharpenLuminance" in eng and "CINoiseReduction" in eng)
check("效果暗角颗粒坐标锚定", "CIVignette" in eng and "CIRandomGenerator" in eng)
check("LUT 34预设+强度+导入cube", "builtinPresets" in view and "lutStrength" in eng
      and "importCube" in view and "parseCube" in view)
check("Bayer抖动导出", "applyBayerDither" in eng and "forExport" in eng)
check("直方图+溢出警告", "HistogramView" in view and "clipHighlightPct" in eng and "溢出" in view)
check("长按原图/撤销重做/双击复位", "showOriginal" in view and "undoStack" in view
      and "redoStack" in view and "onTapGesture(count: 2)" in view)
check("滑杆拖动实时渲染", "onEditingChanged" in view and "scheduleRender" in view
      and "renderToken" in view)
check("预设自存批量套用删除", "GradePresets.json" in eng and "applyCurrentToAll" in view
      and "deletePreset" in view)
check("导出原尺寸保EXIF", "exportJPEG" in eng and "CGImageSourceCopyPropertiesAtIndex" in eng
      and "maxDimension: CGFloat? = nil" in eng)
check("RAW解码阶段曝光白平衡", "CIRAWFilter" in eng and "neutralTemperature" in eng
      and "rawAdjusted" in eng)
check("PhotoCraft出处注释", "PhotoCraft" in eng and "MIT OR Apache-2.0" in eng)
check("iOS14无Canvas", "Canvas {" not in view)
plist = plistlib.loads((root / "Z30Control/Info.plist").read_bytes())
check("版本 1.0.59/55", plist["CFBundleShortVersionString"] == "1.0.59" and plist["CFBundleVersion"] == "60")
yml = read("project.yml")
check("project.yml 版本一致", "MARKETING_VERSION: 1.0.59" in yml and "CURRENT_PROJECT_VERSION: 60" in yml)
check("无 DelCstPicCtrl", "DelCstPicCtrl" not in eng + view)
sys.exit(1 if fails else 0)
