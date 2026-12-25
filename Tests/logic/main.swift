// CI 逻辑验证：与 App 共用 GradeZoomLogic.swift，swiftc 编译运行。
// 覆盖：拖滑杆换图 zoom/offset 不变、放大进裁剪 forceFit 全图、
// 适应按钮回全图、fit 状态 pan 禁用。任一断言失败 exit(1) 使构建失败。
import Foundation

var failures = 0
func check(_ name: String, _ cond: Bool) {
    print((cond ? "PASS " : "FAIL ") + name)
    if !cond { failures += 1 }
}
func approx(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) < 0.0001 }

let bounds = CGSize(width: 393, height: 420)  // 面板展开时照片区量级

// 1. 显示框与像素无关：同宽高比不同像素 -> 同一显示框
let d1 = GradeFitMath.displaySize(imageSize: CGSize(width: 1050, height: 1400))
let d2 = GradeFitMath.displaySize(imageSize: CGSize(width: 2100, height: 2800))
let d3 = GradeFitMath.displaySize(imageSize: CGSize(width: 3024, height: 4032))
check("显示框与像素无关", d1 == d2 && approx(d1.width, d3.width) && approx(max(d1.width, d1.height), 1000))

// 2. 拖滑杆换图：fit 状态与放大状态下，同宽高比换渲染尺寸状态原样
let fitState = GradeFitMath.forceFitState(bounds: bounds, displaySize: d1)
let swappedFit = GradeFitMath.stateAfterImageSwap(
    fitState, oldDisplay: d1, newDisplay: d2, bounds: bounds, editing: false, resetZoom: false)
check("拖滑杆换图 fit 状态 zoom/offset 不变", swappedFit == fitState)

let zoomed = GradeZoomState(zoom: fitState.zoom * 3,
                            offset: CGPoint(x: 120, y: 300), fitLocked: false)
let swappedZoomed = GradeFitMath.stateAfterImageSwap(
    zoomed, oldDisplay: d1, newDisplay: d2, bounds: bounds, editing: false, resetZoom: false)
check("拖滑杆换图 放大状态 zoom/offset 不变", swappedZoomed == zoomed)

// 3. 放大状态进裁剪：宽高比变化 + editing -> forceFit 全图居中
let cropDisplay = GradeFitMath.displaySize(imageSize: CGSize(width: 1400, height: 1400))
let inCrop = GradeFitMath.stateAfterImageSwap(
    zoomed, oldDisplay: d1, newDisplay: cropDisplay, bounds: bounds, editing: true, resetZoom: false)
let cropFit = GradeFitMath.fitScale(bounds: bounds, imageSize: cropDisplay)
let cropInset = GradeFitMath.inset(bounds: bounds, imageSize: cropDisplay, zoom: cropFit)
check("放大进裁剪 forceFit 全图",
      approx(inCrop.zoom, cropFit) && inCrop.fitLocked
      && approx(inCrop.offset.x, -cropInset.left) && approx(inCrop.offset.y, -cropInset.top)
      && cropDisplay.width * inCrop.zoom <= bounds.width + 0.001
      && cropDisplay.height * inCrop.zoom <= bounds.height + 0.001)

// 4. 适应按钮：任意放大状态 -> forceFitState 全图居中
let back = GradeFitMath.forceFitState(bounds: bounds, displaySize: d1)
check("适应按钮回全图居中",
      back.fitLocked && approx(back.zoom, GradeFitMath.fitScale(bounds: bounds, imageSize: d1))
      && d1.width * back.zoom <= bounds.width + 0.001
      && d1.height * back.zoom <= bounds.height + 0.001
      && approx(back.offset.x, -(bounds.width - d1.width * back.zoom) / 2))

// 5. fit 状态 pan 禁用，放大非编辑可用，编辑中禁用
check("fit 状态 pan 禁用", !fitState.panEnabled(editing: false))
check("放大状态 pan 可用", zoomed.panEnabled(editing: false))
check("编辑中 pan 禁用", !zoomed.panEnabled(editing: true))

// 6. 已放大宽高比变化（非编辑）：保留相对倍数
let rotated = GradeFitMath.stateAfterImageSwap(
    zoomed, oldDisplay: d1,
    newDisplay: GradeFitMath.displaySize(imageSize: CGSize(width: 1400, height: 1050)),
    bounds: bounds, editing: false, resetZoom: false)
let rotFit = GradeFitMath.fitScale(bounds: bounds,
                                   imageSize: GradeFitMath.displaySize(imageSize: CGSize(width: 1400, height: 1050)))
check("放大换宽高比保留相对倍数", approx(rotated.zoom / rotFit, 3) && !rotated.fitLocked)

print(failures == 0 ? "LOGIC TESTS ALL PASS" : "LOGIC TESTS \(failures) FAILURES")
exit(failures == 0 ? 0 : 1)
