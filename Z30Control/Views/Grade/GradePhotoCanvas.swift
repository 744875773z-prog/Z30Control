//
//  GradePhotoCanvas.swift
//  Z30Control
//
//  v1.0.55：调色预览画布，学苹果图库：照片尽量大、双指缩放、拖动平移、
//  双击适应/100%、单击收放面板、长按看原图。局部蒙版与裁剪框直接在
//  照片上拖（编辑时关单指平移，双指缩放仍可用），缩放状态调滑杆不丢。
//

import SwiftUI
import UIKit

enum GradeOverlayMode: Equatable {
    case none
    case mask(LocalMask, showOverlay: Bool, brushRadius: Double, brushErase: Bool)
    case crop(CropSettings)
}

struct GradePhotoCanvas: UIViewRepresentable {
    var image: UIImage?
    var photoID: UUID?
    var overlayMode: GradeOverlayMode
    var resetZoomToken: Int = 0
    var onTapChrome: () -> Void
    var onLongPressOriginal: (Bool) -> Void
    var onZoomRatio: (Double) -> Void
    var onEditBegin: () -> Void
    var onMaskChange: (LocalMask, Bool) -> Void   // (mask, 是否提交入撤销栈)
    var onCropChange: (CropSettings, Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> GradeScrollView {
        let scroll = GradeScrollView()
        scroll.backgroundColor = .black
        scroll.showsHorizontalScrollIndicator = false
        scroll.showsVerticalScrollIndicator = false
        scroll.delegate = context.coordinator
        scroll.bouncesZoom = true
        let content = UIView()
        let imageView = UIImageView()
        imageView.contentMode = .scaleAspectFit
        let overlay = GradeOverlayView()
        overlay.backgroundColor = .clear
        overlay.isOpaque = false
        content.addSubview(imageView)
        content.addSubview(overlay)
        scroll.addSubview(content)
        context.coordinator.scroll = scroll
        context.coordinator.content = content
        context.coordinator.imageView = imageView
        context.coordinator.overlay = overlay
        overlay.coordinator = context.coordinator

        let doubleTap = UITapGestureRecognizer(target: context.coordinator,
                                               action: #selector(Coordinator.doubleTapped(_:)))
        doubleTap.numberOfTapsRequired = 2
        scroll.addGestureRecognizer(doubleTap)
        let singleTap = UITapGestureRecognizer(target: context.coordinator,
                                               action: #selector(Coordinator.singleTapped(_:)))
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)
        scroll.addGestureRecognizer(singleTap)
        let longPress = UILongPressGestureRecognizer(target: context.coordinator,
                                                     action: #selector(Coordinator.longPressed(_:)))
        longPress.minimumPressDuration = 0.35
        scroll.addGestureRecognizer(longPress)
        context.coordinator.longPress = longPress
        scroll.onLayout = { [weak coordinator = context.coordinator] in
            coordinator?.layoutIfNeeded()
        }
        return scroll
    }

    func updateUIView(_ scroll: GradeScrollView, context: Context) {
        let c = context.coordinator
        c.parent = self
        c.overlay.mode = overlayMode
        c.overlay.setNeedsDisplay()
        let editing: Bool
        switch overlayMode {
        case .none: editing = false
        default: editing = true
        }
        scroll.panGestureRecognizer.isEnabled = GradeZoomState(zoom: scroll.zoomScale, offset: scroll.contentOffset, fitLocked: c.fitLocked).panEnabled(editing: editing)
        scroll.pinchGestureRecognizer?.isEnabled = true
        c.longPress?.isEnabled = !editing
        // v1.0.59：先换图再处理进/出编辑的缩放保存恢复，避免用旧图尺寸
        // fit 新图（进裁剪整页灰白）；image 为 nil 时保留旧图不清空。
        if let image = image {
            if c.currentPhotoID != photoID {
                c.currentPhotoID = photoID
                c.setImage(image, resetZoom: true)
            } else if c.imageView.image !== image {
                c.setImage(image, resetZoom: false)
            }
        }
        // v1.0.60：按 overlay 种类（none/mask/crop）判切换，不再只看
        // editing 布尔——局部<->裁剪互切时 wasEditing 已是 true，旧代码
        // 直接 return 不重 fit，放大状态被带进裁剪且回不去。
        let kind: String
        switch overlayMode {
        case .none: kind = "none"
        case .mask: kind = "mask"
        case .crop: kind = "crop"
        }
        c.handleOverlayTransition(kind: kind)
        if c.lastResetZoomToken != resetZoomToken {
            c.lastResetZoomToken = resetZoomToken
            c.fitToScreen(animated: true)
        }
        c.layoutIfNeeded()
    }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        var parent: GradePhotoCanvas
        weak var scroll: GradeScrollView?
        weak var content: UIView?
        weak var imageView: UIImageView!
        weak var overlay: GradeOverlayView!
        weak var longPress: UILongPressGestureRecognizer?
        var currentPhotoID: UUID?
        private var imageSize: CGSize = .zero  // 归一化显示尺寸（长边1000），与像素无关
        private var pixelSize: CGSize = .zero
        /// v1.0.60 确定性缩放状态机（裁剪放大回不去第三次复发后重写）：
        /// - epoch：每次强制 fit/进出编辑/双击放大都递增；异步 zoom 回调
        ///   携带 epoch，过期回调直接丢弃，旧 zoom 不会被写回。
        /// - pendingFit：bounds/image 尚无效时先记账，下一次有效 layout
        ///   必须兑现，不靠时序碰运气。
        /// - applyingLayout：自己改 zoom/inset/offset 时屏蔽 layout 回调
        ///   重入（旧代码在 animated zoom 中途被 layoutIfNeeded 改 zoom，
        ///   动画完成又把旧中心/偏移写回，适应按钮因此救不回来）。
        /// - fitLocked 只在 bounds 尺寸或图片变化时由 layout 兑现 fit，
        ///   不在每次 layout 强拉 zoom（否则和双指缩放打架）。
        private var epoch = 0
        private var pendingFit = true
        private var applyingLayout = false
        var fitLocked = true
        private var lastFitBounds: CGSize = .zero
        private var lastFitImageSize: CGSize = .zero
        private var overlayKind = "none"
        private var savedZoomRatio: CGFloat = 1
        private var savedCenterNorm = CGPoint(x: 0.5, y: 0.5)
        var lastResetZoomToken = 0

        private var isEditing: Bool { overlayKind != "none" }

        init(_ parent: GradePhotoCanvas) { self.parent = parent }

        func setImage(_ image: UIImage, resetZoom: Bool) {
            guard let scroll = scroll, let content = content else { return }
            let newDisplay = GradeFitMath.displaySize(imageSize: image.size)
            // v1.0.62：同宽高比换图（拖滑杆重渲染/预览↔高清）只换像素，
            // 显示框/zoom/offset/inset 一律不碰——拖滑杆照片纹丝不动。
            // 旧代码 content.frame=像素尺寸，渲染尺寸一变表观缩放就跳。
            if !resetZoom, imageSize.width > 0,
               GradeFitMath.sameAspect(newDisplay, imageSize) {
                imageView.image = image
                pixelSize = image.size
                updateZoomLimits()
                overlay.setNeedsDisplay()
                return
            }
            // 宽高比变化（进/出裁剪、旋转）：保存相对缩放与中心，换框后恢复
            let oldRatio = scroll.minimumZoomScale > 0 ? scroll.zoomScale / scroll.minimumZoomScale : 1
            var centerNorm = CGPoint(x: 0.5, y: 0.5)
            if imageSize.width > 0, scroll.zoomScale > 0 {
                centerNorm = CGPoint(
                    x: (scroll.contentOffset.x + scroll.bounds.width / 2) / scroll.zoomScale / imageSize.width,
                    y: (scroll.contentOffset.y + scroll.bounds.height / 2) / scroll.zoomScale / imageSize.height)
            }
            imageView.image = image
            pixelSize = image.size
            imageSize = newDisplay
            content.frame = CGRect(origin: .zero, size: newDisplay)
            imageView.frame = content.bounds
            overlay.frame = content.bounds
            scroll.contentSize = newDisplay
            if resetZoom || fitLocked || isEditing || oldRatio <= 1.02 {
                forceFit()
            } else {
                updateZoomLimits()
                let target = min(max(scroll.minimumZoomScale * oldRatio,
                                     scroll.minimumZoomScale), scroll.maximumZoomScale)
                let inset = GradeFitMath.inset(bounds: scroll.bounds.size,
                                               imageSize: imageSize, zoom: target)
                applyingLayout = true
                scroll.zoomScale = target
                scroll.contentInset = UIEdgeInsets(top: inset.top, left: inset.left, bottom: inset.bottom, right: inset.right)
                scroll.contentOffset = GradeFitMath.clampedOffset(
                    CGPoint(x: centerNorm.x * imageSize.width * target - scroll.bounds.width / 2,
                            y: centerNorm.y * imageSize.height * target - scroll.bounds.height / 2),
                    bounds: scroll.bounds.size, imageSize: imageSize, zoom: target, inset: inset)
                applyingLayout = false
            }
            overlay.setNeedsDisplay()
        }

        private func updateZoomLimits() {
            guard let scroll = scroll, imageSize.width > 0, scroll.bounds.width > 0 else { return }
            let fit = GradeFitMath.fitScale(bounds: scroll.bounds.size, imageSize: imageSize)
            scroll.minimumZoomScale = fit
            // 100% = 1 图像像素对 1 屏幕像素；上限再放宽一倍看细节
            scroll.maximumZoomScale = max(fit * 10, pixelZoom * 2)
        }

        /// 100% 像素对应的 zoom（显示框归一化后按像素/显示比换算）
        private var pixelZoom: CGFloat {
            guard imageSize.width > 0, pixelSize.width > 0 else { return 1 }
            return (pixelSize.width / imageSize.width) / UIScreen.main.scale
        }

        /// 唯一强制 fit 入口：递增 epoch 作废旧异步回调，同步（非动画）
        /// 把 zoom/minZoom/inset/offset 一次写到 fit 状态。进裁剪/局部、
        /// 适应按钮、换图都走这里，不存在第二条路径。
        func forceFit() {
            epoch += 1
            fitLocked = true
            pendingFit = true
            scroll?.panGestureRecognizer.isEnabled = false
            applyFit()
            if pendingFit { scheduleFitRetry(epoch: epoch, attempts: 12) }
            notifyZoomRatio(1)
        }

        /// bounds 当下无效且之后可能不再触发 layout 时，下一 runloop 兑现
        /// pendingFit 并校验；epoch 变了说明已有新状态，旧重试作废。
        private func scheduleFitRetry(epoch e: Int, attempts: Int) {
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.epoch == e, self.pendingFit else { return }
                self.applyFit()
                if self.pendingFit, attempts > 0 {
                    self.scheduleFitRetry(epoch: e, attempts: attempts - 1)
                }
            }
        }

        /// 兑现 pendingFit。bounds/image 无效时保留记账，等 layout 再来。
        private func applyFit() {
            guard let scroll = scroll, imageSize.width > 0, imageSize.height > 0,
                  scroll.bounds.width > 0, scroll.bounds.height > 0 else { return }
            let fit = GradeFitMath.fitScale(bounds: scroll.bounds.size, imageSize: imageSize)
            let inset = GradeFitMath.inset(bounds: scroll.bounds.size, imageSize: imageSize, zoom: fit)
            applyingLayout = true
            scroll.minimumZoomScale = fit
            scroll.maximumZoomScale = max(fit * 10, pixelZoom * 2)
            scroll.zoomScale = fit
            scroll.contentInset = UIEdgeInsets(top: inset.top, left: inset.left, bottom: inset.bottom, right: inset.right)
            scroll.contentOffset = CGPoint(x: -inset.left, y: -inset.top)
            applyingLayout = false
            pendingFit = false
            lastFitBounds = scroll.bounds.size
            lastFitImageSize = imageSize
        }

        func layoutIfNeeded() {
            guard !applyingLayout, let scroll = scroll,
                  imageSize.width > 0, scroll.bounds.width > 0 else { return }
            if pendingFit {
                applyFit()
            } else if fitLocked,
                      lastFitBounds != scroll.bounds.size || lastFitImageSize != imageSize {
                // 面板开合改变照片区尺寸：按新 bounds 重新 fit 全图
                pendingFit = true
                applyFit()
            } else if !fitLocked {
                updateZoomLimits()
                applyingLayout = true
                let ins = GradeFitMath.inset(bounds: scroll.bounds.size,
                                             imageSize: imageSize, zoom: scroll.zoomScale)
                scroll.contentInset = UIEdgeInsets(top: ins.top, left: ins.left, bottom: ins.bottom, right: ins.right)
                applyingLayout = false
            }
        }

        func fitToScreen(animated: Bool) {
            // 不再用 animated zoom：动画中途 layout 回调改 zoom/offset、
            // 动画完成写回旧中心，是适应按钮救不回来的时序根源之一。
            forceFit()
        }

        /// 按种类切换：none->mask/crop 保存缩放并强制 fit 全图；
        /// mask<->crop 互切同样强制 fit（旧布尔判切换漏掉这条）；
        /// mask/crop->none 确定性恢复进编辑前缩放或 fit。
        func handleOverlayTransition(kind: String) {
            guard kind != overlayKind else { return }
            let old = overlayKind
            overlayKind = kind
            if kind != "none" {
                if old == "none", let scroll = scroll,
                   scroll.minimumZoomScale > 0, imageSize.width > 0 {
                    savedZoomRatio = scroll.zoomScale / scroll.minimumZoomScale
                    let cx = (scroll.contentOffset.x + scroll.bounds.width / 2) / max(scroll.zoomScale, 0.0001)
                    let cy = (scroll.contentOffset.y + scroll.bounds.height / 2) / max(scroll.zoomScale, 0.0001)
                    savedCenterNorm = CGPoint(x: cx / imageSize.width, y: cy / imageSize.height)
                }
                forceFit()
            } else {
                epoch += 1
                guard let scroll = scroll, imageSize.width > 0, scroll.bounds.width > 0,
                      savedZoomRatio > 1.05 else {
                    forceFit()
                    return
                }
                fitLocked = false
                pendingFit = false
                updateZoomLimits()
                let target = min(max(scroll.minimumZoomScale * savedZoomRatio,
                                     scroll.minimumZoomScale), scroll.maximumZoomScale)
                let inset = GradeFitMath.inset(bounds: scroll.bounds.size,
                                               imageSize: imageSize, zoom: target)
                applyingLayout = true
                scroll.zoomScale = target
                scroll.contentInset = UIEdgeInsets(top: inset.top, left: inset.left, bottom: inset.bottom, right: inset.right)
                scroll.contentOffset = GradeFitMath.clampedOffset(
                    CGPoint(x: savedCenterNorm.x * imageSize.width * target - scroll.bounds.width / 2,
                            y: savedCenterNorm.y * imageSize.height * target - scroll.bounds.height / 2),
                    bounds: scroll.bounds.size, imageSize: imageSize, zoom: target, inset: inset)
                applyingLayout = false
                scroll.panGestureRecognizer.isEnabled = !isEditing
                notifyZoomRatio(Double(savedZoomRatio))
            }
        }

        /// 回调异步派发并带 epoch：过期回调（进裁剪前排队的放大比例等）
        /// 直接丢弃，避免触发高清重渲染换图后把旧 zoom 写回。
        func notifyZoomRatio(_ ratio: Double) {
            let cb = parent.onZoomRatio
            let e = epoch
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.epoch == e else { return }
                cb(ratio)
            }
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { content }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            guard !applyingLayout, imageSize.width > 0 else { return }
            applyingLayout = true
            let ins = GradeFitMath.inset(bounds: scrollView.bounds.size,
                                         imageSize: imageSize, zoom: scrollView.zoomScale)
            scrollView.contentInset = UIEdgeInsets(top: ins.top, left: ins.left, bottom: ins.bottom, right: ins.right)
            applyingLayout = false
        }

        func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
            epoch += 1
            let ratio = Double(scale / max(scrollView.minimumZoomScale, 0.0001))
            fitLocked = ratio <= 1.02
            scrollView.panGestureRecognizer.isEnabled = !fitLocked && !isEditing
            if fitLocked { forceFit() } else { notifyZoomRatio(ratio) }
        }

