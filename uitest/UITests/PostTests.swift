import XCTest

final class PostTests: XCTestCase {
  let app = XCUIApplication(bundleIdentifier: "com.tiebalite.app")
  override func setUp() { continueAfterFailure = true }

  func shot(_ name: String) {
    try? XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: "/tmp/shots/\(name).png"))
  }
  @discardableResult func web(_ path: String) -> String {
    (try? String(contentsOf: URL(string: "http://localhost:8799/" + path)!, encoding: .utf8)) ?? "nil"
  }
  func open(_ mode: String, real: String? = nil) {
    web("mode?" + mode)
    app.launchEnvironment = ["PROBE_LOGIN": "1", "TIEBA_UI_TEST": "1", "TIEBA_UI_ROUTE": "path:forum/测试"]
    if let real { app.launchEnvironment["PROBE_REAL"] = real }
    app.launch()
    XCTAssertTrue(fab.waitForExistence(timeout: 25), "no fab")
    sleep(4)
  }
  var fab: XCUIElement { app.buttons["刷新"].firstMatch }
  var titleField: XCUIElement { app.textFields.firstMatch }
  var body: XCUIElement { app.textViews["正文"].firstMatch }
  var publish: XCUIElement { app.buttons["发布"].firstMatch }
  func compose() {
    fab.press(forDuration: 1.0)
    XCTAssertTrue(titleField.waitForExistence(timeout: 6), "composer did not open")
  }
  func clear(_ field: XCUIElement) {
    let old = (field.value as? String) ?? ""
    guard !old.hasPrefix("标题（"), !old.isEmpty else { return }
    field.tap(); field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: old.count + 2))
  }
  func write(_ title: String, _ text: String) {
    clear(titleField); titleField.tap(); titleField.typeText(title)
    if ((body.value as? String) ?? "").isEmpty { body.tap(); body.typeText(text) }
  }
  func see(_ text: String, _ seconds: Double) -> Bool {
    app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", text)).firstMatch.waitForExistence(timeout: seconds)
  }

  func test0Real() {
    open("login=1", real: "forum")
    compose(); write("真实网页打开测试", "正文"); publish.tap()
    _ = see("需要安全验证", 60); sleep(8); shot("0-real")
  }

  func test0Thread() {
    open("login=1", real: "thread")
    compose(); write("真实帖子页对比", "正文"); publish.tap()
    XCTAssertTrue(see("没有发出", 70)); shot("0-thread")
    app.buttons["保留草稿"].firstMatch.tap(); sleep(1)
  }

  func test1Success() {
    open("login=1&post=ok&upload=ok&block=0")
    shot("1a-forum")
    fab.tap(); sleep(2)
    XCTAssertFalse(titleField.exists, "tap opened composer")
    compose(); sleep(1); shot("1b-composer")
    write("短", "第一行\n第二行 hello"); publish.tap()
    XCTAssertTrue(see("标题需要", 3)); shot("1c-short")
    write("模拟器测试标题", "")
    app.buttons["选择分区"].firstMatch.tap(); sleep(1); shot("1d-plates")
    app.buttons["求助"].firstMatch.tap(); sleep(1)
    XCTAssertTrue(app.buttons["分区：求助"].firstMatch.exists)
    app.buttons["图片"].firstMatch.tap(); sleep(5); shot("1e-picker")
    let photo = app.scrollViews.images.matching(NSPredicate(format: "label CONTAINS '照片' OR label CONTAINS 'Photo'")).firstMatch
    if photo.waitForExistence(timeout: 6) { photo.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.5)).tap() } else { app.coordinate(withNormalizedOffset: .init(dx: 0.16, dy: 0.5)).tap() }
    sleep(1); shot("1f-picked")
    for name in ["添加", "Add", "完成", "Done"] where app.buttons[name].exists { app.buttons[name].firstMatch.tap(); break }
    sleep(1); if !titleField.isHittable { app.coordinate(withNormalizedOffset: .init(dx: 0.91, dy: 0.075)).tap() }
    sleep(4); shot("1g-ready")
    XCTAssertTrue(app.buttons["移除图片"].firstMatch.exists, "no image")
    publish.tap(); sleep(2); shot("1h-sending")
    let gone = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: titleField)
    wait(for: [gone], timeout: 60); shot("1i-done")
    XCTAssertEqual(web("count"), "1")
    sleep(3); compose()
    XCTAssertFalse(((titleField.value as? String) ?? "").contains("模拟器"), "draft not cleared"); shot("1j-reopen")
  }

  func test2RejectKeepsDraft() {
    open("login=1&post=reject&upload=ok&block=0")
    compose(); write("被拒绝的标题", "正文内容"); publish.tap()
    XCTAssertTrue(see("标题含有违规内容", 60)); shot("2a-reject")
    app.buttons["返回修改"].tap(); sleep(1)
    app.buttons["取消"].firstMatch.tap(); sleep(2)
    compose()
    XCTAssertEqual(titleField.value as? String, "被拒绝的标题"); shot("2b-draft")
    XCTAssertEqual(web("count"), "1")
  }

  func test3Captcha() {
    open("login=1&post=vcode&upload=ok&block=0")
    compose(); write("需要验证的标题", "正文内容"); publish.tap()
    XCTAssertTrue(see("需要安全验证", 70)); sleep(5); shot("3a-captcha")
    app.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.5)).tap(); sleep(8); shot("3a2-tapped")
    app.buttons["取消发布"].tap(); sleep(3); shot("3b-cancelled")
    XCTAssertTrue(see("已停止，没有发布", 5))
    XCTAssertTrue(publish.isEnabled)
    XCTAssertEqual(web("count"), "1")
  }

  func test4LoginExpired() {
    open("login=0&post=ok&upload=ok&block=0")
    compose(); write("登录失效的标题", "正文内容"); publish.tap()
    XCTAssertTrue(see("登录已失效", 60)); shot("4-login")
    XCTAssertEqual(web("count"), "0")
  }

  func test5Blocked() {
    open("login=1&post=ok&upload=ok&block=1")
    compose(); write("被封禁的标题", "正文内容"); publish.tap()
    XCTAssertTrue(see("您已被本吧封禁", 60)); shot("5-block")
    XCTAssertEqual(web("count"), "0")
  }

  func test7HangThenReload() {
    open("login=1&post=ok&upload=ok&block=0&hang=2")
    compose(); write("脚本卡住后重试", "正文内容"); publish.tap()
    sleep(13); shot("7a-retry")
    let gone = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: titleField)
    wait(for: [gone], timeout: 60); shot("7b-done")
    XCTAssertEqual(web("count"), "1")
  }

  func test6StopBeforePublish() {
    open("login=1&post=ok&upload=ok&block=0")
    compose(); write("中途停止的标题", "正文内容"); publish.tap()
    app.buttons["停止"].firstMatch.tap(); sleep(3); shot("6-stopped")
    XCTAssertTrue(see("已停止，没有发布", 5))
    sleep(8)
    XCTAssertEqual(web("count"), "0")
  }
}
