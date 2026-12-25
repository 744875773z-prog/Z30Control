"""v1.0.56: 裁剪变大无法恢复修复 + 去手势提示文字。"""
import pathlib, plistlib, sys
root = pathlib.Path(__file__).resolve().parent.parent
canvas = (root/"Z30Control/Views/Grade/GradePhotoCanvas.swift").read_text()
view = (root/"Z30Control/Views/Grade/ColorGradeView.swift").read_text()
plist = plistlib.loads((root/"Z30Control/Info.plist").read_bytes())
yml = (root/"project.yml").read_text()
fails=[]
def check(name, cond):
    print(("PASS " if cond else "FAIL ")+name)
    if not cond: fails.append(name)
check("版本 1.0.62/62", plist["CFBundleShortVersionString"]=="1.0.62" and plist["CFBundleVersion"]=="63")
check("project.yml 一致", "MARKETING_VERSION: 1.0.62" in yml and "CURRENT_PROJECT_VERSION: 63" in yml)
check("适应状态换图重新适应", "fitLocked" in canvas)
check("进出编辑保存恢复缩放", "handleOverlayTransition" in canvas and "savedZoomRatio" in canvas)
check("编辑中强制适应", "wasEditing" in canvas)
check("双指缩放编辑时可用", "pinchGestureRecognizer?.isEnabled = true" in canvas)
check("适应屏幕图标按钮", "arrow.up.left.and.arrow.down.right" in view and "resetZoomToken" in view and "resetZoomToken" in canvas)
check("无手势提示文字", "双指缩放 · 双击放大" not in view)
check("双击手势保留", "doubleTapped" in canvas)

engine=(root/"Z30Control/Services/ColorGradeEngine.swift").read_text()
check("cube缓存键只含逐点", "pointwise.crop" in engine and "cubeCache: [String: Data]" in engine)
check("蒙版cube走缓存", "bakedCube(recipe: sub" in engine)
check("串行渲染+过期跳过", "grade.render" in view and "tokenBox.get() != token" in view)
check("导出autoreleasepool", "autoreleasepool" in view)
sys.exit(1 if fails else 0)
