// 吧内发贴编辑器（fork 新增）：长按吧页右下角的悬浮按钮打开。
//
// 外观与回帖编辑器一致，多了标题和分区。写好后由后台的官方电脑版网页发出
//（TiebaWebReplySender），网页不露出来；验证、登录失效和被拒都用原生卡片说明。
// 只在用户点「发布」后提交一次。结果不明时锁定草稿，由用户核对后再决定，不自动重发。
import UIKit

final class TiebaThreadComposerViewController: UIViewController, UITextViewDelegate, UITextFieldDelegate {
  struct Target {
    let forumId: String
    let forumName: String
    /// 可选的分区名。
    let plates: [String]
    /// 默认选中的分区。
    let plate: String?
  }

  private struct Draft: Codable, Equatable {
    var title: String
    var text: String
    var images: [String]
    var plate: String?
    /// 已点过发布但结果不明。
    var uncertain: Bool
  }

  // 字数限制与网页一致。
  private static let titleRange = 5...31
  private static let maxText = 2000
  private static let maxImages = 9

  private let target: Target
  private let onSuccess: () -> Void
  private let author = TiebaBackgroundSnapshot.shared.uid

  private let cancelButton = UIButton(type: .system)
  private let titleLabel = UILabel()
  private let sendButton = UIButton(type: .system)
  private let spinner = UIActivityIndicatorView(style: .medium)
  private let titleField = UITextField()
  private let countLabel = UILabel()
  private let textView = UITextView()
  private let placeholderLabel = UILabel()
  private let imageStrip = UIScrollView()
  private let imageStack = UIStackView()
  private let toolbar = UIStackView()
  private let emoticonButton = UIButton(type: .system)
  private let imageButton = UIButton(type: .system)
  private let plateButton = UIButton(type: .system)
  private let statusLabel = UILabel()
  private lazy var emoticonPanel: TiebaEmoticonPanel = {
    let panel = TiebaEmoticonPanel(frame: CGRect(x: 0, y: 0, width: view.bounds.width, height: 280))
    panel.onSelect = { [weak self] token in self?.insertEmoticon(token) }
    panel.onDelete = { [weak self] in self?.textView.deleteBackward() }
    return panel
  }()

  private var images: [URL] = []
  private var plate: String?
  private var uncertain = false
  private var savedDraft: Draft?
  private var autosave: Task<Void, Never>?
  private var picking = false
  private var isSending = false
  private var completed = false
  /// 还没点「发布」，此时可以安全停止。
  private var canStop = false
  private var showingEmoticons = false
  private var imageStripHeight: NSLayoutConstraint?
  private var textHeight: CGFloat = 0

  private var webSender: TiebaWebReplySender?
  private var webHost: UIView?
  private var sendTask: Task<Void, Never>?
  private weak var verification: TiebaReplyDialogViewController?

