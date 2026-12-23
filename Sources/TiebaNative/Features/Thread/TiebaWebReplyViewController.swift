// 网页回帖（fork 新增）：内置贴吧官方电脑版网页，由用户在网页里点「发布」。
//
// 为什么是电脑版：2026-12 实测手机版网页只能看，回帖要跳官方 App；电脑版有完整的
// 回帖框（文字、表情、图片、楼层、楼中楼）。WebKit 自带的「电脑版网站」模式就能打开，
// 不需要改写浏览器标识。
//
// 边界：本页只负责打开帖子、定位楼层、把草稿填进用户已点开的输入框。
// 不替用户点「发布」，不读取网页的令牌，也不处理安全验证，遇到滑块由用户自己完成。
import UIKit
import WebKit

final class TiebaWebReplyViewController: UIViewController {
  private let threadId: String
  private let postId: String?
  private let draft: String
  private let hint: String
  private let identity: TiebaBackgroundSnapshot.ReplyIdentity
  private let onClose: () -> Void

  private let webView: WKWebView
  private let hintLabel = UILabel()
  private let progress = UIProgressView(progressViewStyle: .bar)
  private let errorView = TiebaStateContentView()
  private var progressObservation: NSKeyValueObservation?
  private var didLoad = false

  /// onClose 在页面完全收起后回调，由编辑器询问是否已发送。
  init(
    threadId: String, postId: String?, draft: String, hint: String,
    identity: TiebaBackgroundSnapshot.ReplyIdentity, onClose: @escaping () -> Void
  ) {
    self.threadId = threadId
    self.postId = postId
    self.draft = draft
    self.hint = hint
    self.identity = identity
    self.onClose = onClose
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .default()
    configuration.allowsInlineMediaPlayback = true
    configuration.mediaTypesRequiringUserActionForPlayback = .all
    configuration.defaultWebpagePreferences.allowsContentJavaScript = true
    configuration.defaultWebpagePreferences.preferredContentMode = .desktop
    webView = WKWebView(frame: .zero, configuration: configuration)
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  /// 网页自己的定位参数：pid 定位楼层，showComment 直接滚到回帖框。
  static func pageURL(threadId: String, postId: String?) -> URL? {
    guard let tid = Int64(threadId), tid > 0 else { return nil }
    if let pid = Int64(postId ?? ""), pid > 0 {
      return URL(string: "https://tieba.baidu.com/p/\(tid)?pid=\(pid)")
    }
    return URL(string: "https://tieba.baidu.com/p/\(tid)?showComment=1")
  }

  // MARK: - 界面

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .systemBackground
    title = "网页发送"
    navigationItem.leftBarButtonItem = UIBarButtonItem(
      title: "关闭", style: .plain, target: self, action: #selector(handleClose))
    let reload = UIBarButtonItem(
      image: UIImage(systemName: "arrow.clockwise"), style: .plain,
      target: self, action: #selector(handleReload))
    reload.accessibilityLabel = "刷新"
    var items = [reload]
    if !draft.isEmpty {
      items.insert(UIBarButtonItem(
        title: "填入正文", style: .done, target: self, action: #selector(handleFill)), at: 0)
    }
    navigationItem.rightBarButtonItems = items

    hintLabel.text = hint
    hintLabel.font = .preferredFont(forTextStyle: .footnote)
    hintLabel.adjustsFontForContentSizeCategory = true
    hintLabel.textColor = .secondaryLabel
    hintLabel.numberOfLines = 0

    webView.navigationDelegate = self
    webView.uiDelegate = self
    webView.allowsBackForwardNavigationGestures = true
    // 电脑版按约 980 点宽排版，放大后正文和输入框在手机上才看得清；仍可双指缩放。
    if traitCollection.userInterfaceIdiom == .phone { webView.pageZoom = 1.4 }
    progressObservation = webView.observe(\.estimatedProgress, options: [.new]) { [weak self] _, change in
      let value = Float(change.newValue ?? 0)
      Task { @MainActor in
        self?.progress.progress = value
        self?.progress.isHidden = value >= 1
      }
    }

    errorView.backgroundColor = .systemBackground
    errorView.isHidden = true
    errorView.onButtonPress = { [weak self] id in
      if id == "retry" { self?.loadThread() }
    }

    for subview in [hintLabel, webView, progress, errorView] as [UIView] {
      subview.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(subview)
    }
    let guide = view.safeAreaLayoutGuide
    NSLayoutConstraint.activate([
      hintLabel.topAnchor.constraint(equalTo: guide.topAnchor, constant: 8),
      hintLabel.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 16),
      hintLabel.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -16),
      webView.topAnchor.constraint(equalTo: hintLabel.bottomAnchor, constant: 8),
      webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
      progress.topAnchor.constraint(equalTo: webView.topAnchor),
      progress.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      progress.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      errorView.topAnchor.constraint(equalTo: webView.topAnchor),
      errorView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      errorView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      errorView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
    ])

    // 网页要带着当前账号打开，所以先写登录信息再加载；写入回调没有超时保证，
    // 最多等 3 秒，之后照常加载（未登录时用户可在网页里登录）。
    Task { @MainActor [weak self] in
      await self?.prepareCookies()
      self?.loadOnce()
    }
    Task { @MainActor [weak self] in
      try? await Task.sleep(for: .seconds(3))
      self?.loadOnce()
    }
  }

  // MARK: - 加载

  private func prepareCookies() async {
    let store = webView.configuration.websiteDataStore.httpCookieStore
    for cookie in HTTPCookieStorage.shared.cookies ?? []
    where tiebaIsSharedCookieDomain(cookie) && cookie.name != "BDUSS" && cookie.name != "STOKEN" {
      await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        store.setCookie(cookie) { continuation.resume() }
      }
    }
    // 登录凭据以当前账号为准，避免网页沿用切换前的账号。
    for (name, value) in [("BDUSS", identity.bduss), ("STOKEN", identity.stoken)] where !value.isEmpty {
      try? await TiebaCookieStore.set(
        urlString: "https://tieba.baidu.com/", name: name, value: value, domain: ".baidu.com",
        path: "/", secure: true, httpOnly: true, maxAge: 315_360_000, webKit: true)
    }
  }

  private func loadOnce() {
    guard !didLoad else { return }
    didLoad = true
    loadThread()
  }

  private func loadThread() {
    errorView.isHidden = true
    guard let url = Self.pageURL(threadId: threadId, postId: postId) else { return }
    webView.load(URLRequest(url: url))
  }

  // MARK: - 动作

  @objc private func handleClose() {
    webView.stopLoading()
    let finish = onClose
    dismiss(animated: true) { finish() }
  }

  @objc private func handleReload() {
    if webView.url == nil { loadThread() } else { webView.reload() }
  }

  /// 只写进用户已点开的输入框；页面上有且只有一个可见编辑器时才代为选中。
  @objc private func handleFill() {
    guard let data = try? JSONEncoder().encode([draft]),
          let literal = String(data: data, encoding: .utf8) else { return }
    let script = """
      (() => {
        const text = \(literal)[0];
        const editable = e => !!e && (e.isContentEditable || e.tagName === 'TEXTAREA');
        let box = editable(document.activeElement) ? document.activeElement : null;
        if (!box) {
          const all = [...document.querySelectorAll('.ql-editor[contenteditable=true]')]
            .filter(e => e.getClientRects().length > 0);
          if (all.length === 1) box = all[0];
        }
        if (!box) return 'none';
        box.focus();
        return document.execCommand('insertText', false, text) ? 'ok' : 'failed';
      })()
      """
    webView.evaluateJavaScript(script) { [weak self] result, _ in
      self?.finishFill(result as? String)
    }
  }

  private func finishFill(_ outcome: String?) {
    switch outcome {
    case "ok":
      TiebaSceneHaptics.fire("press")
    case "none":
      TiebaStatusPill.shared.show(message: "请先点一下网页里的回复框，再点「填入正文」", style: .info)
    default:
      TiebaClipboard.setString(draft)
      TiebaStatusPill.shared.show(message: "没能自动填入，正文已复制，请长按输入框粘贴", style: .info)
    }
  }

  private func showFailure(_ error: Error) {
    let error = error as NSError
    if error.domain == NSURLErrorDomain, error.code == NSURLErrorCancelled { return }
    if error.domain == "WebKitErrorDomain", error.code == 101 || error.code == 102 { return }
    errorView.state = .error(message: error.localizedDescription)
    errorView.isHidden = false
  }

  private func openOutside(_ url: URL) {
    Task { @MainActor in
      _ = try? await TiebaInAppBrowser.open(
        urlString: url.absoluteString, controlsColor: nil, dismissButtonStyle: .done,
        presentationStyle: .overFullScreen, enableBarCollapsing: false, readerMode: false)
    }
  }
}

// MARK: - 导航

extension TiebaWebReplyViewController: WKNavigationDelegate {
  func webView(
    _ webView: WKWebView,
    decidePolicyFor navigationAction: WKNavigationAction,
    decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
  ) {
    // 子框架放行；新窗口（targetFrame 为空）交给 createWebViewWith 裁决。
    guard let url = navigationAction.request.url,
          navigationAction.targetFrame?.isMainFrame == true else {
      decisionHandler(.allow)
      return
    }
    if TiebaWebViewController.isTrustedWebURL(url.absoluteString) {
      decisionHandler(.allow)
      return
    }
    decisionHandler(.cancel)
    // 只有用户点的网页链接才外开，页面自行发起的跳转和唤起 App 一律忽略。
    if navigationAction.navigationType == .linkActivated,
       ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
      openOutside(url)
    }
  }

