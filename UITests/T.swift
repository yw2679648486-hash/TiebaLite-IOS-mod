import XCTest
final class T: XCTestCase {
  override func setUp() { continueAfterFailure = true }
  func unusedRun(_ m: String) {
    let app = XCUIApplication()
    app.launchArguments = ["-mode", m]
    app.launch()
    sleep(2)
    if m == "dump" { sleep(3); app.terminate(); return }
    func drag(_ a: CGFloat, _ b: CGFloat, _ v: CGFloat = 500) {
      app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: a))
        .press(forDuration: 0.02, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: b)), withVelocity: XCUIGestureVelocity(v), thenHoldForDuration: v > 1000 ? 0 : 0.3)
    }
    drag(0.75, 0.25); drag(0.75, 0.25); drag(0.75, 0.25); sleep(1)
    if m == "tap" {
      app.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.944)).tap()
    } else {
      drag(0.35, 0.6, m == "flick" ? 3000 : 500)
    }
    sleep(2)
    drag(0.75, 0.35); sleep(1)
    app.terminate()
  }
  func seq(_ m: String, _ steps: [(CGFloat, CGFloat, CGFloat, UInt32)]) {
    let app = XCUIApplication()
    app.launchArguments = ["-mode", m]
    app.launch()
    sleep(2)
    for (a, b, v, pause) in steps {
      app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: a))
        .press(forDuration: 0.02, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: b)), withVelocity: XCUIGestureVelocity(v), thenHoldForDuration: v > 1000 ? 0 : 0.2)
      sleep(pause)
    }
    app.terminate()
  }
  // collapse, slow back = expand, back again, collapse, fast back = expand
  func test1() { seq("final1", [(0.75, 0.25, 500, 0), (0.75, 0.25, 500, 1), (0.35, 0.55, 500, 0), (0.35, 0.55, 500, 2), (0.35, 0.5, 500, 1), (0.75, 0.25, 500, 1), (0.35, 0.6, 3000, 2)]) }
  // pull at the top while expanded, tiny up then down, never collapsed
  func test2() { seq("final2", [(0.35, 0.6, 500, 1), (0.5, 0.48, 200, 0), (0.4, 0.6, 500, 2), (0.75, 0.25, 500, 1), (0.35, 0.6, 500, 2)]) }
}
