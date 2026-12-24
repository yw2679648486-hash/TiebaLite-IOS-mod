import UIKit

/// 旁观手指的竖直滑动方向：不拦截、不取消任何触摸，与列表自己的滚动手势同时识别。
/// 只在方向翻转时回调一次（true = 手指往下滑）。
@MainActor
final class TiebaFingerDirectionObserver: NSObject, UIGestureRecognizerDelegate {
  /// 往下滑要走够这段距离才算，手指轻微回抖不触发；往上滑几乎立即生效，
  /// 好让系统在同一次滑动里就能收起底栏。
  private static let downThreshold: CGFloat = 20
  private static let upThreshold: CGFloat = 4

  private let onChange: (Bool) -> Void
  private let pan = UIPanGestureRecognizer()
  private var movingDown = false
  /// 当前方向上走得最远的位置，反向位移从它算起。
  private var extremeY: CGFloat = 0

  init(onChange: @escaping (Bool) -> Void) {
    self.onChange = onChange
    super.init()
    pan.cancelsTouchesInView = false
    pan.delaysTouchesEnded = false
    pan.delegate = self
    pan.addTarget(self, action: #selector(handlePan))
  }

  func attach(to view: UIView) {
    view.addGestureRecognizer(pan)
  }

  @objc private func handlePan() {
    let y = pan.translation(in: pan.view).y
    switch pan.state {
    case .began:
      extremeY = y
      let velocity = pan.velocity(in: pan.view)
      if velocity.y < 0, abs(velocity.y) > abs(velocity.x) { update(false) }
    case .changed:
      let velocity = pan.velocity(in: pan.view)
      guard abs(velocity.y) > abs(velocity.x) else { return }
      if movingDown {
        extremeY = max(extremeY, y)
        if extremeY - y > Self.upThreshold { turn(at: y, down: false) }
      } else {
        extremeY = min(extremeY, y)
        if y - extremeY > Self.downThreshold { turn(at: y, down: true) }
      }
    default:
      break
    }
  }

  private func turn(at y: CGFloat, down: Bool) {
    extremeY = y
    update(down)
  }

  private func update(_ down: Bool) {
    guard down != movingDown else { return }
    movingDown = down
    onChange(down)
  }

  func gestureRecognizer(
    _ gestureRecognizer: UIGestureRecognizer,
    shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
  ) -> Bool { true }
}
