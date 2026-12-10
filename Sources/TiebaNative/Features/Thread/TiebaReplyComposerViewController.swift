// 回复输入框（fork 新增，移植自 Android TiebaLite 的 ReplyPage，先支持纯文字）。
//
// 底部 sheet：标题行（回复对象 + 发送）+ 多行输入。发送走 TiebaReplyAPI.addPost，
// 成功后收起 sheet 并回调宿主刷新；失败留在 sheet 里、保留已输入的文字。
// 楼中楼里回复某条子回复时，正文按官方格式加前缀「回复 #(reply, portrait, 名字) :」
// （与 Android ReplyPage 相同）。
import UIKit

final class TiebaReplyComposerViewController: UIViewController, UITextViewDelegate {
  struct Target: Sendable {
    var forumId: String
    var forumName: String
    var threadId: String
    /// 回复的楼层 pid（空 = 回复主题帖）。
    var postId: String?
    /// 回复的楼中楼子回复 pid。
    var subPostId: String?
    var replyUserId: String?
    var replyUserName: String?
    var replyUserPortrait: String?
    /// sheet 顶部显示的回复对象（如「回复楼主」「回复 3楼 张三」）。
    var title: String
  }

  private let target: Target
  private let onSuccess: (TiebaReplyResult) -> Void
  private let titleLabel = UILabel()
  private let cancelButton = UIButton(type: .system)
  private let sendButton = UIButton(type: .system)
  private let spinner = UIActivityIndicatorView(style: .medium)
  private let textView = UITextView()
  private let placeholderLabel = UILabel()
  private var isSending = false

  /// 同一回复对象的未发送草稿（关掉 sheet 再打开不丢字）。
  private static var drafts: [String: String] = [:]
  private var draftKey: String {
    "\(target.threadId)_\(target.postId ?? "")_\(target.subPostId ?? "")"
  }

  init(target: Target, onSuccess: @escaping (TiebaReplyResult) -> Void) {
    self.target = target
    self.onSuccess = onSuccess
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  static func present(
    target: Target,
    from presenter: UIViewController,
    onSuccess: @escaping (TiebaReplyResult) -> Void
  ) {
    let composer = TiebaReplyComposerViewController(target: target, onSuccess: onSuccess)
    composer.modalPresentationStyle = .pageSheet
    if let sheet = composer.sheetPresentationController {
      sheet.detents = [.medium(), .large()]
      sheet.prefersGrabberVisible = true
      sheet.prefersScrollingExpandsWhenScrolledToEdge = false
    }
    presenter.present(composer, animated: true)
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .systemBackground

    cancelButton.setTitle("取消", for: .normal)
    cancelButton.addTarget(self, action: #selector(handleCancel), for: .touchUpInside)

    titleLabel.text = target.title
    titleLabel.font = .preferredFont(forTextStyle: .headline)
    titleLabel.textAlignment = .center
    titleLabel.lineBreakMode = .byTruncatingTail

    sendButton.setTitle("发送", for: .normal)
    sendButton.titleLabel?.font = .preferredFont(forTextStyle: .headline)
    sendButton.addTarget(self, action: #selector(handleSend), for: .touchUpInside)
    spinner.hidesWhenStopped = true

    textView.font = .preferredFont(forTextStyle: .body)
    textView.adjustsFontForContentSizeCategory = true
    textView.backgroundColor = .secondarySystemBackground
    textView.layer.cornerRadius = 12
    textView.layer.cornerCurve = .continuous
    textView.textContainerInset = UIEdgeInsets(top: 12, left: 8, bottom: 12, right: 8)
    textView.delegate = self
    textView.text = Self.drafts[draftKey] ?? ""

    placeholderLabel.text = "说点什么…"
    placeholderLabel.font = .preferredFont(forTextStyle: .body)
    placeholderLabel.textColor = .placeholderText
    placeholderLabel.isUserInteractionEnabled = false

    for subview in [cancelButton, titleLabel, sendButton, spinner, textView, placeholderLabel] as [UIView] {
      subview.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(subview)
    }
    let guide = view.safeAreaLayoutGuide
    NSLayoutConstraint.activate([
      cancelButton.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 16),
      cancelButton.topAnchor.constraint(equalTo: guide.topAnchor, constant: 14),
      sendButton.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -16),
      sendButton.centerYAnchor.constraint(equalTo: cancelButton.centerYAnchor),
      spinner.centerXAnchor.constraint(equalTo: sendButton.centerXAnchor),
      spinner.centerYAnchor.constraint(equalTo: sendButton.centerYAnchor),
      titleLabel.centerXAnchor.constraint(equalTo: guide.centerXAnchor),
      titleLabel.centerYAnchor.constraint(equalTo: cancelButton.centerYAnchor),
      titleLabel.leadingAnchor.constraint(greaterThanOrEqualTo: cancelButton.trailingAnchor, constant: 8),
      titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: sendButton.leadingAnchor, constant: -8),
      textView.topAnchor.constraint(equalTo: cancelButton.bottomAnchor, constant: 12),
      textView.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 16),
      textView.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -16),
      textView.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor, constant: -12),
      placeholderLabel.leadingAnchor.constraint(equalTo: textView.leadingAnchor, constant: 13),
      placeholderLabel.topAnchor.constraint(equalTo: textView.topAnchor, constant: 12),
    ])
    updateState()
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    textView.becomeFirstResponder()
  }

  override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    Self.drafts[draftKey] = textView.text
  }

  func textViewDidChange(_ textView: UITextView) {
    updateState()
  }

  private var trimmedText: String {
    textView.text.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private func updateState() {
    placeholderLabel.isHidden = textView.text.isEmpty == false
    sendButton.isEnabled = trimmedText.isEmpty == false && isSending == false
    sendButton.alpha = isSending ? 0 : 1
    textView.isEditable = isSending == false
    cancelButton.isEnabled = isSending == false
    isModalInPresentation = isSending || trimmedText.isEmpty == false
  }

  @objc private func handleCancel() {
    dismiss(animated: true)
  }

  @objc private func handleSend() {
    let text = trimmedText
    guard text.isEmpty == false, isSending == false else { return }
    isSending = true
    spinner.startAnimating()
    updateState()
    TiebaSceneHaptics.fire("press")

    var content = text
    if let subId = target.subPostId, subId.isEmpty == false,
       let name = target.replyUserName, name.isEmpty == false {
      content = "回复 #(reply, \(target.replyUserPortrait ?? ""), \(name)) :\(text)"
    }
    let account = TiebaSession.currentAccount()
    let nameShow = (account?.nameShow.isEmpty ?? true) ? (account?.name ?? "") : (account?.nameShow ?? "")
    let target = self.target
    let key = draftKey
    Task { @MainActor in
      do {
        let result = try await TiebaReplyAPI.addPost(
          content: content,
          forumId: target.forumId,
          forumName: target.forumName,
          threadId: target.threadId,
          nameShow: nameShow,
          postId: target.postId,
          subPostId: target.subPostId,
          replyUserId: target.replyUserId
        )
        Self.drafts[key] = nil
        self.textView.text = ""
        self.isSending = false
        self.spinner.stopAnimating()
        TiebaSceneHaptics.fire("action-success")
        self.dismiss(animated: true)
        self.onSuccess(result)
      } catch {
        self.isSending = false
        self.spinner.stopAnimating()
        self.updateState()
        TiebaSceneHaptics.fire("action-fail")
        let detail = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        let alert = UIAlertController(
          title: "发送失败",
          message: detail.isEmpty ? "请稍后重试" : detail,
          preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "好", style: .default))
        self.present(alert, animated: true)
      }
    }
  }
}