        @objc func singleTapped(_ gesture: UITapGestureRecognizer) {
            if case .none = parent.overlayMode { parent.onTapChrome() }
        }

        @objc func doubleTapped(_ gesture: UITapGestureRecognizer) {
            guard let scroll = scroll, imageSize.width > 0 else { return }
            if scroll.zoomScale > scroll.minimumZoomScale * 1.1 {
                forceFit()
            } else {
                epoch += 1
                fitLocked = false
                pendingFit = false
                let target = min(scroll.maximumZoomScale,
                                 max(pixelZoom, scroll.minimumZoomScale * 3))
                scroll.panGestureRecognizer.isEnabled = true
                let point = gesture.location(in: content)
                let w = scroll.bounds.width / target
                let h = scroll.bounds.height / target
                scroll.zoom(to: CGRect(x: point.x - w / 2, y: point.y - h / 2, width: w, height: h),
                            animated: true)
                notifyZoomRatio(Double(target / max(scroll.minimumZoomScale, 0.0001)))
            }
        }

        @objc func longPressed(_ gesture: UILongPressGestureRecognizer) {
            switch gesture.state {
            case .began: parent.onLongPressOriginal(true)
            case .ended, .cancelled, .failed: parent.onLongPressOriginal(false)
            default: break
            }
        }
    }
}

