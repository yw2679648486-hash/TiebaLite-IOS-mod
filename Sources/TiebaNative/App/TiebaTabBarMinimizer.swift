import UIKit

/// fork：底栏的滚动收展。手指往上滑由系统收起，往下滑立刻展开，两边都用系统的变形动画。
///
/// 系统的 .onScrollDown 只有快速下甩时才展开（iOS 26.2 / 27.2 模拟器实测），慢慢往回翻不会。
/// 也没有公开的「展开」方法，只能靠切换收起方式让它展开：
/// - 切到 .never：iOS 26 有变形动画，iOS 27 直接跳到展开状态。
/// - 切到 .onScrollUp：iOS 27 有变形动画。但它的含义是「往回翻时收起」，
///   已经展开时切过去反而会收起，所以只在收着时用，动画走完马上换成 .never。
@MainActor
final class TiebaTabBarMinimizer {
  enum Policy {
    /// 交给系统（iPad 侧边栏形态）。
    case automatic
    /// 底栏常驻。
    case off
    /// 跟着手指收展。
    case followFinger
  }

  private enum Phase {
    case collapsible
    case expanding
    case expanded
  }

  /// 展开的变形动画实测约 0.85 秒走完，留一点余量。
  private static let expandDuration: TimeInterval = 1

  var policy: Policy = .automatic {
    didSet { apply() }
  }

  private weak var controller: UITabBarController?
  private var settleTask: Task<Void, Never>?
  private var phase: Phase = .collapsible {
    didSet { if oldValue != phase { apply() } }
  }
  private lazy var finger = TiebaFingerDirectionObserver { [weak self] movingDown in
    self?.fingerTurned(down: movingDown)
  }

  init(controller: UITabBarController) {
    self.controller = controller
  }

  /// 在控制器的视图加载后调用一次。
  func attach(to view: UIView) {
    finger.attach(to: view)
  }

  private func fingerTurned(down: Bool) {
    settleTask?.cancel()
    settleTask = nil
    guard down else {
      phase = .collapsible
      return
    }
    guard #available(iOS 27.0, *), policy == .followFinger, isCollapsed else {
      phase = .expanded
      return
    }
    phase = .expanding
    settleTask = Task { [weak self] in
      try? await Task.sleep(for: .seconds(Self.expandDuration))
      guard Task.isCancelled == false else { return }
      self?.phase = .expanded
    }
  }

  private func apply() {
    // 滚动收起是 iOS 26 的能力；17/18 上底栏常驻。
    guard #available(iOS 26.0, *), let controller else { return }
    let wanted: UITabBarController.MinimizeBehavior
    switch (policy, phase) {
    case (.automatic, _): wanted = .automatic
    case (.off, _), (.followFinger, .expanded): wanted = .never
    case (.followFinger, .collapsible): wanted = .onScrollDown
    case (.followFinger, .expanding): wanted = .onScrollUp
    }
    if controller.tabBarMinimizeBehavior != wanted { controller.tabBarMinimizeBehavior = wanted }
  }

  /// 底栏是否收成了左下角的小圆钮（含正在收起）。系统没有公开状态，看小圆钮在不在显示；
  /// 将来系统改了结构认不出来时返回 false，退回没有动画的展开，不影响功能。
  private var isCollapsed: Bool {
    guard let bar = controller?.tabBar else { return false }
    func hasSmallPlatter(in view: UIView, depth: Int) -> Bool {
      view.subviews.contains { child in
        guard child.isHidden == false else { return false }
        if child.bounds.width > 0, child.bounds.width < 100,
          String(describing: type(of: child)).contains("PlatterView")
        {
          return true
        }
        return depth > 1 && hasSmallPlatter(in: child, depth: depth - 1)
      }
    }
    return hasSmallPlatter(in: bar, depth: 2)
  }
}
