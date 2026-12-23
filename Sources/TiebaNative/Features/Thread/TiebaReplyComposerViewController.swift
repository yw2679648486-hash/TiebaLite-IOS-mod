// 回复输入框（fork 新增，移植自 Android TiebaLite 的 ReplyPage）。
//
// 底部 sheet：标题行（回复对象 + 发送）+ 多行输入 + 工具条（表情 / 图片）。
// - 表情：面板替换键盘，点选插入 `#(名字)`（TiebaEmoticonPanel）。
// - 图片：只有回主题帖可以带图（与 Android 和官方一致，楼中楼不支持），最多 9 张；
//   发送时先逐张上传（TiebaImageUploadAPI），再把 `#(pic,id,宽,高)` 接在正文后面。
// 获得编号后只读核对，确认可见再收起；未确认时保留草稿。
// 楼中楼回复使用独立的子回复编号和收件人显示名。
// 第三方接口提交会被贴吧静默删除并可能封号，所以默认由后台的官方网页发出
//（TiebaWebReplySender），也可以改用官方 App。旧接口只在设置里手动打开后使用。
import UIKit
import ImageIO

final class TiebaReplyComposerViewController: UIViewController, UITextViewDelegate {
  struct Target: Sendable {
    var forumId: String
    var forumName: String
    var threadId: String
    /// 回复的楼层 pid（空 = 回复主题帖）。
    var postId: String?
    var parentFloor: Int?
    /// 回复的楼中楼子回复 pid。
    var subPostId: String?
    var replyUserId: String?
    var replyUserName: String?
    var replyUserPortrait: String?
    /// sheet 顶部显示的回复对象（如「回复楼主」「回复 3楼 张三」）。
    var title: String
  }

  /// 发送方式（设置 → 使用习惯 → 阅读与贴子）。
  enum SendMethod: String {
    case web, official, direct
    static let preferenceKey = "replySendMethod"
    static var current: SendMethod {
      SendMethod(rawValue: TiebaPreferences.string(
        preferenceKey, allowed: ["web", "official", "direct"], default: "web")) ?? .web
    }
  }

  private static let maxImages = 9

  private let method = SendMethod.current
  private var webSender: TiebaWebReplySender?
  private var webHost: UIView?
  private var sendTask: Task<Void, Never>?
  /// 还没点「发布」，此时可以安全停止。
  private var canStop = false
  private weak var verification: TiebaReplyDialogViewController?
  private let target: Target
  private let onSuccess: (TiebaReplyCheck) -> Void
  private let titleLabel = UILabel()
  private let cancelButton = UIButton(type: .system)
  private let sendButton = UIButton(type: .system)
  private let spinner = UIActivityIndicatorView(style: .medium)
  private let textView = UITextView()
  private let placeholderLabel = UILabel()
  private let toolbar = UIStackView()
  private let emoticonButton = UIButton(type: .system)
  private let imageButton = UIButton(type: .system)
  private let officialButton = UIButton(type: .system)
  private let statusLabel = UILabel()
  private let imageStrip = UIScrollView()
  private let imageStack = UIStackView()
  private lazy var emoticonPanel: TiebaEmoticonPanel = {
    let panel = TiebaEmoticonPanel(frame: CGRect(x: 0, y: 0, width: view.bounds.width, height: 280))
    panel.onSelect = { [weak self] token in self?.insertText(token) }
    panel.onDelete = { [weak self] in self?.textView.deleteBackward() }
    return panel
  }()
  private var isSending = false
  private var showingEmoticons = false
  /// 已选图片由当前账号的本地草稿持有。
  private var images: [URL] = []

