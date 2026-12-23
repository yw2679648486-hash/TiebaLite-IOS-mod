// 回帖弹窗（fork 新增）：发送受阻时的统一卡片，说明原因并给出下一步。
// 安全验证时把验证区域嵌进卡片，其余情况只有原生文字和按钮，不露出网页。
import UIKit

final class TiebaReplyDialogViewController: UIViewController {
  struct Action {
    enum Style { case primary, normal, cancel }
    let title: String
    var style: Style = .normal
    /// 弹窗收起后执行。
    var run: @MainActor () -> Void = {}
  }

  private let symbol: String
  private let heading: String
  private let message: String
  private let content: UIView?
  private let actions: [Action]

  init(symbol: String, title: String, message: String, content: UIView? = nil, actions: [Action]) {
    self.symbol = symbol
    self.heading = title
    self.message = message
    self.content = content
    self.actions = actions
    super.init(nibName: nil, bundle: nil)
    modalPresentationStyle = .overFullScreen
    modalTransitionStyle = .crossDissolve
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = UIColor.black.withAlphaComponent(0.4)
    view.accessibilityViewIsModal = true
    let tint = TiebaChromeTheme.current.tint

    let card = UIView()
    card.backgroundColor = .secondarySystemGroupedBackground
    card.layer.cornerRadius = 24
    card.layer.cornerCurve = .continuous
    card.clipsToBounds = true

    let icon = UIImageView(image: UIImage(
      systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 30, weight: .semibold)))
    icon.tintColor = tint
    icon.contentMode = .scaleAspectFit

    let titleLabel = UILabel()
    titleLabel.text = heading
    titleLabel.font = .preferredFont(forTextStyle: .headline)
    titleLabel.adjustsFontForContentSizeCategory = true
    titleLabel.textAlignment = .center
    titleLabel.numberOfLines = 0
    titleLabel.accessibilityTraits = .header

    let messageLabel = UILabel()
    messageLabel.text = message
    messageLabel.font = .preferredFont(forTextStyle: .subheadline)
    messageLabel.adjustsFontForContentSizeCategory = true
    messageLabel.textColor = .secondaryLabel
    messageLabel.textAlignment = .center
    messageLabel.numberOfLines = 0

    let stack = UIStackView(arrangedSubviews: [icon, titleLabel, messageLabel])
    stack.axis = .vertical
    stack.spacing = 8
    if let content {
      content.layer.cornerRadius = 12
      content.clipsToBounds = true
      stack.addArrangedSubview(content)
      let height = content.heightAnchor.constraint(equalToConstant: 380)
      height.priority = .defaultHigh
      height.isActive = true
    }
    stack.setCustomSpacing(16, after: stack.arrangedSubviews.last ?? messageLabel)
    for action in actions { stack.addArrangedSubview(makeButton(action, tint: tint)) }

    card.translatesAutoresizingMaskIntoConstraints = false
    stack.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(card)
    card.addSubview(stack)
    let guide = view.safeAreaLayoutGuide
    let width = card.widthAnchor.constraint(equalToConstant: 340)
    width.priority = .defaultHigh
    NSLayoutConstraint.activate([
      card.centerXAnchor.constraint(equalTo: guide.centerXAnchor),
      card.centerYAnchor.constraint(equalTo: guide.centerYAnchor),
      width,
      card.widthAnchor.constraint(lessThanOrEqualTo: guide.widthAnchor, constant: -32),
      card.heightAnchor.constraint(lessThanOrEqualTo: guide.heightAnchor, constant: -24),
      stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 22),
      stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 18),
      stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -18),
      stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -16),
    ])
  }

  private func makeButton(_ action: Action, tint: UIColor) -> UIButton {
    var configuration: UIButton.Configuration
    switch action.style {
    case .primary: configuration = .filled()
    case .normal: configuration = .tinted()
    case .cancel: configuration = .plain()
    }
    configuration.title = action.title
    configuration.cornerStyle = .large
    let button = UIButton(configuration: configuration, primaryAction: UIAction { [weak self] _ in
      self?.dismiss(animated: true) { action.run() }
    })
    button.tintColor = tint
    button.heightAnchor.constraint(greaterThanOrEqualToConstant: 46).isActive = true
    return button
  }
}