  func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
    errorView.isHidden = true
  }

  func webView(
    _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error
  ) {
    showFailure(error)
  }

  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
    showFailure(error)
  }

  func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
    loadThread()
  }
}

// MARK: - 新窗口与网页对话框

extension TiebaWebReplyViewController: WKUIDelegate {
  /// 电脑版的链接多在新标签页打开。就地加载会丢掉正在写的内容，所以一律外开。
  func webView(
    _ webView: WKWebView,
    createWebViewWith configuration: WKWebViewConfiguration,
    for navigationAction: WKNavigationAction,
    windowFeatures: WKWindowFeatures
  ) -> WKWebView? {
    if let url = navigationAction.request.url,
       ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
      openOutside(url)
    }
    return nil
  }

  func webView(
    _ webView: WKWebView,
    runJavaScriptAlertPanelWithMessage message: String,
    initiatedByFrame frame: WKFrameInfo,
    completionHandler: @escaping @MainActor () -> Void
  ) {
    let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: "好", style: .default) { _ in completionHandler() })
    (TiebaTopViewController.find() ?? self).present(alert, animated: true)
  }

  func webView(
    _ webView: WKWebView,
    runJavaScriptConfirmPanelWithMessage message: String,
    initiatedByFrame frame: WKFrameInfo,
    completionHandler: @escaping @MainActor (Bool) -> Void
  ) {
    let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(false) })
    alert.addAction(UIAlertAction(title: "确定", style: .default) { _ in completionHandler(true) })
    (TiebaTopViewController.find() ?? self).present(alert, animated: true)
  }
}
