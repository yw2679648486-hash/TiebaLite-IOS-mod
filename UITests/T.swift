import XCTest
final class T: XCTestCase {
  override func setUp() { continueAfterFailure = true }
  func run(_ m: String) {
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
  func test1Tap() { run("tap") }
  func test2Prov() { run("prov") }
  func test3Dump() { run("dump") }
  func test4ProvAnim() { run("provAnim") }
  func test5Flick() { run("flick") }
  func test6Select() { run("select") }
  func test7ScrollUp() { run("scrollUpMode") }
  func test8SetMin() { run("setMin") }
}