  /// 同一回复对象的未发送草稿（关掉 sheet 再打开不丢字）。
  private let author = TiebaBackgroundSnapshot.shared.uid
  private var savedDraft: Draft?
  private struct Draft: Codable, Equatable {
    let text: String
    let images: [String]
    let receipt: TiebaReplyResult?
    let diagnosis: TiebaReplyDiagnosis?
  }
  private var autosave: Task<Void, Never>?
  private var thumbnails: [URL: UIView] = [:]
  private var picking = false
  private var draftFile: URL {
    let name = Data(draftKey.utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_")
    return TiebaPhotoPicker.draftDirectory.appendingPathComponent(name + ".json")
  }

  private func saveDraft() {
    autosave?.cancel()
    guard !completed, !author.isEmpty else { return }
    if trimmedText.isEmpty && images.isEmpty && !locked {
      if savedDraft != nil { try? FileManager.default.removeItem(at: draftFile) }
      savedDraft = nil
      return
    }
    let draft = Draft(text: textView.text ?? "", images: images.map(\.lastPathComponent), receipt: receipt, diagnosis: diagnosis)
    do {
      guard savedDraft != draft else { return }
      try JSONEncoder().encode(draft).write(to: draftFile, options: [.atomic, .completeFileProtection])
      savedDraft = draft
    } catch {
      TiebaStatusPill.shared.show(message: "草稿保存失败，请勿关闭编辑器", style: .error)
    }
  }

  @objc private func saveBeforeBackground() { if !collapsed { saveDraft() } }
  private var receipt: TiebaReplyResult?
  private var diagnosis: TiebaReplyDiagnosis?
  private var uncertain: Bool { receipt == nil && diagnosis?.uncertain == true }
  private var locked: Bool { receipt != nil || uncertain }
  private static var checking = Set<String>()
  private var collapsed = false
  private var completed = false
  private var draftKey: String {
    "\(author)_\(target.threadId)_\(target.postId ?? "")_\(target.subPostId ?? "")"
  }

  /// 只有回主题帖能带图。
  private var allowsImages: Bool { (target.postId ?? "").isEmpty }

  init(target: Target, onSuccess: @escaping (TiebaReplyCheck) -> Void) {
    self.target = target
    self.onSuccess = onSuccess
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  static func present(
    target: Target,
    from presenter: UIViewController,
    onSuccess: @escaping (TiebaReplyCheck) -> Void
  ) {
    if let child = target.subPostId {
      guard (Int64(child) ?? 0) > 0, (Int64(target.postId ?? "") ?? 0) > 0,
            (Int64(target.replyUserId ?? "") ?? 0) > 0,
            target.replyUserName?.isEmpty == false else {
        TiebaStatusPill.shared.show(message: "回复对象信息不完整，请刷新楼中楼", style: .info)
        return
      }
    }
    let composer = TiebaReplyComposerViewController(target: target, onSuccess: onSuccess)
    guard !checking.contains(composer.draftKey) else {
      TiebaStatusPill.shared.show(message: "正在核对这条回复，请稍候", style: .info)
      return
    }
    composer.modalPresentationStyle = .pageSheet
    if let sheet = composer.sheetPresentationController {
      // 系统会把键盘高度另外加上去：半屏档加键盘等于整屏，所以用按内容算的矮档。
      // 只留这一档：有 .large 时，再次弹出键盘系统会自动跳过去占满屏幕。
      sheet.detents = [
        .custom(identifier: .init("reply")) { [weak composer] context in
          min(composer?.compactHeight ?? 210, context.maximumDetentValue)
        },
      ]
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
    NotificationCenter.default.addObserver(self, selector: #selector(saveBeforeBackground),
      name: UIApplication.willResignActiveNotification, object: nil)
    let draft = try? JSONDecoder().decode(Draft.self, from: Data(contentsOf: draftFile))
    savedDraft = draft
    textView.text = draft?.text ?? ""
    images = (draft?.images ?? []).compactMap { name -> URL? in
      guard name.hasPrefix("reply_"), name.hasSuffix(".jpg"), !name.contains("/") else { return nil }
      let url = TiebaPhotoPicker.draftDirectory.appendingPathComponent(name)
      return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
    if let draft, images.count != draft.images.count {
      TiebaStatusPill.shared.show(message: "部分草稿图片已丢失，请检查后再发送", style: .info)
    }
    receipt = draft?.receipt
    diagnosis = draft?.diagnosis

    placeholderLabel.text = "说点什么…"
    placeholderLabel.font = .preferredFont(forTextStyle: .body)
    placeholderLabel.textColor = .placeholderText
    placeholderLabel.isUserInteractionEnabled = false

    configureToolbar()
    configureImageStrip()

    let subviews: [UIView] = [
      cancelButton, titleLabel, sendButton, spinner, textView, placeholderLabel, imageStrip, toolbar,
    ]
    for subview in subviews {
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
      textView.bottomAnchor.constraint(equalTo: imageStrip.topAnchor, constant: -8),
      placeholderLabel.leadingAnchor.constraint(equalTo: textView.leadingAnchor, constant: 13),
      placeholderLabel.topAnchor.constraint(equalTo: textView.topAnchor, constant: 12),
      imageStrip.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 16),
      imageStrip.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -16),
      imageStrip.bottomAnchor.constraint(equalTo: toolbar.topAnchor, constant: -4),
      toolbar.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 12),
      toolbar.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -16),
      toolbar.heightAnchor.constraint(equalToConstant: 40),
      toolbar.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor, constant: -4),
    ])
    imageStripHeight = imageStrip.heightAnchor.constraint(equalToConstant: 0)
    imageStripHeight?.isActive = true
    if !images.isEmpty { reloadImageStrip() }
    updateState()
  }

  private var imageStripHeight: NSLayoutConstraint?

  /// 正文框高度：随文字从约三行长到约七行，再多就在框内滚动。
  private var textHeight: CGFloat = 0
  private var minTextHeight: CGFloat { UIFontMetrics(forTextStyle: .body).scaledValue(for: 92) }

  /// 弹窗高度 = 标题栏、工具栏和间距 + 正文 + 图片条。
  private var compactHeight: CGFloat {
    120 + max(textHeight, minTextHeight) + (images.isEmpty ? 0 : 72)
  }

  private func updateTextHeight() {
    guard textView.bounds.width > 0 else { return }
    let fit = textView.sizeThatFits(
      CGSize(width: textView.bounds.width, height: .greatestFiniteMagnitude)).height
    let height = min(max(fit, minTextHeight), minTextHeight * 2)
    guard abs(height - max(textHeight, minTextHeight)) > 1 else { return }
    textHeight = height
    sheetPresentationController?.animateChanges {
      sheetPresentationController?.invalidateDetents()
    }
  }

  private func configureToolbar() {
    toolbar.axis = .horizontal
    toolbar.alignment = .center
    toolbar.spacing = 4
    emoticonButton.setImage(UIImage(systemName: "face.smiling"), for: .normal)
    emoticonButton.accessibilityLabel = "表情"
    emoticonButton.addTarget(self, action: #selector(handleToggleEmoticons), for: .touchUpInside)
    imageButton.setImage(UIImage(systemName: "photo"), for: .normal)
    imageButton.accessibilityLabel = "图片"
    imageButton.addTarget(self, action: #selector(handleAddImage), for: .touchUpInside)
    // 官方 App 读不到这里选的图片。
    imageButton.isHidden = allowsImages == false || method == .official
    statusLabel.font = .preferredFont(forTextStyle: .footnote)
    statusLabel.textColor = .secondaryLabel
    statusLabel.textAlignment = .right
    for button in [emoticonButton, imageButton] {
      button.widthAnchor.constraint(equalToConstant: 40).isActive = true
      button.heightAnchor.constraint(equalToConstant: 40).isActive = true
      toolbar.addArrangedSubview(button)
    }
    officialButton.setTitle("官方原帖", for: .normal)
    officialButton.titleLabel?.font = .preferredFont(forTextStyle: .subheadline)
    officialButton.setContentCompressionResistancePriority(.required, for: .horizontal)
    officialButton.addTarget(self, action: #selector(offerOfficialThread), for: .touchUpInside)
    toolbar.addArrangedSubview(officialButton)
    toolbar.addArrangedSubview(statusLabel)
  }

  private func configureImageStrip() {
    imageStrip.showsHorizontalScrollIndicator = false
    imageStack.axis = .horizontal
    imageStack.spacing = 8
    imageStack.translatesAutoresizingMaskIntoConstraints = false
    imageStrip.addSubview(imageStack)
    NSLayoutConstraint.activate([
      imageStack.topAnchor.constraint(equalTo: imageStrip.contentLayoutGuide.topAnchor),
      imageStack.leadingAnchor.constraint(equalTo: imageStrip.contentLayoutGuide.leadingAnchor),
      imageStack.trailingAnchor.constraint(equalTo: imageStrip.contentLayoutGuide.trailingAnchor),
      imageStack.bottomAnchor.constraint(equalTo: imageStrip.contentLayoutGuide.bottomAnchor),
      imageStack.heightAnchor.constraint(equalTo: imageStrip.frameLayoutGuide.heightAnchor),
    ])
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    updateTextHeight()
    textView.becomeFirstResponder()
  }

  override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    if !completed && !collapsed {
      saveDraft()
    }
  }

  func textViewDidChange(_ textView: UITextView) {
    updateState()
    updateTextHeight()
    autosave?.cancel()
    autosave = Task { @MainActor [weak self] in
      do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
      self?.saveDraft()
    }
  }

  private var trimmedText: String {
    textView.text.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private func updateState() {
    placeholderLabel.isHidden = textView.text.isEmpty == false
    let hasContent = trimmedText.isEmpty == false || images.isEmpty == false
    let sendTitle: String
    switch method {
    case .official: sendTitle = "去官方发送"
    case .web, .direct: sendTitle = "发送"
    }
    sendButton.setTitle(uncertain ? "查看状态" : (receipt == nil ? sendTitle : "重新核对"), for: .normal)
    sendButton.isEnabled = !picking && (hasContent || locked) && !isSending
    sendButton.alpha = isSending ? 0 : 1
    textView.isEditable = !isSending && !locked
    cancelButton.setTitle(canStop ? "停止" : (isSending && receipt != nil ? "收起" : "取消"), for: .normal)
    cancelButton.isEnabled = !picking && (!isSending || receipt != nil || canStop)
    imageStrip.isUserInteractionEnabled = !isSending && !locked
    officialButton.isEnabled = !isSending && !picking
    emoticonButton.isEnabled = !isSending && !locked
    imageButton.isEnabled = !picking && !locked && isSending == false && images.count < Self.maxImages
    isModalInPresentation = picking || isSending || hasContent
    if isSending == false {
      statusLabel.text = locked ? "待核对，未重发" : (images.isEmpty ? nil : "\(images.count)/\(Self.maxImages) 张图片")
    }
  }

  // MARK: - 表情

  @objc private func handleToggleEmoticons() {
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

  private func insertText(_ text: String) {
    guard isSending == false, !locked else { return }
    textView.insertText(text)
  }

  // MARK: - 图片

  @objc private func handleAddImage() {
    guard allowsImages, images.count < Self.maxImages, !isSending, !locked else { return }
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
      defer { self.updateState() }
      switch result {
      case .success(let urls):
        self.images.append(contentsOf: urls)
        self.saveDraft()
        self.reloadImageStrip()
        self.updateState()
      case .failure(let error):
        let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        TiebaStatusPill.shared.show(message: message, style: .info)
      }
    }
  }

  private func reloadImageStrip() {
    for subview in imageStack.arrangedSubviews {
      imageStack.removeArrangedSubview(subview)
      subview.removeFromSuperview()
    }
    for (index, url) in images.enumerated() {
      let thumbnail = thumbnails[url] ?? makeThumbnail(url: url, index: index)
      thumbnails[url] = thumbnail
      for case let button as UIButton in thumbnail.subviews { button.tag = index }
      imageStack.addArrangedSubview(thumbnail)
    }
    imageStripHeight?.constant = images.isEmpty ? 0 : 72
    sheetPresentationController?.animateChanges {
      sheetPresentationController?.invalidateDetents()
    }
  }

  private func makeThumbnail(url: URL, index: Int) -> UIView {
    let container = UIView()
    container.translatesAutoresizingMaskIntoConstraints = false
    let imageView = UIImageView()
    imageView.contentMode = .scaleAspectFill
    imageView.clipsToBounds = true
    imageView.layer.cornerRadius = 8
    imageView.layer.cornerCurve = .continuous
    imageView.backgroundColor = .secondarySystemBackground
    imageView.translatesAutoresizingMaskIntoConstraints = false
    let side: CGFloat = 64
    TiebaReplyPreview.load(url) { [weak imageView] image in
      imageView?.image = image
    }
    let remove = UIButton(type: .system)
    remove.setImage(UIImage(systemName: "xmark.circle.fill"), for: .normal)
    remove.tintColor = .label
    remove.backgroundColor = .systemBackground
    remove.layer.cornerRadius = 11
    remove.tag = index
    remove.accessibilityLabel = "移除图片"
    remove.addTarget(self, action: #selector(handleRemoveImage(_:)), for: .touchUpInside)
    remove.translatesAutoresizingMaskIntoConstraints = false
    container.addSubview(imageView)
    container.addSubview(remove)
    NSLayoutConstraint.activate([
      container.widthAnchor.constraint(equalToConstant: side + 6),
      imageView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
      imageView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
      imageView.widthAnchor.constraint(equalToConstant: side),
      imageView.heightAnchor.constraint(equalToConstant: side),
      remove.trailingAnchor.constraint(equalTo: container.trailingAnchor),
      remove.topAnchor.constraint(equalTo: container.topAnchor),
      remove.widthAnchor.constraint(equalToConstant: 22),
      remove.heightAnchor.constraint(equalToConstant: 22),
    ])
    return container
  }

  @objc private func handleRemoveImage(_ sender: UIButton) {
    guard !isSending, !locked, images.indices.contains(sender.tag) else { return }
    let removed = images.remove(at: sender.tag)
    thumbnails[removed] = nil
    saveDraft()
    try? FileManager.default.removeItem(at: removed)
    reloadImageStrip()
    updateState()
  }

  // MARK: - 发送

  // 官方链接只含定位编号。用户明确选择复制时才写剪贴板，不附带草稿或登录凭据。
  @objc private func offerOfficialThread() {
    guard !isSending, !picking else { return }
    let note = !locked
      ? "可在官方贴吧手动选择回复对象。这里只打开帖子，不会发送。图片需重新选择。"
      : "请先核对原帖，以免重复发布。不会再次发送，草稿仍会保留。"
    let alert = UIAlertController(title: target.title, message: note, preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: "打开官方原帖", style: .default) { [weak self] _ in
      self?.openOfficialThread(copyText: false)
    })
    if !trimmedText.isEmpty {
      alert.addAction(UIAlertAction(title: "复制正文并打开", style: .default) { [weak self] _ in
        self?.openOfficialThread(copyText: true)
      })
    }
    alert.addAction(UIAlertAction(title: "取消", style: .cancel))
    present(alert, animated: true)
  }

  private func openOfficialThread(copyText: Bool, opened: (@MainActor () -> Void)? = nil) {
    guard author == TiebaBackgroundSnapshot.shared.uid,
          let tid = Int64(target.threadId), tid > 0 else { return }
    var link = "https://tieba.baidu.com/p/\(tid)"
    if let pid = Int64(target.postId ?? receipt?.postId ?? ""), pid > 0 {
      link += "?pid=\(pid)"
      let child = target.subPostId ?? (target.postId != nil ? receipt?.postId : nil)
      if let spid = Int64(child ?? ""), spid > 0 {
        link += "&spid=\(spid)"
      }
    }
    guard let url = URL(string: link) else { return }
    saveDraft()
    if copyText { TiebaClipboard.setString(trimmedText) }
    UIApplication.shared.open(url, options: [:]) { ok in
      Task { @MainActor in
        if ok { opened?() } else { TiebaStatusPill.shared.show(message: "无法打开官方原帖", style: .error) }
      }
    }
  }

  @objc private func handleCancel() {
    if canStop {
      sendTask?.cancel()
      return
    }
    collapsed = isSending && receipt != nil
    if collapsed { saveDraft() }
    dismiss(animated: true)
  }

  /// 水印设置（设置 → 图片 → 图片水印）映射到上传参数 pic_water_type。
  private static func watermarkType() -> String {
    guard TiebaPreferences.bool("imageWatermarkEnabled", default: false) else { return "0" }
    let style = TiebaPreferences.string(
      "imageWatermark", allowed: ["none", "username", "forum_name"], default: "none")
    switch style {
    case "username": return "1"
    case "forum_name": return "2"
    default: return "0"
    }
  }

  private func addDiagnostics(to alert: UIAlertController) {
    guard let diagnosis else { return }
    let text = diagnosis.summary(floor: target.postId != nil, nested: target.subPostId != nil, images: !images.isEmpty)
    alert.addAction(UIAlertAction(title: "复制脱敏诊断", style: .default) { _ in
      TiebaClipboard.setString(text)
      TiebaStatusPill.shared.show(message: "已复制，不含账号、正文和帖子编号", style: .info)
    })
  }

  private func showFailure(_ message: String) {
    let title = uncertain ? "发送结果不明" : "回复未完成"
    let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: "关闭", style: .cancel))
    alert.addAction(UIAlertAction(title: "打开官方原帖核对", style: .default) { [weak self] _ in
      self?.openOfficialThread(copyText: false)
    })
    addDiagnostics(to: alert)
    if uncertain {
      alert.addAction(UIAlertAction(title: "已核对，恢复编辑", style: .destructive) { [weak self] _ in
        self?.diagnosis = nil
        self?.saveDraft()
        self?.updateState()
      })
    }
    present(alert, animated: true)
  }

  private func verify(_ result: TiebaReplyResult) async {
    receipt = result
    if diagnosis?.step != .received { diagnosis = .init(step: .previous) }
    Self.checking.insert(draftKey)
    defer { Self.checking.remove(draftKey) }
    saveDraft()
    updateState()
    statusLabel.text = "正在核对回复…"
    // 刚提交的回复可能还没同步到读接口，未查到时隔几秒再查。全程只读，不会重发。
    let delays: [Double] = diagnosis?.step == .received ? [2, 4, 8] : [0]
    var outcome = TiebaReplyCheck.pending("尚未核对这条回复。", TiebaReplyReads())
    for (round, delay) in delays.enumerated() {
      if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
      if round > 0 { statusLabel.text = "还没查到，正在第 \(round + 1) 次核对…" }
      outcome = await TiebaReplyAPI.check(result, author: author, parent: target.postId, forum: target.forumId)
      diagnosis?.rounds = round + 1
      guard case .pending = outcome, author == TiebaBackgroundSnapshot.shared.uid else { break }
    }
    spinner.stopAnimating()
    if case .pending(let reason, let reads) = outcome {
      diagnosis?.reads = reads
      saveDraft()
      if collapsed {
        if author == TiebaBackgroundSnapshot.shared.uid {
          TiebaStatusPill.shared.show(message: "回复暂未确认，可重新打开草稿核对", style: .info)
        }
        return
      }
      isSending = false
      updateState()
      if diagnosis?.web == true, diagnosis?.step == .received {
        showUnseen(reason)
        return
      }
      let hint = result.message.isEmpty || result.message.contains("发送成功") ? "" : "\n贴吧提示：\(result.message.prefix(120))"
      let alert = UIAlertController(title: "暂未确认回复可见",
        message: "\(reason)\(hint)\n回复编号：\(result.postId)\n草稿已保留。重新核对只会查询，不会再次发送。",
        preferredStyle: .alert)
      alert.addAction(UIAlertAction(title: "保留草稿", style: .cancel))
      addDiagnostics(to: alert)
      alert.addAction(UIAlertAction(title: "打开官方原帖核对", style: .default) { [weak self] _ in
        self?.openOfficialThread(copyText: false)
      })
      alert.addAction(UIAlertAction(title: "重新核对", style: .default) { [weak self] _ in
        self?.handleSend()
      })
      alert.addAction(UIAlertAction(title: "放弃核对，继续编辑", style: .destructive) { [weak self] _ in
        self?.receipt = nil
        self?.diagnosis = nil
        self?.saveDraft()
        self?.updateState()
        self?.textView.becomeFirstResponder()
      })
      present(alert, animated: true)
      return
    }
    guard author == TiebaBackgroundSnapshot.shared.uid else {
      isSending = false
      updateState()
      return
    }
    TiebaUserProfileViewController.replyRevision += 1
    completed = true
    autosave?.cancel()
    try? FileManager.default.removeItem(at: draftFile)
    for image in images { try? FileManager.default.removeItem(at: image) }
    TiebaSceneHaptics.fire("action-success")
    if collapsed {
      if author == TiebaBackgroundSnapshot.shared.uid {
        TiebaStatusPill.shared.show(message: "当前账号已查到回复", style: .info)
      }
    } else {
      dismiss(animated: true) { [self] in self.onSuccess(outcome) }
    }
  }

  // MARK: - 网页发送

  /// 界面不变，由后台的官方网页发出（见 TiebaWebReplySender）。受阻时只弹原生卡片。
  private func sendThroughWeb() {
    let text = trimmedText
    guard !text.isEmpty || !images.isEmpty else { return }
    let identity = TiebaBackgroundSnapshot.shared.replyIdentity()
    guard !author.isEmpty, identity.uid == author, !identity.bduss.isEmpty else {
      statusLabel.text = "登录状态已变，请重新打开"
      return
    }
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
      // 先把待确认状态写入草稿，应用在提交中被终止也不会误当作从未发送。
      self.diagnosis = .init(step: .submitting, web: true)
      self.saveDraft()
      guard self.savedDraft?.diagnosis?.step == .submitting else {
        throw TiebaWebReplySender.Failure.unavailable("无法保存待确认状态。")
      }
      self.canStop = false
      self.updateState()
    }
    let request = TiebaWebReplySender.Request(
      threadId: target.threadId, postId: target.postId.flatMap { $0.isEmpty ? nil : $0 },
      subPostId: target.subPostId.flatMap { $0.isEmpty ? nil : $0 },
      text: text, images: allowsImages ? images : [], identity: identity)
    sendTask = Task { @MainActor [weak self] in
      do {
        let postId = try await sender.send(request)
        self?.closeWebSender()
        await self?.finishWebSend(postId)
      } catch {
        self?.closeWebSender()
        self?.showWebFailure(error)
      }
    }
  }

  /// 网页必须留在窗口里才会运行，但任何时候都不能露出来：放进 1 点大小的裁切容器，
  /// 再调到几乎全透明。v3.3 用背景色遮挡，在真机的半屏弹窗里没有挡住。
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

  private func closeWebSender() {
    webSender?.close()
    webSender = nil
    webHost?.removeFromSuperview()
    webHost = nil
    sendTask = nil
    canStop = false
  }

  /// 安全验证只能由用户完成。卡片里只放验证区域，通过后自动继续发送。
  private func showVerification(_ needed: Bool) {
    guard let webView = webSender?.webView else { return }
    guard needed else {
      stage(webView)
      verification?.dismiss(animated: true)
      verification = nil
      statusLabel.text = "验证通过，正在继续发送…"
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
      message: "请按提示完成贴吧的验证，通过后会自动继续发送。", content: holder,
      actions: [.init(title: "取消发送", style: .cancel) { [weak self] in self?.sendTask?.cancel() }])
    verification = dialog
    present(dialog, animated: true)
  }

  private func finishWebSend(_ postId: String?) async {
    TiebaUserProfileViewController.replyRevision += 1
    guard let postId else {
      finishOutside(message: "已发送，刷新帖子即可查看")
      return
    }
    diagnosis = .init(step: .received, web: true)
    await verify(TiebaReplyResult(threadId: target.threadId, postId: postId, message: ""))
  }

  /// 网页已确认发出，只是读接口暂时没查到。这里不给「继续编辑」，以免重复发送。
  private func showUnseen(_ reason: String) {
    typealias Action = TiebaReplyDialogViewController.Action
    let summary = diagnosis?.summary(
      floor: target.postId != nil, nested: target.subPostId != nil, images: !images.isEmpty)
    present(TiebaReplyDialogViewController(
      symbol: "clock.badge.checkmark", title: "已发送，暂时没查到",
      message: reason + "\n贴吧网页已确认发出，请不要重复发送。", actions: [
        Action(title: "完成", style: .primary) { [weak self] in self?.finishOutside(message: "已发送") },
        Action(title: "再查一次") { [weak self] in self?.handleSend() },
        Action(title: "打开官方原帖核对") { [weak self] in self?.openOfficialThread(copyText: false) },
        Action(title: "复制脱敏诊断", style: .cancel) {
          TiebaClipboard.setString(summary ?? "")
          TiebaStatusPill.shared.show(message: "已复制，不含账号、正文和帖子编号", style: .info)
        },
      ]), animated: true)
  }

  private func showWebFailure(_ error: Error) {
    isSending = false
    spinner.stopAnimating()
    let failure = error as? TiebaWebReplySender.Failure
    diagnosis = failure == .unknown ? .init(step: .unknown, web: true) : nil
    saveDraft()
    updateState()
    if error is CancellationError {
      statusLabel.text = "已停止，没有发送"
      return
    }
    TiebaSceneHaptics.fire("action-fail")

    typealias Action = TiebaReplyDialogViewController.Action
    let retry = Action(title: "再试一次", style: .primary) { [weak self] in self?.handleSend() }
    let keep = Action(title: "保留草稿", style: .cancel)
    let official = Action(title: "复制正文，去官方 App 发送") { [weak self] in
      guard let self else { return }
      self.openOfficialThread(copyText: !self.trimmedText.isEmpty) { [weak self] in self?.askIfSent() }
    }
    let unsent = "\n回复没有发出，草稿已保留。"
    let dialog: TiebaReplyDialogViewController
    switch failure {
    case .offline(let reason):
      dialog = .init(symbol: "wifi.exclamationmark", title: "没有连上贴吧",
        message: reason + unsent, actions: [retry, keep])
    case .loginExpired:
      dialog = .init(symbol: "person.crop.circle.badge.exclamationmark", title: "登录已失效",
        message: "贴吧没有认出当前账号，请重新登录后再发送。" + unsent, actions: [
          Action(title: "重新登录", style: .primary) { [weak self] in
            self?.dismiss(animated: true) { TiebaNavigator.shared.navigate(.login) }
          }, official, keep])
    case .rejected(let reason):
      dialog = .init(symbol: "exclamationmark.bubble", title: "贴吧没有接受这条回复",
        message: (reason.isEmpty ? "贴吧没有说明原因。" : reason) + unsent,
        actions: [official, Action(title: "返回修改", style: .cancel)])
    case .unavailable(let reason):
      dialog = .init(symbol: "exclamationmark.triangle", title: "这次没能发出",
        message: reason + unsent, actions: [retry, official, keep])
    case .unknown:
      dialog = .init(symbol: "questionmark.circle", title: "发送结果不明",
        message: "已经点了发布，但没等到贴吧的结果。请先核对原帖，避免重复发送。", actions: [
          Action(title: "打开官方原帖核对", style: .primary) { [weak self] in
            self?.openOfficialThread(copyText: false)
          },
          Action(title: "已核对没有发出，恢复编辑") { [weak self] in
            self?.diagnosis = nil
            self?.saveDraft()
            self?.updateState()
          }, Action(title: "关闭", style: .cancel)])
    case nil:
      dialog = .init(symbol: "exclamationmark.triangle", title: "这次没能发出",
        message: error.localizedDescription, actions: [keep])
    }
    present(dialog, animated: true)
  }

  /// 官方 App 的发送结果这里读不到，由用户确认后再清除草稿。
  private func askIfSent() {
    let alert = UIAlertController(
      title: "回复已经发出了吗？",
      message: "这里读不到发送结果。选「还没发」会保留草稿。", preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: "还没发", style: .cancel))
    alert.addAction(UIAlertAction(title: "已发出", style: .default) { [weak self] _ in
      self?.finishOutside()
    })
    present(alert, animated: true)
  }

  private func finishOutside(message: String = "刷新帖子即可查看回复") {
    completed = true
    autosave?.cancel()
    try? FileManager.default.removeItem(at: draftFile)
    for image in images { try? FileManager.default.removeItem(at: image) }
    if author == TiebaBackgroundSnapshot.shared.uid { TiebaUserProfileViewController.replyRevision += 1 }
    dismiss(animated: true) {
      TiebaStatusPill.shared.show(message: message, style: .info)
    }
  }

  @objc private func handleSend() {
    if !locked, method != .direct {
      guard !picking, !isSending else { return }
      TiebaSceneHaptics.fire("press")
      if method == .web {
        sendThroughWeb()
      } else {
        openOfficialThread(copyText: !trimmedText.isEmpty) { [weak self] in self?.askIfSent() }
      }
      return
    }
    let text = trimmedText
    guard !picking, !isSending, !text.isEmpty || !images.isEmpty || locked else { return }
    if uncertain {
      let failure: TiebaReplyFailure = diagnosis?.step == .noIdentifier ? .noIdentifier : .badReceipt
      showFailure(failure.localizedDescription)
      return
    }
    guard !author.isEmpty, author == TiebaBackgroundSnapshot.shared.uid else {
      statusLabel.text = "登录状态已变，请重新打开"
      return
    }
    saveDraft()
    isSending = true
    spinner.startAnimating()
    updateState()
    TiebaSceneHaptics.fire("press")

    if let receipt {
      Task { @MainActor in await self.verify(receipt) }
      return
    }
    let identity = TiebaBackgroundSnapshot.shared.replyIdentity()
    let account = TiebaSession.currentAccount()
    let nameShow = (account?.nameShow.isEmpty ?? true) ? (account?.name ?? "") : (account?.nameShow ?? "")
    let target = self.target
    let pending = allowsImages ? images : []
    let watermark = Self.watermarkType()
    // 网页上传不支持水印选项。上传前就确定通道，遇到错误或验证要求都不能二次提交。
    let web = pending.isEmpty || watermark == "0"
    Task { @MainActor in
      do {
        self.diagnosis = .init(step: .target)
        guard identity.uid == self.author, account?.uid == self.author, !identity.bduss.isEmpty else {
          throw TiebaReplyFailure.accountChanged
        }
        try TiebaReplyAPI.validateTarget(forumId: target.forumId, forumName: target.forumName,
          threadId: target.threadId, postId: target.postId, subPostId: target.subPostId, replyUserId: target.replyUserId)
        let floor = try await TiebaWebReplyAPI.resolveFloor(target.parentFloor, thread: target.threadId,
          parent: target.postId, forum: target.forumId)
        self.diagnosis = .init(step: .upload, web: web)
        var tokens: [String] = []
        for (index, url) in pending.enumerated() {
          self.statusLabel.text = "正在上传图片 \(index + 1)/\(pending.count)…"
          guard identity == TiebaBackgroundSnapshot.shared.replyIdentity() else { throw TiebaReplyFailure.accountChanged }
          if web {
            let info = try await TiebaWebReplyAPI.upload(file: url, thread: target.threadId, identity: identity)
            tokens.append(info)
          } else {
            let uploaded = try await TiebaImageUploadAPI.upload(
              fileURL: url, forumName: target.forumName, watermarkType: watermark, identity: identity)
            tokens.append(uploaded.contentToken)
          }
        }
        self.diagnosis = .init(step: .login)
        self.statusLabel.text = "正在校验账号…"
        let tbs = try await TiebaSession.authorizeReply(identity)
        self.statusLabel.text = "正在发送…"
        // 先把待确认状态写入草稿，应用在提交中被终止也不会误当作从未发送。
        self.diagnosis = .init(step: .submitting, web: web)
        self.saveDraft()
        guard self.savedDraft?.diagnosis?.step == .submitting else {
          self.diagnosis = nil
          throw TiebaReplyError(message: "无法保存待确认状态，未发送回复。")
        }
        let result: TiebaReplyResult
        if web {
          result = try await TiebaWebReplyAPI.submit(thread: target.threadId, forum: target.forumId,
            name: target.forumName, author: nameShow, parent: target.postId, floor: floor,
            child: target.subPostId, recipient: target.replyUserName, body: text, images: tokens,
            token: tbs, identity: identity)
        } else {
          let content = ([text] + tokens).filter { !$0.isEmpty }.joined(separator: "\n")
          result = try await TiebaReplyAPI.addPost(content: content, forumId: target.forumId,
            forumName: target.forumName, threadId: target.threadId, nameShow: nameShow,
            snapshot: identity, tbs: tbs)
        }
        TiebaUserProfileViewController.replyRevision += 1
        self.diagnosis = .init(step: .received, web: web)
        await self.verify(result)
      } catch {
        self.isSending = false
        self.spinner.stopAnimating()
        let message: String
        if let failure = error as? TiebaReplyFailure {
          self.diagnosis = failure.diagnosis
          message = failure.localizedDescription
        } else if self.uncertain {
          self.diagnosis = .init(step: .unknown)
          message = TiebaReplyFailure.badReceipt.localizedDescription
        } else if self.diagnosis?.step == .login {
          message = "登录校验请求失败，未发送回复。请检查网络后再试。"
        } else if self.diagnosis?.step == .upload {
          message = "图片上传未完成，未发送回复。请检查图片和网络。"
        } else {
          message = error.localizedDescription
        }
        self.diagnosis?.web = web
        self.saveDraft()
        self.updateState()
        TiebaSceneHaptics.fire("action-fail")
        self.showFailure(message)
      }
    }
  }
}
