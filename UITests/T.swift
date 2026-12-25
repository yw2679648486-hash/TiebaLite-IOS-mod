import XCTest
final class T: XCTestCase {
  func testModes() {
    for m in ["native", "never", "automatic", "animOnly", "animLayout"] {
      let app = XCUIApplication()
      app.launchArguments = ["-mode", m]
      app.launch()
      sleep(2)
      func drag(_ a: CGFloat, _ b: CGFloat) {
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: a))
          .press(forDuration: 0.02, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: b)), withVelocity: 500, thenHoldForDuration: 0.3)
      }
      drag(0.75, 0.25); drag(0.75, 0.25); sleep(1)
      drag(0.35, 0.6); sleep(2)
      if m == "native" { drag(0.25, 0.8); sleep(2) }
      drag(0.75, 0.35); sleep(1)
      app.terminate()
    }
  }
}
