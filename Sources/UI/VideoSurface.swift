import SwiftUI
import AVFoundation
import UIKit

/// 画面容器：AVSampleBufferDisplayLayer 铺满，触摸按「letterbox 后的真实画面区域」归一化。
/// 逻辑与 PC 承象 Stage._norm 完全一致，黑边上的点击不送给手机。
struct VideoSurface: UIViewRepresentable {
    let layer: AVSampleBufferDisplayLayer
    let videoSize: CGSize
    let onTouch: (UInt8, Float, Float) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onTouch: onTouch) }

    func makeUIView(context: Context) -> SurfaceView {
        let view = SurfaceView()
        view.backgroundColor = .black
        view.videoLayer = layer
        view.layer.insertSublayer(layer, at: 0)
        view.onTouch = { phase, x, y in context.coordinator.onTouch(phase, x, y) }
        return view
    }

    func updateUIView(_ view: SurfaceView, context: Context) {
        context.coordinator.onTouch = onTouch
        view.onTouch = { phase, x, y in context.coordinator.onTouch(phase, x, y) }
        view.videoSize = videoSize
        view.setNeedsLayout()
    }

    final class Coordinator {
        var onTouch: (UInt8, Float, Float) -> Void
        init(onTouch: @escaping (UInt8, Float, Float) -> Void) { self.onTouch = onTouch }
    }
}

final class SurfaceView: UIView {
    var videoLayer: AVSampleBufferDisplayLayer?
    var videoSize: CGSize = .zero {
        didSet { setNeedsLayout() }
    }
    var onTouch: ((UInt8, Float, Float) -> Void)?

    private var contentRect = CGRect.zero

    override func layoutSubviews() {
        super.layoutSubviews()
        videoLayer?.frame = bounds
        contentRect = Self.aspectFit(bounds, videoSize)
    }

    /// 与 Qt 端 Stage._fit + _norm 同一套算法：等比缩放、居中、黑边不参与归一化。
    static func aspectFit(_ bounds: CGRect, _ video: CGSize) -> CGRect {
        guard video.width > 0, video.height > 0,
              bounds.width > 0, bounds.height > 0 else { return .zero }
        let scale = min(bounds.width / video.width, bounds.height / video.height)
        let w = video.width * scale
        let h = video.height * scale
        return CGRect(
            x: bounds.midX - w / 2,
            y: bounds.midY - h / 2,
            width: w,
            height: h
        )
    }

    private func normalized(_ point: CGPoint) -> (Float, Float)? {
        guard contentRect.width > 0, contentRect.height > 0,
              contentRect.contains(point) else { return nil }
        let u = (point.x - contentRect.minX) / contentRect.width
        let v = (point.y - contentRect.minY) / contentRect.height
        return (Float(u), Float(v))
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let p = touches.first?.location(in: self), let uv = normalized(p) else { return }
        onTouch?(Moon.touchDown, uv.0, uv.1)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let p = touches.first?.location(in: self), let uv = normalized(p) else { return }
        onTouch?(Moon.touchMove, uv.0, uv.1)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let p = touches.first?.location(in: self) else { return }
        if let uv = normalized(p) {
            onTouch?(Moon.touchUp, uv.0, uv.1)
        } else if let p0 = touches.first?.previousLocation(in: self), let uv = normalized(p0) {
            // 手指滑出画面才松开：把 UP 补在最后一个画面内的位置。
            onTouch?(Moon.touchUp, uv.0, uv.1)
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let p = touches.first?.previousLocation(in: self), let uv = normalized(p) else { return }
        onTouch?(Moon.touchUp, uv.0, uv.1)
    }
}
