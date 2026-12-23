// 后台网页发送（fork 新增）：用贴吧官方电脑版网页发出用户在编辑器里写好的回复。
//
// 为什么走网页：第三方接口提交的回复会被贴吧静默删除。手机版网页只能看，电脑版有完整
// 回帖框，WebKit 自带的「电脑版网站」模式就能打开，不改写浏览器标识。
//
// 边界：
// - 只在用户点「发送」后运行，一次点击最多点一次「发布」，结果不明时绝不重试。
// - 不读取、不改写网页的令牌，不处理安全验证；遇到验证交给界面弹窗由用户完成。
import UIKit
import WebKit

@MainActor
final class TiebaWebReplySender: NSObject {
  struct Request {
    let threadId: String
    let postId: String?
    let subPostId: String?
    let text: String
    let images: [URL]
    let identity: TiebaBackgroundSnapshot.ReplyIdentity
  }

  enum Failure: Error, Equatable {
    /// 网络不通，未发送。
    case offline(String)
    case loginExpired
    /// 找不到回复对象或网页结构不符，未发送。
    case unavailable(String)
    /// 贴吧明确没有接受，未发送。
    case rejected(String)
    /// 已点过发布但没等到结果，不能重发。
    case unknown
  }

  let webView: WKWebView
  /// 进度文案（编辑器状态栏）。
  var onProgress: ((String) -> Void)?
  /// true = 需要用户完成安全验证，false = 验证已通过。
  var onVerification: ((Bool) -> Void)?
  /// 即将点「发布」。抛错则中止，用于先把待确认状态写进草稿。
  var willPublish: (() throws -> Void)?

  private var loadError: String?
  private var captchaRect: [Double] = []
  private var cookiesReady = false

  override init() {
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .default()
    configuration.mediaTypesRequiringUserActionForPlayback = .all
    configuration.defaultWebpagePreferences.preferredContentMode = .desktop
    webView = WKWebView(frame: .zero, configuration: configuration)
    super.init()
    webView.navigationDelegate = self
    webView.accessibilityElementsHidden = true
  }

  /// 返回新回复的编号；网页确认已发出但没给编号时返回 nil。
  func send(_ request: Request) async throws -> String? {
    let place = TiebaWebReplyScript.Place(post: request.postId, child: request.subPostId)
    try await openThread(request)
    onProgress?("正在填写回复…")
    try await openEditor(place)
    if !request.text.isEmpty {
      let filled = await ask(TiebaWebReplyScript.fill(place, text: request.text))
      guard Self.solid(filled?.text ?? "") == Self.solid(request.text) else {
        throw Failure.unavailable("正文没能完整填入贴吧网页。")
      }
    }
    try await attachImages(request.images, place: place)
    try Task.checkCancellation()
    return try await publish(place)
  }

  func close() {
    webView.stopLoading()
    webView.navigationDelegate = nil
    webView.removeFromSuperview()
  }

  // MARK: - 打开帖子

  private func openThread(_ request: Request) async throws {
    guard let tid = Int64(request.threadId), tid > 0 else {
      throw Failure.unavailable("帖子信息不完整，请刷新后再试。")
    }
    var link = "https://tieba.baidu.com/p/\(tid)"
    if let pid = Int64(request.postId ?? ""), pid > 0 { link += "?pid=\(pid)" }
    guard let url = URL(string: link) else { throw Failure.unavailable("帖子信息不完整，请刷新后再试。") }
    onProgress?("正在连接贴吧…")
    await prepareCookies(request.identity)
    try Task.checkCancellation()
    loadError = nil
    webView.load(URLRequest(url: url))

    var deadline = Date().addingTimeInterval(45)
    var loggedOut: Date?
    var verifying = false
    while true {
      try await Task.sleep(for: .milliseconds(400))
      if let loadError { throw Failure.offline(loadError) }
      let page = await ask(TiebaWebReplyScript.status)
      switch page?.state {
      case "captcha":
        // 用户操作期间不计时，关闭弹窗即取消。
        deadline = Date().addingTimeInterval(45)
        if !verifying {
          verifying = true
          captchaRect = []
          onVerification?(true)
        }
        focusCaptcha(page?.rect)
      case "thread":
        if verifying {
          verifying = false
          webView.scrollView.isScrollEnabled = true
          onVerification?(false)
        }
        if page?.login == true { return }
        // 登录状态是网页异步取回的，稳定几秒仍未登录才算失效。
        if let since = loggedOut {
          if Date().timeIntervalSince(since) > 6 { throw Failure.loginExpired }
        } else {
          loggedOut = Date()
        }
      default:
        break
      }
      if Date() > deadline { throw Failure.unavailable("贴吧网页没有正常打开。") }
    }
  }

  /// 网页要带着当前账号打开。写入回调没有超时保证，最多等 3 秒。
  private func prepareCookies(_ identity: TiebaBackgroundSnapshot.ReplyIdentity) async {
    cookiesReady = false
    Task { @MainActor [weak self] in
      for (name, value) in [("BDUSS", identity.bduss), ("STOKEN", identity.stoken)] where !value.isEmpty {
        try? await TiebaCookieStore.set(
          urlString: "https://tieba.baidu.com/", name: name, value: value, domain: ".baidu.com",
          path: "/", secure: true, httpOnly: true, maxAge: 315_360_000, webKit: true)
      }
      self?.cookiesReady = true
    }
    for _ in 0..<30 where !cookiesReady {
      try? await Task.sleep(for: .milliseconds(100))
    }
  }

