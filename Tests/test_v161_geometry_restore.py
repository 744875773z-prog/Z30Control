"""v1.0.62: 几何参数永不静默恢复 + 重置清记录 + 裁剪预览全图。

根因：GradeRecipe 含 crop（裁剪框/拉直/旋转/翻转），v1.0.57 按文件名
自动恢复把整包配方存取，之前测试的拉直 -45°+小裁剪框被恢复，
导入照片就倾斜、只剩天空局部。修复：存/读都剥几何；顶栏重置清记录；
裁剪工具预览拉直改缩小落回原框（不内接放大），全图可见。
"""
import pathlib, plistlib, sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
fails = []
def check(name, cond):
    print(("PASS " if cond else "FAIL ") + name)
    if not cond: fails.append(name)

engine = (ROOT / "Z30Control/Services/ColorGradeEngine.swift").read_text()
view = (ROOT / "Z30Control/Views/Grade/ColorGradeView.swift").read_text()

# ---- 几何剥离 ----
check("withoutGeometry 存在且只清 crop",
      "func withoutGeometry() -> GradeRecipe" in engine
      and "copy.crop = CropSettings()" in engine)
check("存盘剥几何", "JSONEncoder().encode(recipe.withoutGeometry())" in engine)
check("读出剥几何（旧记录也清）",
      "decode(GradeRecipe.self, from: data))?.withoutGeometry()" in engine)
check("整包存取已删",
      "JSONEncoder().encode(recipe)" not in engine
      and "return try? JSONDecoder().decode(GradeRecipe.self, from: data)" not in engine)
# 导入两条路径仍恢复（调色参数），几何靠引擎剥离
check("导入恢复走 loadLastRecipe",
      view.count("loadLastRecipe(for: filename)") == 2)

# ---- 重置清记录 + 回全图 ----
check("clearSavedRecipe 存在", "func clearSavedRecipe(for filename: String)" in engine
      and "map.removeValue(forKey: key)" in engine)
reset_block = view.split("arrow.counterclockwise")[1].split("按住看原图")[0]
check("重置清记录", "clearSavedRecipe(for: photos[idx].filename)" in reset_block)
check("重置清全部配方含几何", "mutateRecipe { $0 = GradeRecipe() }" in reset_block)
check("重置回全图", "resetZoomToken += 1" in reset_block)

# ---- 裁剪预览全图（拉直不内接放大）----
check("render 带 cropPreview", "cropPreview: Bool = false" in engine
      and "inscribeStraighten: !cropPreview" in engine)
check("裁剪预览拉直缩小落回原框",
      "let straightenScale = inscribeStraighten ? inscribeScale : 1 / inscribeScale" in engine)
check("导出仍内接去黑边（默认 inscribe）",
      "inscribeStraighten: Bool = true" in engine)
check("视图裁剪工具传 cropPreview",
      view.count("cropPreview: inCropTool") == 2
      and "let inCropTool = tool == .crop" in view)
check("裁剪工具预览零 rect 全图",
      "recipe.crop.x = 0; recipe.crop.y = 0; recipe.crop.w = 1; recipe.crop.h = 1" in view)

plist = plistlib.loads((ROOT / "Z30Control/Info.plist").read_bytes())
yml = (ROOT / "project.yml").read_text()
check("版本 1.0.62/62", plist["CFBundleShortVersionString"] == "1.0.62"
      and plist["CFBundleVersion"] == "63")
check("project.yml 一致", "MARKETING_VERSION: 1.0.62" in yml
      and "CURRENT_PROJECT_VERSION: 63" in yml)

print(f"\n{len(fails)} failures")
sys.exit(1 if fails else 0)
