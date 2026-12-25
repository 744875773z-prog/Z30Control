"""v1.0.62: 固定显示框，拖滑杆照片不动，放大后点裁剪回全图。

根因：content.frame = 渲染图像素尺寸，zoomScale 是绝对值；渲染尺寸
变化（预览/高清/裁剪图切换）时表观缩放跳变、平移到左上局部。
修复：显示框归一化（长边 1000，与像素无关），同宽高比换图只换像素
不碰 zoom/offset；fit 状态禁 pan；pendingFit 下一 runloop 兑现校验。
"""
import pathlib, plistlib, sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
fails = []
def check(name, cond):
    print(("PASS " if cond else "FAIL ") + name)
    if not cond: fails.append(name)

canvas = (ROOT / "Z30Control/Views/Grade/GradePhotoCanvas.swift").read_text()
view = (ROOT / "Z30Control/Views/Grade/ColorGradeView.swift").read_text()
logic = (ROOT / "Z30Control/Views/Grade/GradeZoomLogic.swift").read_text()

# ---- 不变量：同宽高比不同像素 -> 显示框相同 ----
def display_size(w, h):
    s = 1000 / max(w, h)
    return (w * s, h * s)

for (w1, h1), (w2, h2) in [((1050, 1400), (2100, 2800)),
                            ((1400, 1050), (700, 525)),
                            ((3024, 4032), (756, 1008))]:
    a, b = display_size(w1, h1), display_size(w2, h2)
    check(f"显示框与像素无关 {w1}x{h1} vs {w2}x{h2}",
          abs(a[0] - b[0]) < 1e-6 and abs(a[1] - b[1]) < 1e-6
          and abs(max(a) - 1000) < 1e-6)

# ---- 不变量：forceFit 后 zoom=fit 且 offset 居中 ----
def fit_scale(bw, bh, iw, ih):
    return min(bw / iw, bh / ih)

def inset(bw, bh, iw, ih, z):
    return (max(0, (bw - iw * z) / 2), max(0, (bh - ih * z) / 2))

for bw, bh, iw, ih in [(393, 420, 750, 1000), (393, 700, 1000, 750),
                       (820, 600, 750, 1000)]:
    z = fit_scale(bw, bh, iw, ih)
    ix, iy = inset(bw, bh, iw, ih, z)
    # offset=-inset 时图左上角在屏幕 (0,0)+inset，图完整落在 bounds 内居中
    check(f"fit 全图居中 bounds={bw}x{bh} img={iw}x{ih}",
          iw * z <= bw + 1e-6 and ih * z <= bh + 1e-6
          and abs(ix - (bw - iw * z) / 2) < 1e-6
          and abs(iy - (bh - ih * z) / 2) < 1e-6)

# ---- 代码结构 ----
check("displaySize 归一化长边1000",
      "static func displaySize(imageSize: CGSize) -> CGSize" in logic
      and "1000 / max(imageSize.width, imageSize.height)" in logic
      and "GradeFitMath.displaySize" in canvas)
check("content 框用显示尺寸不用像素",
      "content.frame = CGRect(origin: .zero, size: newDisplay)" in canvas
      and "content.frame = CGRect(origin: .zero, size: image.size)" not in canvas)
check("imageView scaleAspectFit", "imageView.contentMode = .scaleAspectFit" in canvas)
same_aspect = canvas.split("同宽高比换图")[1].split("宽高比变化")[0]
check("同宽高比换图只换像素不碰缩放",
      "imageView.image = image" in same_aspect
      and "zoomScale =" not in same_aspect
      and "contentOffset =" not in same_aspect
      and "content.frame =" not in same_aspect)
check("fit 状态禁 pan",
      ".panEnabled(editing: editing)" in canvas and "func panEnabled(editing: Bool)" in logic
      and "scroll?.panGestureRecognizer.isEnabled = false" in canvas)
check("pendingFit 下一 runloop 兑现校验",
      "scheduleFitRetry(epoch: epoch, attempts: 12)" in canvas
      and "DispatchQueue.main.async" in canvas.split("private func scheduleFitRetry")[1][:600])
check("forceFit 同步写 zoom=fit offset=-inset",
      "scroll.zoomScale = fit" in canvas
      and "scroll.contentOffset = CGPoint(x: -inset.left, y: -inset.top)" in canvas)
check("进裁剪/局部强制 fit（种类切换）",
      "handleOverlayTransition(kind: kind)" in canvas
      and "mask<->crop" in canvas)
check("面板高度微调 0.32", "toolPanel(height: geo.size.height * 0.32)" in view)

plist = plistlib.loads((ROOT / "Z30Control/Info.plist").read_bytes())
yml = (ROOT / "project.yml").read_text()
check("版本 1.0.62/63", plist["CFBundleShortVersionString"] == "1.0.62"
      and plist["CFBundleVersion"] == "63")
check("project.yml 一致", "MARKETING_VERSION: 1.0.62" in yml
      and "CURRENT_PROJECT_VERSION: 63" in yml)

print(f"\n{len(fails)} failures")
sys.exit(1 if fails else 0)
