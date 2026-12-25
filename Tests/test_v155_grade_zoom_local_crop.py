"""v1.0.57: 调色大图预览/缩放/局部蒙版/裁剪（Yuan 真机反馈）。"""
import pathlib, plistlib, sys
root = pathlib.Path(__file__).resolve().parent.parent
def read(rel): return (root / rel).read_text()
eng = read("Z30Control/Services/ColorGradeEngine.swift")
view = read("Z30Control/Views/Grade/ColorGradeView.swift")
canvas = read("Z30Control/Views/Grade/GradePhotoCanvas.swift")
fails = []
def check(name, cond):
    print(("PASS " if cond else "FAIL ") + name)
    if not cond: fails.append(name)

check("照片区+单击收放纯看图", "GradePhotoCanvas" in view and "chromeVisible" in view
      and "onTapChrome" in canvas)
check("面板可收起", "panelCollapsed" in view and "chevron.down" in view)
check("直方图顶栏小图", "width: 84, height: 34" in view)
check("双指缩放平移 UIScrollView", "UIScrollView" in canvas and "viewForZooming" in canvas
      and "minimumZoomScale" in canvas and "maximumZoomScale" in canvas)
check("双击适应/100%", "doubleTapped" in canvas and "1.0 / UIScreen.main.scale" in canvas)
check("长按原图不冲突", "longPressed" in canvas and "onLongPressOriginal" in view
      and "longPress?.isEnabled = !editing" in view or "longPress?.isEnabled" in canvas)
check("放大高清重渲染", "hiResPreview" in view and "previewMaxDimension * 2" in view
      and "onZoomRatio" in canvas)
check("缩放状态换图保位置", "等比换算，画面位置不跳" in canvas and "GradeFitMath.clampedOffset" in canvas)
check("局部工具组", '"局部"' in view and "localPanel" in view)
check("三种蒙版", all(x in view for x in ["线性渐变", "径向", "画笔"])
      and all(x in eng for x in ['case "linear"', 'case "radial"', "brush"]))
check("蒙版列表/删/反选/显示开关", "selectedMaskID" in view and "显示蒙版" in view
      and "反选" in view and "removeAll { $0.id == mask.id }" in view)
check("画笔涂抹擦除大小羽化", "brushErase" in view and "brushRadius" in view
      and "strokes" in eng and "feather" in eng)
check("局部八滑杆", all(x in view for x in ["maskBinding(\\.exposure)", "maskBinding(\\.contrast)",
      "maskBinding(\\.highlights)", "maskBinding(\\.shadows)", "maskBinding(\\.saturation)",
      "maskBinding(\\.temperature)", "maskBinding(\\.clarity)", "maskBinding(\\.sharpen)"]))
check("蒙版混合管线预览导出一致", "CIBlendWithMask" in eng and "applyLocalMask" in eng
      and "maskCIImage" in eng)
check("蒙版坐标归一化按尺寸渲染", "归一化" in eng and "size: extent.size" in eng)
check("裁剪工具组比例旋转翻转拉直", '"裁剪"' in view and "cropPanel" in view
      and "applyCropRatio" in view and "rotation90" in eng and "flipH" in eng
      and "straighten" in eng)
check("裁剪非破坏性管线前置", "applyCrop" in eng and "调色之前" in eng)
check("裁剪框拖拽三等分", "drawCrop" in canvas and "dragTarget" in canvas)
check("撤销覆盖蒙版裁剪", "onMaskChange" in view and "onCropChange" in view
      and "pushUndoSnapshot" in view)
check("旧预设兼容缺字段", "decodeIfPresent" in eng and "init(from decoder" in eng)
check("预设含蒙版裁剪", "var masks" in eng and "var crop" in eng)
check("工具栏横滑11组", "ScrollView(.horizontal" in view and "GradeTool.allCases" in view)
check("iOS14无Canvas", "Canvas {" not in view + canvas)
plist = plistlib.loads((root / "Z30Control/Info.plist").read_bytes())
check("版本 1.0.61/62", plist["CFBundleShortVersionString"] == "1.0.61" and plist["CFBundleVersion"] == "62")
yml = read("project.yml")
check("project.yml 版本一致", "MARKETING_VERSION: 1.0.61" in yml and "CURRENT_PROJECT_VERSION: 62" in yml)
check("无 DelCstPicCtrl", "DelCstPicCtrl" not in eng + view + canvas)
sys.exit(1 if fails else 0)
