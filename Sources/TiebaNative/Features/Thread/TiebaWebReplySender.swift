// 后台网页发送（fork 新增）：用贴吧官方电脑版网页发出用户在编辑器里写好的回复或新贴。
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

  /// 在吧内发布新贴。
  struct Post {
    let forumId: String
    let forumName: String
    let title: String
    let text: String
    /// 版块分区名，nil = 不选。
    let plate: String?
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
  private var captchaTries = 0
  private var cookiesReady = false

  override init() {
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .default()
    configuration.mediaTypesRequiringUserActionForPlayback = .all
    configuration.defaultWebpagePreferences.preferredContentMode = .desktop
    configuration.ignoresViewportScaleLimits = true
    configuration.userContentController.addUserScript(WKUserScript(source: """
      window.__e = [];
      const note = m => window.__e.push(String(m).slice(0, 300));
      addEventListener('error', e => note('E ' + (e.message || (e.target && (e.target.src || e.target.href)) || '') + ' ' + (e.filename || '') + ':' + e.lineno + ' ' + ((e.error && e.error.stack) || '')), true);
      addEventListener('unhandledrejection', e => note('R ' + ((e.reason && (e.reason.stack || e.reason.message)) || JSON.stringify(e.reason))));
      const ce = console.error; console.error = (...a) => { note('C ' + a.map(x => (x && x.stack) || String(x)).join(' ')); ce(...a); };
      """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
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
    try await attachImages(
      request.images, uploads: TiebaWebReplyScript.uploads(place),
      attach: { TiebaWebReplyScript.attach(place, base64: $0, name: $1, type: "image/jpeg") })
    try Task.checkCancellation()
    return try await publish(
      click: TiebaWebReplyScript.publish(place),
      result: { TiebaWebReplyScript.result(place, before: $0) })
  }

  /// 返回新贴的编号；网页确认已发出但没给编号时返回 nil。
  func send(_ post: Post) async throws -> String? {
    var parts = URLComponents(string: ProcessInfo.processInfo.environment["PROBE_REAL"] != nil ? "https://tieba.baidu.com/f" : "http://localhost:8799/f")
    parts?.queryItems = [URLQueryItem(name: "kw", value: post.forumName)]
    if ProcessInfo.processInfo.environment["PROBE_REAL"] == "thread" { parts = URLComponents(string: "https://tieba.baidu.com/p/11310829029") }
    guard !post.forumName.isEmpty, let url = parts?.url else {
      throw Failure.unavailable("吧信息不完整，请刷新后再试。")
    }
    try await openPage(
      url, ready: "forum", status: TiebaWebPostScript.status(forum: (Int64(post.forumId) ?? 0) > 0 ? post.forumId : ""),
      identity: post.identity)
    onProgress?("正在填写贴子…")
    try await openEditor(missing: "贴吧网页没有打开发贴窗口。", refusal: 5) { TiebaWebPostScript.open(click: $0) }
    let filled = await ask(TiebaWebPostScript.fill(title: post.title, text: post.text))
    guard Self.solid(filled?.text ?? "") == Self.solid(post.title + post.text) else {
      throw Failure.unavailable("标题或正文没能完整填入贴吧网页。")
    }
    if let plate = post.plate {
      guard await ask(TiebaWebPostScript.plate(plate))?.state == "filled" else {
        throw Failure.unavailable("贴吧网页上没有「\(plate)」这个分区，请改选或不选分区。")
      }
    }
    try await attachImages(
      post.images, uploads: TiebaWebPostScript.uploads,
      attach: { TiebaWebPostScript.attach(base64: $0, name: $1, type: "image/jpeg") })
    try Task.checkCancellation()
    return try await publish(click: TiebaWebPostScript.publish, result: { _ in TiebaWebPostScript.result })
  }

  func close() {
    webView.stopLoading()
    webView.navigationDelegate = nil
    webView.removeFromSuperview()
  }

  // MARK: - 打开网页

  private func openThread(_ request: Request) async throws {
    guard let tid = Int64(request.threadId), tid > 0 else {
      throw Failure.unavailable("帖子信息不完整，请刷新后再试。")
    }
    var link = "https://tieba.baidu.com/p/\(tid)"
    if let pid = Int64(request.postId ?? ""), pid > 0 { link += "?pid=\(pid)" }
    guard let url = URL(string: link) else { throw Failure.unavailable("帖子信息不完整，请刷新后再试。") }
    try await openPage(url, ready: "thread", status: TiebaWebReplyScript.status, identity: request.identity)
  }

  /// ready：网页可用时 status 脚本返回的状态名。
  private func openPage(
    _ url: URL, ready: String, status: String, identity: TiebaBackgroundSnapshot.ReplyIdentity
  ) async throws {
    onProgress?("正在连接贴吧…")
    await prepareCookies(identity)
    try Task.checkCancellation()
    loadError = nil
    webView.load(URLRequest(url: url))

    var deadline = Date().addingTimeInterval(45)
    var loggedOut: Date?
    var loggedIn: Date?
    var verifying = false
    var progress = 0.0
    var moved = Date()
    var reloads = 0
    while true {
      try await Task.sleep(for: .milliseconds(400))
      if let loadError { throw Failure.offline(loadError) }
      let page = await ask(status)
      let raw: String? = await withCheckedContinuation { c in
        webView.evaluateJavaScript("JSON.stringify({h:location.href,t:document.title,r:document.readyState,w:innerWidth,v:document.visibilityState,n:document.scripts.length,ua:navigator.userAgent,tp:navigator.maxTouchPoints,b:(document.body&&document.body.innerText||'').slice(0,200),tabs:!!document.querySelector('.main-tab'),bar:!!document.querySelector('.top-bar-wrapper'),e:window.__e,s:[...document.scripts].map(x=>x.src||('inline'+x.text.length)),p:performance.getEntriesByType('resource').map(x=>x.name.slice(0,110)+' '+Math.round(x.startTime)+'+'+Math.round(x.duration)+' '+x.transferSize)})") { v, e in c.resume(returning: (v as? String) ?? "\(String(describing: e))") }
      }
      let line = "\(Date()) \(page?.state ?? "nil") \(String(describing: page?.login)) \(page?.ids ?? ["-"]) \(raw ?? "")\n"
      if let h = fopen("/tmp/shots/web.txt", "a") { fputs(line, h); fclose(h) }
      switch page?.state {
      case "captcha":
        // 用户操作期间不计时，关闭弹窗即取消。
        deadline = Date().addingTimeInterval(45)
        moved = Date()
        if !verifying {
          verifying = true
          captchaRect = []
          onVerification?(true)
        }
        focusCaptcha(page?.rect)
      case "other":
        throw Failure.unavailable("贴吧网页打开的不是这个吧。")
      case ready:
        if verifying {
          verifying = false
          webView.scrollView.isScrollEnabled = true
          onVerification?(false)
        }
        if page?.login == true {
          // 吧页的分区稍晚才到（ids 为空表示还没到），最多多等 8 秒。
          guard page?.ids?.isEmpty == true else { return }
          let since = loggedIn ?? Date()
          loggedIn = since
          if Date().timeIntervalSince(since) > 8 { return }
          continue
        }
        // 登录状态是网页异步取回的，稳定几秒仍未登录才算失效。
        if let since = loggedOut {
          if Date().timeIntervalSince(since) > 6 { throw Failure.loginExpired }
        } else {
          loggedOut = Date()
        }
      default:
        // 贴吧的脚本服务器从海外连接时偶尔会卡住，整页就一直空白。
        // 这一步还没填写任何内容，10 秒没有进展就重新打开，已下载的部分走缓存。
        if webView.estimatedProgress != progress {
          progress = webView.estimatedProgress
          moved = Date()
        } else if Date().timeIntervalSince(moved) > 10, reloads < 3 {
          reloads += 1
          moved = Date()
          onProgress?("连接较慢，正在重试…")
          webView.stopLoading()
          webView.load(URLRequest(url: url))
        }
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
      // 贴吧靠这个标记决定给新版还是旧版电脑网页；这里的脚本只认新版。
      try? await TiebaCookieStore.set(
        urlString: "https://tieba.baidu.com/", name: "TIEBA_NEW_PC", value: "1", domain: "tieba.baidu.com",
        path: "/", secure: false, httpOnly: false, maxAge: 86_400, webKit: true)
      self?.cookiesReady = true
    }
    for _ in 0..<30 where !cookiesReady {
      try? await Task.sleep(for: .milliseconds(100))
    }
  }

  /// 电脑版验证页很大，只把验证那一块放大到弹窗里。已经对准就不动，以免打断拖动。
  private func focusCaptcha(_ rect: [Double]?) {
    guard let rect, rect.count == 4, rect[2] > 0, rect[3] > 0 else { return }
    let resized = captchaRect.isEmpty || zip(rect, captchaRect).suffix(2).contains { abs($0 - $1) > 6 }
    if resized { captchaTries = 0 }
    captchaRect = rect
    let scroll = webView.scrollView
    let area = CGRect(x: rect[0], y: rect[1], width: rect[2], height: rect[3]).insetBy(dx: -8, dy: -8)
    let size = scroll.bounds.size
    let scale = max(scroll.zoomScale, 0.01)
    let fit = min(size.width / area.width, size.height / area.height, scroll.maximumZoomScale)
    let shown = CGRect(
      x: scroll.contentOffset.x / scale, y: scroll.contentOffset.y / scale,
      width: size.width / scale, height: size.height / scale)
    let aimed = abs(scale / fit - 1) < 0.08 && shown.insetBy(dx: -12, dy: -12).contains(area)
    // 弹窗刚出现时网页还在按新大小重排，第一次放大会被冲掉，所以每次轮询都核对，但次数有限。
    guard resized || (!aimed && captchaTries < 6) else { return }
    captchaTries += 1
    if let h = fopen("/tmp/shots/zoom.txt", "a") { fputs("\(Date()) rect \(rect) size \(size) scale \(scale) fit \(fit) max \(scroll.maximumZoomScale) offset \(scroll.contentOffset) try \(captchaTries)\n", h); fclose(h) }
    scroll.isScrollEnabled = true
    scroll.zoom(to: area, animated: false)
    scroll.isScrollEnabled = false
  }

  // MARK: - 填写

  private func openEditor(_ place: TiebaWebReplyScript.Place) async throws {
    try await openEditor(missing: "没有找到要回复的位置，内容可能已删除、被折叠，或贴吧网页有变化。") {
      TiebaWebReplyScript.open(place, click: $0)
    }
  }

  /// refusal：连续几次看到网页提示就当作被拒，不再等（如「您已被本吧封禁」）。
  private func openEditor(missing: String, refusal: Int = .max, open: (Bool) -> String) async throws {
    var hint = ""
    var hints = 0
    for round in 0..<40 {
      try Task.checkCancellation()
      let editor = await ask(open(round % 10 == 0))
      if editor?.state == "ready" { return }
      if let text = editor?.text, !text.isEmpty {
        hint = text
        hints += 1
        if hints >= refusal { break }
      }
      try await Task.sleep(for: .milliseconds(400))
    }
    throw hint.isEmpty
      ? Failure.unavailable(missing)
      : Failure.rejected(hint)
  }

  private func attachImages(
    _ images: [URL], uploads: String, attach: (_ base64: String, _ name: String) -> String
  ) async throws {
    for (index, url) in images.enumerated() {
      try Task.checkCancellation()
      onProgress?("正在上传图片 \(index + 1)/\(images.count)…")
      let encoded = await Task.detached { (try? Data(contentsOf: url))?.base64EncodedString() }.value
      guard let encoded else { throw Failure.unavailable("第 \(index + 1) 张图片已经丢失，请重新选择。") }
      let reply = await ask(attach(encoded, "\(index + 1).jpg"))
      guard reply?.state == "attached" else {
        throw Failure.unavailable("图片没能交给贴吧网页。可以先移除图片再发送。")
      }
      let deadline = Date().addingTimeInterval(60)
      while true {
        try await Task.sleep(for: .milliseconds(400))
        let upload = await ask(uploads)
        if upload?.state == "failed" {
          throw Failure.rejected("第 \(index + 1) 张图片上传失败。\(upload?.text ?? "")")
        }
        if (upload?.ids?.count ?? 0) > index { break }
        if Date() > deadline { throw Failure.offline("第 \(index + 1) 张图片上传超时。") }
      }
    }
  }

  // MARK: - 发布

  private func publish(click: String, result: ([String]) -> String) async throws -> String? {
    onProgress?("正在发送…")
    // 发布键在内容变化后稍晚才可用。先确认可用，再写待确认状态，最后只点一次。
    try await Task.sleep(for: .milliseconds(600))
    try willPublish?()
    var clicked: TiebaWebReplyScript.Reply?
    for _ in 0..<8 {
      clicked = await ask(click)
      if clicked?.state != "disabled" { break }
      await Self.pause(400)
    }
    switch clicked?.state {
    case "clicked": break
    case "disabled": throw Failure.rejected("网页的「发布」按钮不可用，可能是字数超出限制或账号不能在此发布。")
    case "missing": throw Failure.unavailable("没有找到网页的「发布」按钮。")
    default: throw Failure.unknown
    }
    let script = result(clicked?.ids ?? [])
    var deadline = Date().addingTimeInterval(30)
    var verifying = false
    while Date() < deadline {
      // 点过发布之后不再响应取消，否则会丢掉结果。
      await Self.pause(500)
      let page = await ask(script)
      if page?.state == "captcha" {
        // 贴吧要求验证时内容还没有发出，此时取消是安全的。通过后网页自己接着提交。
        if Task.isCancelled { throw CancellationError() }
        deadline = Date().addingTimeInterval(30)
        if !verifying {
          verifying = true
          captchaRect = []
          onVerification?(true)
        }
        focusCaptcha(page?.rect)
        continue
      }
      if verifying, page != nil {
        verifying = false
        await endVerification()
      }
      switch page?.state {
      case "sent":
        return page?.ids?.first
      case "kept":
        // 按钮已恢复且内容还在，说明贴吧没有接受。提示稍晚出现，多等一拍再读。
        if let text = page?.text, !text.isEmpty { throw Failure.rejected(text) }
        await Self.pause(500)
        let again = await ask(script)
        if again?.state == "sent" { return again?.ids?.first }
        if again?.state == "kept" { throw Failure.rejected(again?.text ?? "") }
      case "gone":
        throw Failure.unknown
      default:
        break
      }
    }
    if verifying { await endVerification() }
    throw Failure.unknown
  }

  /// 等验证弹窗收起再继续，否则紧接着的结果弹窗会弹不出来。
  private func endVerification() async {
    webView.scrollView.isScrollEnabled = true
    onVerification?(false)
    await Self.pause(800)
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

  /// 不受取消影响的等待。
  private static func pause(_ milliseconds: Int) async {
    await Task { try? await Task.sleep(for: .milliseconds(milliseconds)) }.value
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
    let trusted = navigationAction.request.url?.host == "localhost" || TiebaWebViewController.isTrustedWebURL(navigationAction.request.url?.absoluteString ?? "")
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
