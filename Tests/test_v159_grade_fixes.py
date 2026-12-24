"""v1.0.59: 调色页真机录屏五项修复。"""
import pathlib, plistlib, sys
root = pathlib.Path(__file__).resolve().parent.parent
view = (root/"Z30Control/Views/Grade/ColorGradeView.swift").read_text()
canvas = (root/"Z30Control/Views/Grade/GradePhotoCanvas.swift").read_text()
engine = (root/"Z30Control/Services/ColorGradeEngine.swift").read_text()
plist = plistlib.loads((root/"Z30Control/Info.plist").read_bytes())
yml = (root/"project.yml").read_text()
fails=[]
def check(name, cond):
    print(("PASS " if cond else "FAIL ")+name)
    if not cond: fails.append(name)

check("版本 1.0.59/60", plist["CFBundleShortVersionString"]=="1.0.59" and plist["CFBundleVersion"]=="60")
check("project.yml 一致", "MARKETING_VERSION: 1.0.59" in yml and "CURRENT_PROJECT_VERSION: 60" in yml)
# 1 顶栏无标题/版本号，导出不换行
header = view.split("private var headerBar")[1].split("private func headerButton")[0]
check("顶栏无调色标题", 'Text("调色")' not in header)
check("顶栏无版本号", "CFBundleShortVersionString" not in header)
check("导出文字不换行不截断", ".lineLimit(1)" in header and ".fixedSize(horizontal: true" in header)
# 2 方向：手动 EXIF 恰好一次，导出 Orientation=1
check("EXIF orientation 读取", "kCGImagePropertyOrientation" in engine and "exifOrientation" in engine)
check("手动 oriented 应用一次", "oriented(forExifOrientation:" in engine and "applyOrientationProperty" not in engine.split("orientedImage")[1].split("MARK: 渲染")[0].replace("不用 CIImage 的 applyOrientationProperty",""))
check("导出 Orientation=1 不二次旋转", "props[kCGImagePropertyOrientation] = 1" in engine)
# 3 裁剪 fit 锁定
check("fitLocked 机制", "fitLocked" in canvas and "fitLocked = true" in canvas)
check("进编辑 fit 全图", "handleOverlayTransition" in canvas and "fitToScreen(animated: false)" in canvas)
check("布局锁定重算 fit", "if fitLocked {" in canvas and "scroll.minimumZoomScale" in canvas)
check("双指下限回 fit 重新锁定", "fitLocked = ratio <= 1.02" in canvas)
check("覆盖层不抢双指", "allTouches" in canvas)
check("回调异步不重入", "notifyZoomRatio" in canvas and "DispatchQueue.main.async { cb(ratio) }" in canvas)
check("先换图再缩放过渡", canvas.index("c.setImage(image, resetZoom: true)") < canvas.index("c.handleOverlayTransition"))
# 4 中心零点滑杆
check("中心零点滑杆", "CenterZeroSlider" in view and "abs(thumbX - zeroX)" in view)
check("无系统 Slider 残留", " Slider(value:" not in view)
check("滑杆零点吸附+双击复位保留", "snap" in view and "onTapGesture(count: 2)" in view)
# 5 深色主题 + 图标适应按钮
check("深色主题 GradeDark", "enum GradeDark" in view and "GradeDark.surfaceCard" in view and "GradeDark.bgPure" in view)
check("调色页无浅色 NikonTheme 文字/底色", all(f"NikonTheme.{k}" not in view for k in
      ["textPrimary","textSecondary","textTertiary","bgPure","surfaceCard","bgSubtle","borderDim","accentBlueLight"]))
check("适应屏幕图标按钮无文字", "arrow.up.left.and.arrow.down.right" in view and 'Text("适应屏幕")' not in view)
# iOS14 护栏
check("iOS14 无新 API", all(x not in view for x in [".tint(", "Color.cyan", "confirmationDialog"]))
print(f"\n{ 'FAIL '+str(fails) if fails else 'ALL PASS'}")
sys.exit(1 if fails else 0)
