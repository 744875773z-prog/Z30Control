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
        imageView.contentMode = .scaleToFill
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
        scroll.panGestureRecognizer.isEnabled = !editing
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
        c.handleOverlayTransition(editing: editing)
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
        private var fittedForSize: CGSize = .zero
        private var imageSize: CGSize = .zero
        private var lastFitScale: CGFloat = 0
        private var wasEditing = false
        /// v1.0.59：fit 锁定。处于适应状态时，图片切换（裁后图<->全图）、
        /// 照片区尺寸变化（流式布局面板开合）都强制按新 bounds+新图重算 fit，
        /// 不再靠旧 lastFitScale 猜 wasFit（猜错就放大到局部回不去）。
        /// 用户双指放大后解锁；进裁剪/局部、点适应按钮重新锁定。
        private var fitLocked = true
        private var savedZoomRatio: CGFloat = 1
        private var savedCenterNorm = CGPoint(x: 0.5, y: 0.5)
        var lastResetZoomToken = 0

        init(_ parent: GradePhotoCanvas) { self.parent = parent }

        func setImage(_ image: UIImage, resetZoom: Bool) {
            guard let scroll = scroll, let content = content else { return }
            let oldSize = imageSize
            let oldZoom = scroll.zoomScale
            let oldOffset = scroll.contentOffset
            imageView.image = image
            imageSize = image.size
            content.frame = CGRect(origin: .zero, size: image.size)
            imageView.frame = content.bounds
            overlay.frame = content.bounds
            scroll.contentSize = image.size
            updateZoomLimits()
            // v1.0.56 修裁剪变大：旧图处于适应状态时，新图（裁后图<->全图、
            // 高清重渲染）必须重新适应，不能按旧显示尺寸等比换算成放大。
            let wasFit = fitLocked
            if resetZoom { fitLocked = true }
            if resetZoom || oldSize == .zero || scroll.bounds == .zero || wasFit || wasEditing {
                fitLocked = true
                fittedForSize = .zero
                layoutIfNeeded(forceFit: true)
            } else if oldSize != image.size, oldSize.width > 0 {
                // 高清重渲染/裁剪后尺寸变了：等比换算缩放与偏移，画面位置不跳
                let ratio = oldSize.width / image.size.width
                let newZoom = min(max(oldZoom * ratio, scroll.minimumZoomScale), scroll.maximumZoomScale)
                scroll.zoomScale = newZoom
                scroll.contentOffset = CGPoint(x: oldOffset.x * (newZoom / max(oldZoom, 0.0001)),
                                               y: oldOffset.y * (newZoom / max(oldZoom, 0.0001)))
                centerContent()
            }
            overlay.setNeedsDisplay()
        }

        private func updateZoomLimits() {
            guard let scroll = scroll, imageSize.width > 0, scroll.bounds.width > 0 else { return }
            let fit = min(scroll.bounds.width / imageSize.width,
                          scroll.bounds.height / imageSize.height)
            scroll.minimumZoomScale = fit
            lastFitScale = fit
            // 100% = 1 图像像素对 1 屏幕像素；上限再放宽一倍看细节
            scroll.maximumZoomScale = max(fit * 10, 2.0 / UIScreen.main.scale)
        }

        func layoutIfNeeded(forceFit: Bool = false) {
            guard let scroll = scroll, imageSize.width > 0, scroll.bounds.width > 0 else { return }
            // 先用旧适应比例判断是否处于适应状态，再更新 limits；
            // 否则面板开合改变 bounds 后误判为已放大，图片溢出回不来。
            updateZoomLimits()
            if forceFit { fitLocked = true }
            if fitLocked {
                // 锁定期间每次布局都按当前 bounds 重算 fit（下限即 fit，
                // 双指缩到最小正好全图可见），偏移归中。
                fittedForSize = scroll.bounds.size
                if abs(scroll.zoomScale - scroll.minimumZoomScale) > scroll.minimumZoomScale * 0.001 {
                    scroll.zoomScale = scroll.minimumZoomScale
                }
                centerContent()
                scroll.contentOffset = CGPoint(x: -scroll.contentInset.left,
                                               y: -scroll.contentInset.top)
            } else if fittedForSize != scroll.bounds.size {
                fittedForSize = scroll.bounds.size
                centerContent()
            }
        }

        private func centerContent() {
            guard let scroll = scroll else { return }
            let w = imageSize.width * scroll.zoomScale
            let h = imageSize.height * scroll.zoomScale
            let insetX = max(0, (scroll.bounds.width - w) / 2)
            let insetY = max(0, (scroll.bounds.height - h) / 2)
            scroll.contentInset = UIEdgeInsets(top: insetY, left: insetX, bottom: insetY, right: insetX)
        }

        func fitToScreen(animated: Bool) {
            guard let scroll = scroll, imageSize.width > 0, scroll.bounds.width > 0 else { return }
            fitLocked = true
            updateZoomLimits()
            fittedForSize = scroll.bounds.size
            if animated {
                scroll.setZoomScale(scroll.minimumZoomScale, animated: true)
            } else {
                scroll.zoomScale = scroll.minimumZoomScale
            }
            centerContent()
            scroll.contentOffset = CGPoint(x: -scroll.contentInset.left, y: -scroll.contentInset.top)
            notifyZoomRatio(1)
        }

        /// 进裁剪/局部：保存当前缩放并适应全屏看全图；离开：恢复之前缩放或适应。
        func handleOverlayTransition(editing: Bool) {
            guard editing != wasEditing else { return }
            if editing {
                if let scroll = scroll, scroll.minimumZoomScale > 0, imageSize.width > 0 {
                    savedZoomRatio = scroll.zoomScale / scroll.minimumZoomScale
                    let cx = (scroll.contentOffset.x + scroll.bounds.width / 2) / max(scroll.zoomScale, 0.0001)
                    let cy = (scroll.contentOffset.y + scroll.bounds.height / 2) / max(scroll.zoomScale, 0.0001)
                    savedCenterNorm = CGPoint(x: cx / imageSize.width, y: cy / imageSize.height)
                }
                wasEditing = true
                fitToScreen(animated: false)
            } else {
                wasEditing = false
                guard let scroll = scroll, imageSize.width > 0, scroll.bounds.width > 0,
                      savedZoomRatio > 1.05 else {
                    fitToScreen(animated: false)
                    return
                }
                fitLocked = false
                updateZoomLimits()
                let target = min(max(scroll.minimumZoomScale * savedZoomRatio,
                                     scroll.minimumZoomScale), scroll.maximumZoomScale)
                scroll.zoomScale = target
                centerContent()
                let cx = savedCenterNorm.x * imageSize.width * target
                let cy = savedCenterNorm.y * imageSize.height * target
                scroll.contentOffset = CGPoint(x: cx - scroll.bounds.width / 2,
                                               y: cy - scroll.bounds.height / 2)
                notifyZoomRatio(Double(savedZoomRatio))
            }
        }

        /// 回调异步派发：updateUIView/layout 期间同步改 SwiftUI @State
        /// 会触发重入更新（进裁剪灰屏的嫌疑之一）。
        func notifyZoomRatio(_ ratio: Double) {
            let cb = parent.onZoomRatio
            DispatchQueue.main.async { cb(ratio) }
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { content }

        func scrollViewDidZoom(_ scrollView: UIScrollView) { centerContent() }

        func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
            let ratio = Double(scale / max(scrollView.minimumZoomScale, 0.0001))
            fitLocked = ratio <= 1.02
            if fitLocked { layoutIfNeeded(forceFit: true) }
            parent.onZoomRatio(ratio)
        }

        @objc func singleTapped(_ gesture: UITapGestureRecognizer) {
            if case .none = parent.overlayMode { parent.onTapChrome() }
        }

        @objc func doubleTapped(_ gesture: UITapGestureRecognizer) {
            guard let scroll = scroll, imageSize.width > 0 else { return }
            if scroll.zoomScale > scroll.minimumZoomScale * 1.1 {
                fitLocked = true
                scroll.setZoomScale(scroll.minimumZoomScale, animated: true)
                parent.onZoomRatio(1)
            } else {
                fitLocked = false
                let target = min(scroll.maximumZoomScale,
                                 max(1.0 / UIScreen.main.scale, scroll.minimumZoomScale * 3))
                let point = gesture.location(in: content)
                let w = scroll.bounds.width / target
                let h = scroll.bounds.height / target
                scroll.zoom(to: CGRect(x: point.x - w / 2, y: point.y - h / 2, width: w, height: h),
                            animated: true)
                parent.onZoomRatio(Double(target / max(scroll.minimumZoomScale, 0.0001)))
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
