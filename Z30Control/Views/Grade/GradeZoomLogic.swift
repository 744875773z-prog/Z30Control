//
//  GradeZoomLogic.swift
//  Z30Control
//
//  v1.0.62：缩放/fit/换图纯逻辑（只依赖 Foundation），画布与 CI 逻辑
//  验证共用同一份代码。CI 构建前用 swiftc 编译本文件 +
//  Tests/logic/main.swift 运行断言，失败则构建失败。
//

import Foundation
import CoreGraphics

struct GradeInset: Equatable {
    var top: CGFloat = 0
    var left: CGFloat = 0
    var bottom: CGFloat = 0
    var right: CGFloat = 0
}

/// 缩放状态的纯逻辑快照：zoom 相对归一化显示框定义。
struct GradeZoomState: Equatable {
    var zoom: CGFloat
    var offset: CGPoint
    var fitLocked: Bool

    /// fit 状态或编辑中禁用 pan（单击/双指不受影响）。
    func panEnabled(editing: Bool) -> Bool { !editing && !fitLocked }
}

enum GradeFitMath {
    /// 归一化显示尺寸：长边固定 1000，同宽高比不同像素尺寸结果相同，
    /// 换渲染尺寸不改变表观缩放。
    static func displaySize(imageSize: CGSize) -> CGSize {
        guard imageSize.width > 0, imageSize.height > 0 else { return .zero }
        let s = 1000 / max(imageSize.width, imageSize.height)
        return CGSize(width: imageSize.width * s, height: imageSize.height * s)
    }

    static func sameAspect(_ a: CGSize, _ b: CGSize) -> Bool {
        guard a.width > 0, a.height > 0, b.width > 0, b.height > 0 else { return false }
        return abs(a.width / a.height - b.width / b.height) < 0.001
    }

    static func fitScale(bounds: CGSize, imageSize: CGSize) -> CGFloat {
        guard bounds.width > 0, bounds.height > 0,
              imageSize.width > 0, imageSize.height > 0 else { return 1 }
        return min(bounds.width / imageSize.width, bounds.height / imageSize.height)
    }

    static func inset(bounds: CGSize, imageSize: CGSize, zoom: CGFloat) -> GradeInset {
        let x = max(0, (bounds.width - imageSize.width * zoom) / 2)
        let y = max(0, (bounds.height - imageSize.height * zoom) / 2)
        return GradeInset(top: y, left: x, bottom: y, right: x)
    }

    static func clampedOffset(_ offset: CGPoint, bounds: CGSize, imageSize: CGSize,
                              zoom: CGFloat, inset: GradeInset) -> CGPoint {
        let maxX = max(-inset.left, imageSize.width * zoom - bounds.width + inset.right)
        let maxY = max(-inset.top, imageSize.height * zoom - bounds.height + inset.bottom)
        return CGPoint(x: min(max(offset.x, -inset.left), maxX),
                       y: min(max(offset.y, -inset.top), maxY))
    }

    /// 强制 fit 的目标状态：zoom=fit、offset=-inset（全图居中）、锁定。
    /// 进裁剪/局部、适应按钮都落到这个状态。
    static func forceFitState(bounds: CGSize, displaySize: CGSize) -> GradeZoomState {
        let fit = fitScale(bounds: bounds, imageSize: displaySize)
        let inset = inset(bounds: bounds, imageSize: displaySize, zoom: fit)
        return GradeZoomState(zoom: fit,
                              offset: CGPoint(x: -inset.left, y: -inset.top),
                              fitLocked: true)
    }

    /// 换图后的状态：同宽高比（拖滑杆重渲染/预览↔高清）原样返回，
    /// zoom/offset 纹丝不动；宽高比变化且处于 fit/编辑/重置时回全图；
    /// 已放大且宽高比变化时保留相对缩放倍数与中心。
    static func stateAfterImageSwap(_ state: GradeZoomState,
                                    oldDisplay: CGSize, newDisplay: CGSize,
                                    bounds: CGSize,
                                    editing: Bool, resetZoom: Bool) -> GradeZoomState {
        if !resetZoom, oldDisplay.width > 0, sameAspect(oldDisplay, newDisplay) {
            return state
        }
        let oldFit = fitScale(bounds: bounds, imageSize: oldDisplay)
        let ratio = oldFit > 0 ? state.zoom / oldFit : 1
        if resetZoom || state.fitLocked || editing || ratio <= 1.02 {
            return forceFitState(bounds: bounds, displaySize: newDisplay)
        }
        let newFit = fitScale(bounds: bounds, imageSize: newDisplay)
        let target = newFit * ratio
        let centerNorm = CGPoint(
            x: oldDisplay.width > 0 && state.zoom > 0
                ? (state.offset.x + bounds.width / 2) / state.zoom / oldDisplay.width : 0.5,
            y: oldDisplay.height > 0 && state.zoom > 0
                ? (state.offset.y + bounds.height / 2) / state.zoom / oldDisplay.height : 0.5)
        let inset = inset(bounds: bounds, imageSize: newDisplay, zoom: target)
        let offset = clampedOffset(
            CGPoint(x: centerNorm.x * newDisplay.width * target - bounds.width / 2,
                    y: centerNorm.y * newDisplay.height * target - bounds.height / 2),
            bounds: bounds, imageSize: newDisplay, zoom: target, inset: inset)
        return GradeZoomState(zoom: target, offset: offset, fitLocked: false)
    }
}