final class GradeScrollView: UIScrollView {
    var onLayout: (() -> Void)?
    override func layoutSubviews() {
        super.layoutSubviews()
        onLayout?()
    }
}

// MARK: - 蒙版 / 裁剪框覆盖层（坐标归一化，左上原点）

final class GradeOverlayView: UIView {
    var mode: GradeOverlayMode = .none
    weak var coordinator: GradePhotoCanvas.Coordinator?
    private var dragTarget = ""
    private var lastPoint: CGPoint = .zero
    private var workingMask: LocalMask?
    private var workingCrop: CropSettings?

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if case .none = mode { return nil }
        return super.hitTest(point, with: event)
    }

    private func norm(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x / max(bounds.width, 1), y: point.y / max(bounds.height, 1))
    }
    private func denorm(_ x: Double, _ y: Double) -> CGPoint {
        CGPoint(x: CGFloat(x) * bounds.width, y: CGFloat(y) * bounds.height)
    }
    private var hitRadius: CGFloat {
        let zoom = coordinator?.scroll?.zoomScale ?? 1
        return 34 / max(zoom, 0.01)
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        switch mode {
        case .none:
            break
        case .mask(let mask, let showOverlay, _, _):
            drawMask(mask, showOverlay: showOverlay, ctx: ctx)
        case .crop(let crop):
            drawCrop(crop, ctx: ctx)
        }
    }

    private func drawHandle(_ point: CGPoint, ctx: CGContext) {
        let r: CGFloat = 11 / max(coordinator?.scroll?.zoomScale ?? 1, 0.01)
        ctx.setFillColor(UIColor.white.cgColor)
        ctx.setStrokeColor(UIColor.systemBlue.cgColor)
        ctx.setLineWidth(2.5 / max(coordinator?.scroll?.zoomScale ?? 1, 0.01))
        ctx.fillEllipse(in: CGRect(x: point.x - r, y: point.y - r, width: r * 2, height: r * 2))
        ctx.strokeEllipse(in: CGRect(x: point.x - r, y: point.y - r, width: r * 2, height: r * 2))
    }

    private func drawMask(_ mask: LocalMask, showOverlay: Bool, ctx: CGContext) {
        let zoom = max(coordinator?.scroll?.zoomScale ?? 1, 0.01)
        let red = UIColor.systemRed.withAlphaComponent(0.32)
        switch mask.kind {
        case "linear":
            let p0 = denorm(mask.x0, mask.y0), p1 = denorm(mask.x1, mask.y1)
            if showOverlay {
                // 全效侧半平面近似涂红
                let dx = p1.x - p0.x, dy = p1.y - p0.y
                let len = max(hypot(dx, dy), 1)
                let nx = -dy / len, ny = dx / len
                let big = max(bounds.width, bounds.height) * 2
                let mid = CGPoint(x: (p0.x + p1.x) / 2, y: (p0.y + p1.y) / 2)
                let back = CGPoint(x: mid.x - dx / len * big, y: mid.y - dy / len * big)
                ctx.setFillColor(red.cgColor)
                ctx.beginPath()
                ctx.move(to: CGPoint(x: mid.x + nx * big, y: mid.y + ny * big))
                ctx.addLine(to: CGPoint(x: mid.x - nx * big, y: mid.y - ny * big))
                ctx.addLine(to: CGPoint(x: back.x - nx * big, y: back.y - ny * big))
                ctx.addLine(to: CGPoint(x: back.x + nx * big, y: back.y + ny * big))
                ctx.closePath()
                ctx.fillPath()
            }
            ctx.setStrokeColor(UIColor.white.cgColor)
            ctx.setLineWidth(2 / zoom)
            ctx.beginPath(); ctx.move(to: p0); ctx.addLine(to: p1); ctx.strokePath()
            drawHandle(p0, ctx: ctx)
            drawHandle(p1, ctx: ctx)
        case "radial":
            let c = denorm(mask.cx, mask.cy)
            let rx = CGFloat(mask.rx) * bounds.width
            let ry = CGFloat(mask.ry) * bounds.height
            let ellipse = CGRect(x: c.x - rx, y: c.y - ry, width: rx * 2, height: ry * 2)
            if showOverlay {
                ctx.setFillColor(red.cgColor)
                ctx.fillEllipse(in: ellipse)
            }
            ctx.setStrokeColor(UIColor.white.cgColor)
            ctx.setLineWidth(2 / zoom)
            ctx.strokeEllipse(in: ellipse)
            drawHandle(c, ctx: ctx)
            drawHandle(CGPoint(x: c.x + rx, y: c.y), ctx: ctx)
            drawHandle(CGPoint(x: c.x, y: c.y + ry), ctx: ctx)
        default: // brush
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            for stroke in mask.strokes where !stroke.points.isEmpty {
                let color = stroke.erase ? UIColor.systemBlue.withAlphaComponent(0.4)
                                         : UIColor.systemRed.withAlphaComponent(showOverlay ? 0.4 : 0.18)
                ctx.setStrokeColor(color.cgColor)
                ctx.setFillColor(color.cgColor)
                ctx.setLineWidth(max(2, CGFloat(stroke.radius) * 2 * bounds.width))
                let pts = stroke.points.map { denorm($0.x, $0.y) }
                if pts.count == 1 {
                    let r = max(1, CGFloat(stroke.radius) * bounds.width)
                    ctx.fillEllipse(in: CGRect(x: pts[0].x - r, y: pts[0].y - r, width: r * 2, height: r * 2))
                } else {
                    ctx.beginPath()
                    ctx.move(to: pts[0])
                    for pt in pts.dropFirst() { ctx.addLine(to: pt) }
                    ctx.strokePath()
                }
            }
        }
    }

    private func drawCrop(_ crop: CropSettings, ctx: CGContext) {
        let r = CGRect(x: CGFloat(crop.x) * bounds.width, y: CGFloat(crop.y) * bounds.height,
                       width: CGFloat(crop.w) * bounds.width, height: CGFloat(crop.h) * bounds.height)
        ctx.setFillColor(UIColor.black.withAlphaComponent(0.55).cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: bounds.width, height: r.minY))
        ctx.fill(CGRect(x: 0, y: r.maxY, width: bounds.width, height: bounds.height - r.maxY))
        ctx.fill(CGRect(x: 0, y: r.minY, width: r.minX, height: r.height))
        ctx.fill(CGRect(x: r.maxX, y: r.minY, width: bounds.width - r.maxX, height: r.height))
        let zoom = max(coordinator?.scroll?.zoomScale ?? 1, 0.01)
        ctx.setStrokeColor(UIColor.white.cgColor)
        ctx.setLineWidth(2 / zoom)
        ctx.stroke(r)
        ctx.setStrokeColor(UIColor.white.withAlphaComponent(0.45).cgColor)
        ctx.setLineWidth(1 / zoom)
        for i in 1..<3 {
            let t = CGFloat(i) / 3
            ctx.beginPath()
            ctx.move(to: CGPoint(x: r.minX + r.width * t, y: r.minY))
            ctx.addLine(to: CGPoint(x: r.minX + r.width * t, y: r.maxY))
            ctx.move(to: CGPoint(x: r.minX, y: r.minY + r.height * t))
            ctx.addLine(to: CGPoint(x: r.maxX, y: r.minY + r.height * t))
            ctx.strokePath()
        }
        for corner in [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY),
                       CGPoint(x: r.minX, y: r.maxY), CGPoint(x: r.maxX, y: r.maxY)] {
            drawHandle(corner, ctx: ctx)
        }
    }

    // MARK: 触摸编辑

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        // 双指缩放交给 scrollView，覆盖层不抢多点触摸
        if (event?.allTouches?.count ?? touches.count) > 1 {
            workingMask = nil; workingCrop = nil; dragTarget = ""
            return
        }
        guard let touch = touches.first else { return }
        let point = touch.location(in: self)
        lastPoint = point
        coordinator?.parent.onEditBegin()
        switch mode {
        case .mask(let mask, _, let brushRadius, let brushErase):
            var m = mask
            let n = norm(point)
            if m.kind == "brush" {
                var stroke = BrushStroke()
                stroke.radius = brushRadius
                stroke.erase = brushErase
                stroke.points = [BrushPoint(x: Double(n.x), y: Double(n.y))]
                m.strokes.append(stroke)
                dragTarget = "brush"
                workingMask = m
                coordinator?.parent.onMaskChange(m, false)
            } else if m.kind == "linear" {
                if hypot(point.x - denorm(m.x0, m.y0).x, point.y - denorm(m.x0, m.y0).y) < hitRadius {
                    dragTarget = "p0"
                } else if hypot(point.x - denorm(m.x1, m.y1).x, point.y - denorm(m.x1, m.y1).y) < hitRadius {
                    dragTarget = "p1"
                } else {
                    dragTarget = "move"
                }
                workingMask = m
            } else {
                let c = denorm(m.cx, m.cy)
                let right = CGPoint(x: c.x + CGFloat(m.rx) * bounds.width, y: c.y)
                let bottom = CGPoint(x: c.x, y: c.y + CGFloat(m.ry) * bounds.height)
                if hypot(point.x - right.x, point.y - right.y) < hitRadius {
                    dragTarget = "rx"
                } else if hypot(point.x - bottom.x, point.y - bottom.y) < hitRadius {
                    dragTarget = "ry"
                } else {
                    dragTarget = "center"
                }
                workingMask = m
            }
        case .crop(let crop):
            workingCrop = crop
            let r = CGRect(x: CGFloat(crop.x) * bounds.width, y: CGFloat(crop.y) * bounds.height,
                           width: CGFloat(crop.w) * bounds.width, height: CGFloat(crop.h) * bounds.height)
            let corners: [(String, CGPoint)] = [("tl", CGPoint(x: r.minX, y: r.minY)),
                                                ("tr", CGPoint(x: r.maxX, y: r.minY)),
                                                ("bl", CGPoint(x: r.minX, y: r.maxY)),
                                                ("br", CGPoint(x: r.maxX, y: r.maxY))]
            dragTarget = "move"
            for (name, corner) in corners
            where hypot(point.x - corner.x, point.y - corner.y) < hitRadius {
                dragTarget = name
            }
        case .none:
            break
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        if (event?.allTouches?.count ?? touches.count) > 1 { return }
        guard let touch = touches.first else { return }
        let point = touch.location(in: self)
        let n = norm(point)
        let dn = CGPoint(x: (point.x - lastPoint.x) / max(bounds.width, 1),
                         y: (point.y - lastPoint.y) / max(bounds.height, 1))
        lastPoint = point
        if var m = workingMask {
            switch dragTarget {
            case "brush":
                if var stroke = m.strokes.last {
                    if let last = stroke.points.last,
                       hypot(n.x - CGFloat(last.x), n.y - CGFloat(last.y)) < 0.004 { return }
                    stroke.points.append(BrushPoint(x: Double(n.x), y: Double(n.y)))
                    m.strokes[m.strokes.count - 1] = stroke
                }
            case "p0": m.x0 = Double(min(max(n.x, 0), 1)); m.y0 = Double(min(max(n.y, 0), 1))
            case "p1": m.x1 = Double(min(max(n.x, 0), 1)); m.y1 = Double(min(max(n.y, 0), 1))
            case "move":
                m.x0 += Double(dn.x); m.y0 += Double(dn.y)
                m.x1 += Double(dn.x); m.y1 += Double(dn.y)
            case "center":
                m.cx = Double(min(max(n.x, 0), 1)); m.cy = Double(min(max(n.y, 0), 1))
            case "rx": m.rx = Double(min(max(abs(n.x - CGFloat(m.cx)), 0.03), 0.9))
            case "ry": m.ry = Double(min(max(abs(n.y - CGFloat(m.cy)), 0.03), 0.9))
            default: break
            }
            workingMask = m
            coordinator?.parent.onMaskChange(m, false)
        }
        if var crop = workingCrop {
            switch dragTarget {
            case "move":
                crop.x = min(max(crop.x + Double(dn.x), 0), 1 - crop.w)
                crop.y = min(max(crop.y + Double(dn.y), 0), 1 - crop.h)
            case "tl":
                let nx = min(max(Double(n.x), 0), crop.x + crop.w - 0.05)
                let ny = min(max(Double(n.y), 0), crop.y + crop.h - 0.05)
                crop.w += crop.x - nx; crop.h += crop.y - ny; crop.x = nx; crop.y = ny
            case "tr":
                let ny = min(max(Double(n.y), 0), crop.y + crop.h - 0.05)
                crop.w = min(max(Double(n.x) - crop.x, 0.05), 1 - crop.x)
                crop.h += crop.y - ny; crop.y = ny
            case "bl":
                let nx = min(max(Double(n.x), 0), crop.x + crop.w - 0.05)
                crop.w += crop.x - nx; crop.x = nx
                crop.h = min(max(Double(n.y) - crop.y, 0.05), 1 - crop.y)
            case "br":
                crop.w = min(max(Double(n.x) - crop.x, 0.05), 1 - crop.x)
                crop.h = min(max(Double(n.y) - crop.y, 0.05), 1 - crop.y)
            default: break
            }
            workingCrop = crop
            coordinator?.parent.onCropChange(crop, false)
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { finishTouch() }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { finishTouch() }

    private func finishTouch() {
        if let m = workingMask { coordinator?.parent.onMaskChange(m, true) }
        if let crop = workingCrop { coordinator?.parent.onCropChange(crop, true) }
        workingMask = nil
        workingCrop = nil
        dragTarget = ""
    }
}