  init(target: Target, onSuccess: @escaping () -> Void) {
    self.target = target
    self.onSuccess = onSuccess
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  /// 吧页板块对应的发贴分区，不能发贴的板块返回 nil。规则与网页发贴窗口一致。
  static func plate(of board: TiebaForumBoard) -> String? {
    guard case .generalTab(_, let type, true, let name, _) = board.endpoint,
          type != 100, type != 102, name != "会员专区" else { return nil }
    return name
  }

  static func present(target: Target, from presenter: UIViewController, onSuccess: @escaping () -> Void) {
    guard presenter.presentedViewController == nil else { return }
    let composer = TiebaThreadComposerViewController(target: target, onSuccess: onSuccess)
    composer.modalPresentationStyle = .pageSheet
    if let sheet = composer.sheetPresentationController {
      // 与回帖编辑器相同：按内容算高度，系统另外加上键盘。
      sheet.detents = [
        .custom(identifier: .init("post")) { [weak composer] context in
          min(composer?.compactHeight ?? 300, context.maximumDetentValue)
        },
      ]
      sheet.prefersScrollingExpandsWhenScrolledToEdge = false
    }
    presenter.present(composer, animated: true)
  }

  // MARK: - 界面

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .systemBackground

    cancelButton.setTitle("取消", for: .normal)
    cancelButton.addTarget(self, action: #selector(handleCancel), for: .touchUpInside)
    titleLabel.text = "发布到 \(target.forumName)吧"
    titleLabel.font = .preferredFont(forTextStyle: .headline)
    titleLabel.textAlignment = .center
    titleLabel.lineBreakMode = .byTruncatingTail
    sendButton.setTitle("发布", for: .normal)
    sendButton.titleLabel?.font = .preferredFont(forTextStyle: .headline)
    sendButton.addTarget(self, action: #selector(handleSend), for: .touchUpInside)
    spinner.hidesWhenStopped = true

    titleField.placeholder = "标题（\(Self.titleRange.lowerBound)-\(Self.titleRange.upperBound) 字）"
    titleField.font = .preferredFont(forTextStyle: .headline)
    titleField.adjustsFontForContentSizeCategory = true
    titleField.backgroundColor = .secondarySystemBackground
    titleField.layer.cornerRadius = 12
    titleField.layer.cornerCurve = .continuous
    titleField.returnKeyType = .next
    titleField.leftView = UIView(frame: CGRect(x: 0, y: 0, width: 13, height: 1))
    titleField.leftViewMode = .always
    countLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
    countLabel.textAlignment = .center
    countLabel.frame = CGRect(x: 0, y: 0, width: 54, height: 20)
    titleField.rightView = countLabel
    titleField.rightViewMode = .always
    titleField.delegate = self
    titleField.addTarget(self, action: #selector(titleChanged), for: .editingChanged)

    textView.font = .preferredFont(forTextStyle: .body)
    textView.adjustsFontForContentSizeCategory = true
    textView.backgroundColor = .secondarySystemBackground
    textView.layer.cornerRadius = 12
    textView.layer.cornerCurve = .continuous
    textView.textContainerInset = UIEdgeInsets(top: 12, left: 8, bottom: 12, right: 8)
    textView.accessibilityLabel = "正文"
    textView.delegate = self
    placeholderLabel.text = "正文"
    placeholderLabel.font = .preferredFont(forTextStyle: .body)
    placeholderLabel.adjustsFontForContentSizeCategory = true
    placeholderLabel.textColor = .placeholderText
    placeholderLabel.isAccessibilityElement = false

    imageStrip.showsHorizontalScrollIndicator = false
    imageStack.axis = .horizontal
    imageStack.spacing = 8
    imageStack.translatesAutoresizingMaskIntoConstraints = false
    imageStrip.addSubview(imageStack)

    restoreDraft()
    configureToolbar()

    let subviews: [UIView] = [
      cancelButton, titleLabel, sendButton, spinner, titleField, textView, placeholderLabel, imageStrip, toolbar,
    ]
    for subview in subviews {
      subview.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(subview)
    }
    let guide = view.safeAreaLayoutGuide
    let stripHeight = imageStrip.heightAnchor.constraint(equalToConstant: 0)
    imageStripHeight = stripHeight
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
      titleField.topAnchor.constraint(equalTo: cancelButton.bottomAnchor, constant: 12),
      titleField.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 16),
      titleField.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -16),
      titleField.heightAnchor.constraint(equalToConstant: Self.titleHeight),
      textView.topAnchor.constraint(equalTo: titleField.bottomAnchor, constant: 8),
      textView.leadingAnchor.constraint(equalTo: titleField.leadingAnchor),
      textView.trailingAnchor.constraint(equalTo: titleField.trailingAnchor),
      textView.bottomAnchor.constraint(equalTo: imageStrip.topAnchor, constant: -8),
      placeholderLabel.leadingAnchor.constraint(equalTo: textView.leadingAnchor, constant: 13),
      placeholderLabel.topAnchor.constraint(equalTo: textView.topAnchor, constant: 12),
      imageStrip.leadingAnchor.constraint(equalTo: titleField.leadingAnchor),
      imageStrip.trailingAnchor.constraint(equalTo: titleField.trailingAnchor),
      imageStrip.bottomAnchor.constraint(equalTo: toolbar.topAnchor, constant: -4),
      stripHeight,
      imageStack.topAnchor.constraint(equalTo: imageStrip.contentLayoutGuide.topAnchor),
      imageStack.leadingAnchor.constraint(equalTo: imageStrip.contentLayoutGuide.leadingAnchor),
      imageStack.trailingAnchor.constraint(equalTo: imageStrip.contentLayoutGuide.trailingAnchor),
      imageStack.bottomAnchor.constraint(equalTo: imageStrip.contentLayoutGuide.bottomAnchor),
      imageStack.heightAnchor.constraint(equalTo: imageStrip.frameLayoutGuide.heightAnchor),
      toolbar.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 12),
      toolbar.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -16),
      toolbar.heightAnchor.constraint(equalToConstant: 40),
      toolbar.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor, constant: -4),
    ])
    reloadImageStrip()
    updateState()
    NotificationCenter.default.addObserver(
      self, selector: #selector(saveDraft), name: UIApplication.willResignActiveNotification, object: nil)
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    guard presentedViewController == nil, !isSending else { return }
    updateTextHeight()
    if !uncertain { (postTitle.isEmpty ? titleField : textView).becomeFirstResponder() }
  }

  override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    saveDraft()
  }

  private static var titleHeight: CGFloat { UIFontMetrics(forTextStyle: .headline).scaledValue(for: 46) }
  private var minTextHeight: CGFloat { UIFontMetrics(forTextStyle: .body).scaledValue(for: 92) }

  /// 弹窗高度 = 标题栏、工具栏和间距 + 标题 + 正文 + 图片条。
  private var compactHeight: CGFloat {
    128 + Self.titleHeight + max(textHeight, minTextHeight) + (images.isEmpty ? 0 : 72)
  }

  private func updateTextHeight() {
    guard textView.bounds.width > 0 else { return }
    let fit = textView.sizeThatFits(
      CGSize(width: textView.bounds.width, height: .greatestFiniteMagnitude)).height
    let height = min(max(fit, minTextHeight), minTextHeight * 2)
    guard abs(height - max(textHeight, minTextHeight)) > 1 else { return }
    textHeight = height
    resizeSheet()
  }

  private func resizeSheet() {
    guard let sheet = sheetPresentationController else { return }
    sheet.animateChanges { sheet.invalidateDetents() }
  }

  private func configureToolbar() {
    toolbar.axis = .horizontal
    toolbar.alignment = .center
    toolbar.spacing = 4
    emoticonButton.setImage(UIImage(systemName: "face.smiling"), for: .normal)
    emoticonButton.accessibilityLabel = "表情"
    emoticonButton.addTarget(self, action: #selector(toggleEmoticons), for: .touchUpInside)
    imageButton.setImage(UIImage(systemName: "photo"), for: .normal)
    imageButton.accessibilityLabel = "图片"
    imageButton.addTarget(self, action: #selector(addImages), for: .touchUpInside)
    for button in [emoticonButton, imageButton] {
      button.widthAnchor.constraint(equalToConstant: 40).isActive = true
      button.heightAnchor.constraint(equalToConstant: 40).isActive = true
      toolbar.addArrangedSubview(button)
    }
    plateButton.titleLabel?.font = .preferredFont(forTextStyle: .subheadline)
    plateButton.showsMenuAsPrimaryAction = true
    plateButton.setContentCompressionResistancePriority(.required, for: .horizontal)
    plateButton.isHidden = target.plates.isEmpty
    toolbar.addArrangedSubview(plateButton)
    statusLabel.font = .preferredFont(forTextStyle: .footnote)
    statusLabel.textColor = .secondaryLabel
    statusLabel.textAlignment = .right
    toolbar.addArrangedSubview(statusLabel)
    reloadPlateMenu()
  }

  private func reloadPlateMenu() {
    plateButton.setTitle(plate.map { "分区：\($0)" } ?? "选择分区", for: .normal)
    let choices: [String?] = [nil] + target.plates.map { $0 }
    plateButton.menu = UIMenu(title: "版块分区", children: choices.map { name in
      UIAction(title: name ?? "不选分区", state: name == plate ? .on : .off) { [weak self] _ in
        self?.plate = name
        self?.reloadPlateMenu()
        self?.saveDraft()
      }
    })
  }

  private var postTitle: String {
    (titleField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
  }
  private var postText: String { textView.text.trimmingCharacters(in: .whitespacesAndNewlines) }
  private var hasContent: Bool { !postTitle.isEmpty || !postText.isEmpty || !images.isEmpty }

  private func updateState() {
    let editable = !isSending && !uncertain
    let count = postTitle.utf16.count
    placeholderLabel.isHidden = !textView.text.isEmpty
    countLabel.text = "\(count)/\(Self.titleRange.upperBound)"
    countLabel.textColor = count > Self.titleRange.upperBound ? .systemRed : .tertiaryLabel
    titleField.isEnabled = editable
    textView.isEditable = editable
    sendButton.setTitle(uncertain ? "查看状态" : "发布", for: .normal)
    sendButton.isEnabled = !picking && !isSending && (uncertain || !postTitle.isEmpty)
    sendButton.alpha = isSending ? 0 : 1
    cancelButton.setTitle(canStop ? "停止" : "取消", for: .normal)
    cancelButton.isEnabled = !picking && (!isSending || canStop)
    imageStrip.isUserInteractionEnabled = editable
    emoticonButton.isEnabled = editable
    imageButton.isEnabled = editable && !picking && images.count < Self.maxImages
    plateButton.isEnabled = editable
    isModalInPresentation = picking || isSending || hasContent
    if !isSending {
      let over = textView.text.utf16.count - Self.maxText
      statusLabel.text = uncertain ? "待核对，未重发"
        : over > 0 ? "正文超出 \(over) 字"
        : images.isEmpty ? nil : "\(images.count)/\(Self.maxImages) 张图片"
    }
  }

  // MARK: - 输入

  @objc private func titleChanged() { contentChanged() }

  func textFieldShouldReturn(_ textField: UITextField) -> Bool {
    textView.becomeFirstResponder()
    return false
  }

  func textViewDidChange(_ textView: UITextView) {
    contentChanged()
    updateTextHeight()
  }

  private func contentChanged() {
    updateState()
    autosave?.cancel()
    autosave = Task { @MainActor [weak self] in
      do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
      self?.saveDraft()
    }
  }

  @objc private func toggleEmoticons() {
    showingEmoticons.toggle()
    textView.inputView = showingEmoticons ? emoticonPanel : nil
    emoticonButton.setImage(
      UIImage(systemName: showingEmoticons ? "keyboard" : "face.smiling"), for: .normal)
    emoticonButton.accessibilityLabel = showingEmoticons ? "键盘" : "表情"
    if textView.isFirstResponder {
      textView.reloadInputViews()
    } else {
      textView.becomeFirstResponder()
    }
  }

  private func insertEmoticon(_ token: String) {
    guard !isSending, !uncertain else { return }
    textView.insertText(token)
  }

  // MARK: - 图片

  @objc private func addImages() {
    guard !picking, !isSending, !uncertain, images.count < Self.maxImages else { return }
    picking = true
    updateState()
    TiebaPhotoPicker.presentImages(limit: Self.maxImages - images.count) { [weak self] result in
      guard let self else {
        if case .success(let urls) = result {
          for url in urls { try? FileManager.default.removeItem(at: url) }
        }
        return
      }
      self.picking = false
      switch result {
      case .success(let urls):
        self.images.append(contentsOf: urls)
        self.saveDraft()
        self.reloadImageStrip()
      case .failure(let error):
        let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        TiebaStatusPill.shared.show(message: message, style: .info)
      }
      self.updateState()
    }
  }

  private func reloadImageStrip() {
    for subview in imageStack.arrangedSubviews { subview.removeFromSuperview() }
    for url in images { imageStack.addArrangedSubview(makeThumbnail(url)) }
    imageStripHeight?.constant = images.isEmpty ? 0 : 72
    resizeSheet()
  }

  private func makeThumbnail(_ url: URL) -> UIView {
    let container = UIView()
    let imageView = UIImageView()
    imageView.contentMode = .scaleAspectFill
    imageView.clipsToBounds = true
    imageView.layer.cornerRadius = 8
    imageView.layer.cornerCurve = .continuous
    imageView.backgroundColor = .secondarySystemBackground
    TiebaReplyPreview.load(url) { [weak imageView] image in imageView?.image = image }
    let remove = UIButton(type: .system, primaryAction: UIAction { [weak self] _ in self?.removeImage(url) })
    remove.setImage(UIImage(systemName: "xmark.circle.fill"), for: .normal)
    remove.tintColor = .label
    remove.backgroundColor = .systemBackground
    remove.layer.cornerRadius = 11
    remove.accessibilityLabel = "移除图片"
    for subview in [imageView, remove] {
      subview.translatesAutoresizingMaskIntoConstraints = false
      container.addSubview(subview)
    }
    NSLayoutConstraint.activate([
      container.widthAnchor.constraint(equalToConstant: 70),
      imageView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
      imageView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
      imageView.widthAnchor.constraint(equalToConstant: 64),
      imageView.heightAnchor.constraint(equalToConstant: 64),
      remove.trailingAnchor.constraint(equalTo: container.trailingAnchor),
      remove.topAnchor.constraint(equalTo: container.topAnchor),
      remove.widthAnchor.constraint(equalToConstant: 22),
      remove.heightAnchor.constraint(equalToConstant: 22),
    ])
    return container
  }

  private func removeImage(_ url: URL) {
    guard !isSending, !uncertain, let index = images.firstIndex(of: url) else { return }
    images.remove(at: index)
    saveDraft()
    try? FileManager.default.removeItem(at: url)
    reloadImageStrip()
    updateState()
  }

  // MARK: - 草稿

  /// 每个账号在每个吧各一份，关掉再打开不丢内容。
  private var draftFile: URL {
    let forum = target.forumId.isEmpty ? target.forumName : target.forumId
    let name = Data("\(author)_post_\(forum)".utf8).base64EncodedString()
      .replacingOccurrences(of: "/", with: "_")
    return TiebaPhotoPicker.draftDirectory.appendingPathComponent(name + ".json")
  }

  private func restoreDraft() {
    guard let data = try? Data(contentsOf: draftFile),
          let draft = try? JSONDecoder().decode(Draft.self, from: data) else {
      plate = target.plate
      return
    }
    savedDraft = draft
    titleField.text = draft.title
    textView.text = draft.text
    plate = draft.plate.flatMap { target.plates.contains($0) ? $0 : nil }
    uncertain = draft.uncertain
    images = draft.images.compactMap { name in
      guard name.hasPrefix("reply_"), name.hasSuffix(".jpg"), !name.contains("/") else { return nil }
      let url = TiebaPhotoPicker.draftDirectory.appendingPathComponent(name)
      return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
    if images.count != draft.images.count {
      TiebaStatusPill.shared.show(message: "部分草稿图片已丢失，请检查后再发布", style: .info)
    }
  }

  @objc private func saveDraft() {
    autosave?.cancel()
    guard !completed, !author.isEmpty else { return }
    guard hasContent || uncertain else {
      if savedDraft != nil { try? FileManager.default.removeItem(at: draftFile) }
      savedDraft = nil
      return
    }
    let draft = Draft(
      title: titleField.text ?? "", text: textView.text, images: images.map(\.lastPathComponent),
      plate: plate, uncertain: uncertain)
    guard draft != savedDraft else { return }
    do {
      try JSONEncoder().encode(draft).write(to: draftFile, options: [.atomic, .completeFileProtection])
      savedDraft = draft
    } catch {
      TiebaStatusPill.shared.show(message: "草稿保存失败，请勿关闭编辑器", style: .error)
    }
  }

  private func finish(message: String) {
    completed = true
    autosave?.cancel()
    try? FileManager.default.removeItem(at: draftFile)
    for image in images { try? FileManager.default.removeItem(at: image) }
    TiebaSceneHaptics.fire("action-success")
    dismiss(animated: true) { [onSuccess] in
      TiebaStatusPill.shared.show(message: message, style: .success)
      onSuccess()
    }
  }

  // MARK: - 发布

  @objc private func handleCancel() {
    if canStop {
      sendTask?.cancel()
    } else {
      dismiss(animated: true)
    }
  }

  @objc private func handleSend() {
    guard !picking, !isSending else { return }
    if uncertain {
      showUncertain()
      return
    }
    let title = postTitle
    guard Self.titleRange.contains(title.utf16.count) else {
      statusLabel.text = "标题需要 \(Self.titleRange.lowerBound)-\(Self.titleRange.upperBound) 字"
      TiebaSceneHaptics.fire("action-fail")
      titleField.becomeFirstResponder()
      return
    }
    guard postText.utf16.count <= Self.maxText else {
      TiebaSceneHaptics.fire("action-fail")
      return
    }
    let identity = TiebaBackgroundSnapshot.shared.replyIdentity()
    guard !author.isEmpty, identity.uid == author, !identity.bduss.isEmpty else {
      statusLabel.text = "登录状态已变，请重新打开"
      return
    }
    TiebaSceneHaptics.fire("press")
    saveDraft()
    view.endEditing(true)
    isSending = true
    canStop = true
    spinner.startAnimating()
    updateState()

    let sender = TiebaWebReplySender()
    webSender = sender
    stage(sender.webView)
    sender.onProgress = { [weak self] text in self?.statusLabel.text = text }
    sender.onVerification = { [weak self] needed in self?.showVerification(needed) }
    sender.willPublish = { [weak self] in
      guard let self else { throw CancellationError() }
      guard identity == TiebaBackgroundSnapshot.shared.replyIdentity() else {
        throw TiebaReplyFailure.accountChanged
      }
      // 先把待确认状态写入草稿，应用在提交中被终止也不会误当作从未发布。
      self.uncertain = true
      self.saveDraft()
      guard self.savedDraft?.uncertain == true else {
        throw TiebaWebReplySender.Failure.unavailable("无法保存待确认状态。")
      }
      self.canStop = false
      self.updateState()
    }
    let post = TiebaWebReplySender.Post(
      forumId: target.forumId, forumName: target.forumName, title: title, text: postText,
      plate: plate, images: images, identity: identity)
    sendTask = Task { @MainActor [weak self] in
      do {
        _ = try await sender.send(post)
        self?.closeSender()
        self?.finish(message: "发布成功")
      } catch {
        self?.closeSender()
        self?.showFailure(error)
      }
    }
  }

  /// 网页必须留在窗口里才会运行，但不能露出来：放进 1 点大小的裁切容器并调到几乎全透明。
  private func stage(_ webView: UIView) {
    let host = webHost ?? UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
    host.clipsToBounds = true
    host.alpha = 0.01
    host.isUserInteractionEnabled = false
    host.accessibilityElementsHidden = true
    webHost = host
    view.insertSubview(host, at: 0)
    webView.autoresizingMask = []
    webView.frame = CGRect(origin: .zero, size: view.bounds.size)
    webView.accessibilityElementsHidden = true
    host.addSubview(webView)
  }

  private func closeSender() {
    webSender?.close()
    webSender = nil
    webHost?.removeFromSuperview()
    webHost = nil
    sendTask = nil
    canStop = false
  }

  /// 安全验证只能由用户完成。卡片里只放验证区域，通过后自动继续。
  private func showVerification(_ needed: Bool) {
    guard let webView = webSender?.webView else { return }
    guard needed else {
      stage(webView)
      verification?.dismiss(animated: true)
      verification = nil
      statusLabel.text = "验证结束，正在继续…"
      return
    }
    statusLabel.text = "等待安全验证…"
    let holder = UIView(frame: CGRect(x: 0, y: 0, width: 304, height: 380))
    webView.frame = holder.bounds
    webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    webView.accessibilityElementsHidden = false
    holder.addSubview(webView)
    let dialog = TiebaReplyDialogViewController(
      symbol: "checkmark.shield", title: "需要安全验证",
      message: "请按提示完成贴吧的验证，通过后会自动继续发布。", content: holder,
      actions: [.init(title: "取消发布", style: .cancel) { [weak self] in self?.sendTask?.cancel() }])
    verification = dialog
    present(dialog, animated: true)
  }

  private func showFailure(_ error: Error) {
    let failure = error as? TiebaWebReplySender.Failure
    isSending = false
    spinner.stopAnimating()
    uncertain = failure == .unknown
    saveDraft()
    updateState()
    if error is CancellationError {
      statusLabel.text = "已停止，没有发布"
      return
    }
    TiebaSceneHaptics.fire("action-fail")

    typealias Action = TiebaReplyDialogViewController.Action
    let retry = Action(title: "再试一次", style: .primary) { [weak self] in self?.handleSend() }
    let keep = Action(title: "保留草稿", style: .cancel)
    let official = Action(title: "复制内容，去官方贴吧发布") { [weak self] in self?.openOfficial(copy: true) }
    let unsent = "\n贴子没有发出，草稿已保留。"
    let dialog: TiebaReplyDialogViewController
    switch failure {
    case .unknown:
      showUncertain()
      return
    case .offline(let reason):
      dialog = .init(symbol: "wifi.exclamationmark", title: "没有连上贴吧",
        message: reason + unsent, actions: [retry, keep])
    case .loginExpired:
      dialog = .init(symbol: "person.crop.circle.badge.exclamationmark", title: "登录已失效",
        message: "贴吧没有认出当前账号，请重新登录后再发布。" + unsent, actions: [
          Action(title: "重新登录", style: .primary) { [weak self] in
            self?.dismiss(animated: true) { TiebaNavigator.shared.navigate(.login) }
          }, official, keep])
    case .rejected(let reason):
      dialog = .init(symbol: "exclamationmark.bubble", title: "贴吧没有接受这个贴子",
        message: (reason.isEmpty ? "贴吧没有说明原因。" : reason) + unsent,
        actions: [official, Action(title: "返回修改", style: .cancel)])
    case .unavailable(let reason):
      dialog = .init(symbol: "exclamationmark.triangle", title: "这次没能发出",
        message: reason + unsent, actions: [retry, official, keep])
    case nil:
      dialog = .init(symbol: "exclamationmark.triangle", title: "这次没能发出",
        message: error.localizedDescription + unsent, actions: [keep])
    }
    present(dialog, animated: true)
  }

  private func showUncertain() {
    typealias Action = TiebaReplyDialogViewController.Action
    present(TiebaReplyDialogViewController(
      symbol: "questionmark.circle", title: "发布结果不明",
      message: "已经点了发布，但没等到贴吧的结果。请先到吧里或「我的贴子」核对，避免重复发布。", actions: [
        Action(title: "打开官方贴吧核对", style: .primary) { [weak self] in self?.openOfficial(copy: false) },
        Action(title: "已经发出，清除草稿") { [weak self] in self?.finish(message: "草稿已清除") },
        Action(title: "没有发出，恢复编辑") { [weak self] in
          self?.uncertain = false
          self?.saveDraft()
          self?.updateState()
        },
        Action(title: "关闭", style: .cancel),
      ]), animated: true)
  }

  private func openOfficial(copy: Bool) {
    var parts = URLComponents(string: "https://tieba.baidu.com/f")
    parts?.queryItems = [URLQueryItem(name: "kw", value: target.forumName)]
    guard let url = parts?.url else { return }
    saveDraft()
    if copy {
      TiebaClipboard.setString([postTitle, postText].filter { !$0.isEmpty }.joined(separator: "\n"))
      TiebaStatusPill.shared.show(message: "已复制标题和正文", style: .info)
    }
    UIApplication.shared.open(url, options: [:]) { opened in
      Task { @MainActor in
        if !opened { TiebaStatusPill.shared.show(message: "无法打开官方贴吧", style: .error) }
      }
    }
  }
}
