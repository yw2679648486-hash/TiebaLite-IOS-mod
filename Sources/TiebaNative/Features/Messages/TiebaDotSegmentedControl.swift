// 带红点的系统分段控件（fork 新增）：红点画在对应标题的右上角，其余外观与交互不变。
import UIKit

final class TiebaDotSegmentedControl: UISegmentedControl {
  private static let dotSide: CGFloat = 7
  private var dots: [UIView] = []

  /// 要显示红点的分段下标。
  var dottedSegments: Set<Int> = [] {
    didSet {
      guard dottedSegments != oldValue else { return }
      let names = dottedSegments.sorted().compactMap {
        $0 < numberOfSegments ? titleForSegment(at: $0) : nil
      }
      accessibilityHint = names.isEmpty ? nil : "有未读：" + names.joined(separator: "、")
      setNeedsLayout()
    }
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    while dots.count < numberOfSegments {
      let dot = UIView()
      dot.backgroundColor = .systemRed
      dot.layer.cornerRadius = Self.dotSide / 2
      dot.isUserInteractionEnabled = false
      // 用图层顺序保持在最上面。布局里反复调整子视图顺序会让系统再次布局。
      dot.layer.zPosition = 1
      addSubview(dot)
      dots.append(dot)
    }
    guard numberOfSegments > 0, bounds.width > 0 else { return }
    let width = bounds.width / CGFloat(numberOfSegments)
    for (index, dot) in dots.enumerated() {
      dot.isHidden = index >= numberOfSegments || !dottedSegments.contains(index)
      guard !dot.isHidden else { continue }
      let state: UIControl.State = index == selectedSegmentIndex ? .selected : .normal
      let font = titleTextAttributes(for: state)?[.font] as? UIFont
        ?? .systemFont(ofSize: 13, weight: .semibold)
      let title = (titleForSegment(at: index) ?? "") as NSString
      let textWidth = title.size(withAttributes: [.font: font]).width
      // 紧跟标题右上角；标题太长时留在本段之内。
      let x = min(width / 2 + textWidth / 2 + 1, width - Self.dotSide - 2)
      dot.frame = CGRect(
        x: CGFloat(index) * width + x, y: max(bounds.midY - 13, 2),
        width: Self.dotSide, height: Self.dotSide
      )
    }
  }
}
