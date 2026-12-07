import UIKit

/// 屏上诊断条。
///
/// 故意**不用 SwiftUI**：把数字塞进 `@Published` 会让整个 `body` 每秒重算一次，
/// 连带 `VideoSurface.updateUIView` 也被调用 —— 之前那条诊断条就是因为这个被撤掉的。
/// 这里直接挂一个 `UILabel` 到 keyWindow，不参与任何布局计算，也不吃触摸。
///
/// 它存在的意义：日志通道要等素象那边编进去才通，但用户抬头就能看见这几行数字，
/// 截图或者口述给我，一样能判断问题在哪。
final class DiagOverlay {
    static let shared = DiagOverlay()

    private weak var label: UILabel?

    func update(_ text: String) {
        DispatchQueue.main.async {
            guard let window = Self.keyWindow() else { return }
            let lb: UILabel
            if let existing = self.label, existing.superview != nil {
                lb = existing
            } else {
                lb = Self.build()
                window.addSubview(lb)
                self.label = lb
            }
            lb.text = " \(text) "
            lb.sizeToFit()
            lb.frame.size.width += 8
            lb.frame.origin = CGPoint(x: 12, y: window.safeAreaInsets.top + 8)
        }
    }

    func hide() {
        DispatchQueue.main.async {
            self.label?.removeFromSuperview()
            self.label = nil
        }
    }

    private static func build() -> UILabel {
        let lb = UILabel()
        lb.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        lb.textColor = .white
        lb.backgroundColor = UIColor.black.withAlphaComponent(0.55)
        lb.numberOfLines = 1
        lb.isUserInteractionEnabled = false
        lb.layer.cornerRadius = 4
        lb.layer.masksToBounds = true
        lb.clipsToBounds = true
        return lb
    }

    private static func keyWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        for scene in scenes {
            if let w = scene.windows.first(where: { $0.isKeyWindow }) { return w }
        }
        return scenes.first?.windows.first
    }
}