  /// 电脑版验证页很大，只把验证那一块放大到弹窗里。位置没变就不动，以免打断拖动。
  private func focusCaptcha(_ rect: [Double]?) {
    guard let rect, rect.count == 4, rect[2] > 0, rect[3] > 0,
          captchaRect.isEmpty || zip(rect, captchaRect).contains(where: { abs($0 - $1) > 6 }) else { return }
    captchaRect = rect
    let area = CGRect(x: rect[0], y: rect[1], width: rect[2], height: rect[3]).insetBy(dx: -8, dy: -8)
    webView.scrollView.zoom(to: area, animated: false)
    webView.scrollView.isScrollEnabled = false
  }

  // MARK: - 填写

  private func openEditor(_ place: TiebaWebReplyScript.Place) async throws {
    var hint = ""
    for round in 0..<40 {
      try Task.checkCancellation()
      let editor = await ask(TiebaWebReplyScript.open(place, click: round % 10 == 0))
      if editor?.state == "ready" { return }
      if let text = editor?.text, !text.isEmpty { hint = text }
      try await Task.sleep(for: .milliseconds(400))
    }
    throw hint.isEmpty
      ? Failure.unavailable("没有找到要回复的位置，内容可能已删除、被折叠，或贴吧网页有变化。")
      : Failure.rejected(hint)
  }

  private func attachImages(_ images: [URL], place: TiebaWebReplyScript.Place) async throws {
    for (index, url) in images.enumerated() {
      try Task.checkCancellation()
      onProgress?("正在上传图片 \(index + 1)/\(images.count)…")
      let encoded = await Task.detached { (try? Data(contentsOf: url))?.base64EncodedString() }.value
      guard let encoded else { throw Failure.unavailable("第 \(index + 1) 张图片已经丢失，请重新选择。") }
      let reply = await ask(TiebaWebReplyScript.attach(
        place, base64: encoded, name: "\(index + 1).jpg", type: "image/jpeg"))
      guard reply?.state == "attached" else {
        throw Failure.unavailable("图片没能交给贴吧网页。可以先移除图片再发送。")
      }
      let deadline = Date().addingTimeInterval(60)
      while true {
        try await Task.sleep(for: .milliseconds(400))
        let upload = await ask(TiebaWebReplyScript.uploads(place))
        if upload?.state == "failed" {
          throw Failure.rejected("第 \(index + 1) 张图片上传失败。\(upload?.text ?? "")")
        }
        if (upload?.ids?.count ?? 0) > index { break }
        if Date() > deadline { throw Failure.offline("第 \(index + 1) 张图片上传超时。") }
      }
    }
  }

  // MARK: - 发布

  private func publish(_ place: TiebaWebReplyScript.Place) async throws -> String? {
    onProgress?("正在发送…")
    // 发布键在内容变化后稍晚才可用。先确认可用，再写待确认状态，最后只点一次。
    try await Task.sleep(for: .milliseconds(600))
    try willPublish?()
    var clicked: TiebaWebReplyScript.Reply?
    for _ in 0..<8 {
      clicked = await ask(TiebaWebReplyScript.publish(place))
      if clicked?.state != "disabled" { break }
      try? await Task.sleep(for: .milliseconds(400))
    }
    switch clicked?.state {
    case "clicked": break
    case "disabled": throw Failure.rejected("网页的「发布」按钮不可用，可能是字数超出限制或账号不能在此回复。")
    case "missing": throw Failure.unavailable("没有找到网页的「发布」按钮。")
    default: throw Failure.unknown
    }
    let before = clicked?.ids ?? []
    let deadline = Date().addingTimeInterval(30)
    while Date() < deadline {
      // 点过发布之后不再响应取消，否则会丢掉结果。
      try? await Task.sleep(for: .milliseconds(500))
      let result = await ask(TiebaWebReplyScript.result(place, before: before))
      switch result?.state {
      case "sent":
        return result?.ids?.first
      case "kept":
        // 按钮已恢复且内容还在，说明贴吧没有接受。提示稍晚出现，多等一拍再读。
        if let text = result?.text, !text.isEmpty { throw Failure.rejected(text) }
        try? await Task.sleep(for: .milliseconds(500))
        let again = await ask(TiebaWebReplyScript.result(place, before: before))
        if again?.state == "sent" { return again?.ids?.first }
        if again?.state == "kept" { throw Failure.rejected(again?.text ?? "") }
      case "gone":
        throw Failure.unknown
      default:
        break
      }
    }
    throw Failure.unknown
  }

  // MARK: - 工具

  private func ask(_ script: String) async -> TiebaWebReplyScript.Reply? {
    let json: String? = await withCheckedContinuation { continuation in
      webView.evaluateJavaScript(script) { value, _ in
        continuation.resume(returning: value as? String)
      }
    }
    return TiebaWebReplyScript.parse(json)
  }

  private static func solid(_ text: String) -> String { text.filter { !$0.isWhitespace } }
}

extension TiebaWebReplySender: WKNavigationDelegate {
  func webView(
    _ webView: WKWebView,
    decidePolicyFor navigationAction: WKNavigationAction,
    decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
  ) {
    // 没有实现新窗口代理，弹窗不会打开；主框架只允许百度系地址，子资源照常加载。
    let main = navigationAction.targetFrame?.isMainFrame == true
    let trusted = TiebaWebViewController.isTrustedWebURL(navigationAction.request.url?.absoluteString ?? "")
    decisionHandler(!main || trusted ? .allow : .cancel)
  }

  func webView(
    _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error
  ) {
    let error = error as NSError
    if error.domain == NSURLErrorDomain, error.code == NSURLErrorCancelled { return }
    if error.domain == "WebKitErrorDomain" { return }
    loadError = error.localizedDescription
  }
}
