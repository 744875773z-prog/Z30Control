"""v1.0.60: 裁剪缩放确定性重置（第三次复发）。

逻辑层：用与 Swift GradeFitMath 相同的公式断言不变量——
fit 后图完整落在 bounds 内、offset=-inset 时图居中、minZoom=fit、
clampedOffset 不越界。静态层：断言 Coordinator 走唯一 forceFit 路径、
按 overlay 种类判切换、epoch 守卫异步回调、无 animated fit。
"""
import pathlib, plistlib, sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
fails = []
def check(name, cond):
    print(("PASS " if cond else "FAIL ") + name)
    if not cond: fails.append(name)

# ---- 纯函数不变量（镜像 GradeFitMath）----
def fit_scale(bw, bh, iw, ih):
    return min(bw / iw, bh / ih)
def inset(bw, bh, iw, ih, z):
    return max(0, (bw - iw * z) / 2), max(0, (bh - ih * z) / 2)
def clamped(ox, oy, bw, bh, iw, ih, z, ix, iy):
    max_x = max(-ix, iw * z - bw + ix)
    max_y = max(-iy, ih * z - bh + iy)
    return min(max(ox, -ix), max_x), min(max(oy, -iy), max_y)

cases = [
    (402, 380, 1400, 933),   # 横图进裁剪（用户截图场景）
    (402, 380, 933, 1400),   # 竖图
    (402, 700, 1400, 933),   # 面板收起照片区变高
    (402, 300, 2800, 1866),  # 高清重渲染
    (320, 480, 1024, 1024),  # 方图小屏
    (402, 380, 420, 933),    # 裁后窄图
]
ok_fit = ok_center = ok_clamp = True
for bw, bh, iw, ih in cases:
    z = fit_scale(bw, bh, iw, ih)
    ix, iy = inset(bw, bh, iw, ih, z)
    # fit 后图完整落在 bounds 内（至少一维贴边）
    ok_fit &= iw * z <= bw + 1e-9 and ih * z <= bh + 1e-9
    ok_fit &= abs(iw * z - bw) < 1e-6 or abs(ih * z - bh) < 1e-6
    # offset=-inset 时图中心与 bounds 中心重合
    ox, oy = -ix, -iy
    ok_center &= abs((iw * z / 2 - ox) - bw / 2) < 1e-9
    ok_center &= abs((ih * z / 2 - oy) - bh / 2) < 1e-9
    # 放大后任意偏移钳制不越界
    for z2 in (z * 3, z * 10):
        ix2, iy2 = inset(bw, bh, iw, ih, z2)
        cx, cy = clamped(1e6, -1e6, bw, bh, iw, ih, z2, ix2, iy2)
        ok_clamp &= -ix2 - 1e-9 <= cx <= iw * z2 - bw + ix2 + 1e-9
        ok_clamp &= -iy2 - 1e-9 <= cy <= ih * z2 - bh + iy2 + 1e-9
check("fit 后图完整落在 bounds 内且至少一维贴边", ok_fit)
check("offset=-inset 时图居中", ok_center)
check("clampedOffset 不越界", ok_clamp)

# ---- 静态断言 ----
canvas = (ROOT / "Z30Control/Views/Grade/GradePhotoCanvas.swift").read_text()
logic = (ROOT / "Z30Control/Views/Grade/GradeZoomLogic.swift").read_text()
check("纯函数 GradeFitMath 存在（GradeZoomLogic 纯逻辑文件）", "enum GradeFitMath" in logic
      and "static func fitScale" in logic and "static func clampedOffset" in logic
      and "GradeFitMath." in canvas)
check("唯一强制 fit 入口 forceFit 同步写 zoom/minZoom/offset",
      "func forceFit()" in canvas and "scroll.minimumZoomScale = fit" in canvas
      and "scroll.zoomScale = fit" in canvas
      and "scroll.contentOffset = CGPoint(x: -inset.left, y: -inset.top)" in canvas)
check("无 animated fit（适应按钮走 forceFit）",
      "setZoomScale(scroll.minimumZoomScale, animated: true)" not in canvas)
check("按 overlay 种类判切换（mask<->crop 也 fit）",
      'handleOverlayTransition(kind: kind)' in canvas
      and 'guard kind != overlayKind' in canvas)
check("epoch 守卫异步 zoom 回调",
      "self.epoch == e" in canvas and "epoch += 1" in canvas)
check("pendingFit 记账兑现", "pendingFit = true" in canvas and "if pendingFit" in canvas)
check("layout 重入屏蔽 applyingLayout", "guard !applyingLayout" in canvas)
check("旧布尔切换/猜 fit 已删",
      "wasEditing" not in canvas.split("editing 布尔")[1].split("let kind")[1]
      and "lastFitScale" not in canvas and "fittedForSize" not in canvas)

plist = plistlib.loads((ROOT / "Z30Control/Info.plist").read_bytes())
yml = (ROOT / "project.yml").read_text()
check("版本 1.0.62/62", plist["CFBundleShortVersionString"] == "1.0.62"
      and plist["CFBundleVersion"] == "63")
check("project.yml 一致", "MARKETING_VERSION: 1.0.62" in yml
      and "CURRENT_PROJECT_VERSION: 63" in yml)

print(f"\n{len(fails)} failures")
sys.exit(1 if fails else 0)
