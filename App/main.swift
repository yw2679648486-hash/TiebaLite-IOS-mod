import UIKit
import ObjectiveC

let probeMode = UserDefaults.standard.string(forKey: "mode") ?? "never"
let logURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("log-\(probeMode).txt")
FileManager.default.createFile(atPath: logURL.path, contents: nil)
let handle = try! FileHandle(forWritingTo: logURL)
let t0 = CACurrentMediaTime()
func log(_ s: String) {
  handle.write((String(format: "%.3f ", CACurrentMediaTime() - t0) + s + "\n").data(using: .utf8)!)
}

func dumpMethods() {
  var n: UInt32 = 0
  let words = ["inimiz", "ollaps", "xpand", "morph", "crollP", "crollI"]
  guard let image = class_getImageName(UITabBar.self), let names = objc_copyClassNamesForImage(image, &n) else { return }
  for i in 0..<Int(n) {
    let name = String(cString: names[i])
    let tab = name.contains("TabBar") || name.contains("TabContainer")
    guard tab || name.hasPrefix("UI") || name.hasPrefix("_UI") else { continue }
    if tab { log("CLASS \(name)") }
    var m: UInt32 = 0
    guard let c = objc_getClass(names[i]) as? AnyClass, let ms = class_copyMethodList(c, &m) else { continue }
    for j in 0..<Int(m) {
      let s = NSStringFromSelector(method_getName(ms[j]))
      if s.contains("inimiz") || (tab && words.contains(where: s.contains)) { log("  \(name) \(s) \(String(cString: method_getTypeEncoding(ms[j])!))") }
    }
    free(ms)
  }
}

final class ListVC: UITableViewController {
  override func tableView(_ t: UITableView, numberOfRowsInSection s: Int) -> Int { 200 }
  override func tableView(_ t: UITableView, cellForRowAt i: IndexPath) -> UITableViewCell {
    let c = UITableViewCell(); c.textLabel?.text = "row \(i.row)"; return c
  }
}

final class TabVC: UITabBarController {
  var last = ""
  lazy var obs = TiebaFingerDirectionObserver { [weak self] down in
    log("DIR \(down ? "down" : "up")"); self?.turn(down)
  }
  override func viewDidLoad() {
    super.viewDidLoad()
    viewControllers = ["house", "bell", "person", "star"].map { n in
      let v = ListVC(); v.title = n
      v.tabBarItem = UITabBarItem(title: n, image: UIImage(systemName: n), tag: 0)
      return UINavigationController(rootViewController: v)
    }
    tabBarMinimizeBehavior = .onScrollDown
    obs.attach(to: view)
    CADisplayLink(target: self, selector: #selector(tick)).add(to: .main, forMode: .common)
  }
  func callExpand() {
    let sel = NSSelectorFromString("_setMinimized:")
    guard let m = class_getInstanceMethod(UITabBar.self, sel) else { log("NO SELECTOR"); return }
    typealias Fn = @convention(c) (AnyObject, Selector, Bool) -> Void
    unsafeBitCast(method_getImplementation(m), to: Fn.self)(tabBar, sel, false)
    log("CALLED")
  }
  func wide(_ v: UIView, _ out: inout [String]) {
    let n = NSStringFromClass(type(of: v))
    if v is UITableView { return }
    if ["orph", "eparent", "Portal", "GlassCont", "Platter"].contains(where: n.contains) {
      let l = v.layer.presentation() ?? v.layer
      let f = l.superlayer.map { $0.convert(l.frame, to: nil) } ?? l.frame
      out.append(String(format: "%@(%.0f,%.0f,%.0f,%.0f%@)", String(n.suffix(26)), f.minX, f.minY, f.width, f.height, v.isHidden ? " H" : ""))
    }
    v.subviews.forEach { wide($0, &out) }
  }
  func turn(_ down: Bool) {
    if probeMode == "native" { return }
    if !down { tabBarMinimizeBehavior = .onScrollDown; return }
    switch probeMode {
    case "automatic": tabBarMinimizeBehavior = .automatic
    case "animOnly":
      UIView.animate(withDuration: 0.5, delay: 0, usingSpringWithDamping: 0.8, initialSpringVelocity: 0, options: [.allowUserInteraction, .beginFromCurrentState]) { self.tabBarMinimizeBehavior = .never }
    case "animLayout":
      UIView.animate(withDuration: 0.5, delay: 0, usingSpringWithDamping: 0.8, initialSpringVelocity: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
        self.tabBarMinimizeBehavior = .never
        self.view.setNeedsLayout(); self.tabBar.setNeedsLayout()
        self.view.layoutIfNeeded(); self.tabBar.layoutIfNeeded()
      }
    case "setMin": callExpand()
    case "setMinAnim":
      UIView.animate(withDuration: 0.5, delay: 0, usingSpringWithDamping: 0.8, initialSpringVelocity: 0, options: [.allowUserInteraction, .beginFromCurrentState]) { self.callExpand() }
    case "setMinThenNever": callExpand(); tabBarMinimizeBehavior = .never
    default: tabBarMinimizeBehavior = .never
    }
  }
  func collect(_ v: UIView, _ d: Int, _ out: inout [String]) {
    let l = v.layer.presentation() ?? v.layer
    let f = l.frame
    let ks = (v.layer.animationKeys() ?? []).map { k in "\(k)/" + String(format: "%.2f", v.layer.animation(forKey: k)?.duration ?? 0) }.joined(separator: ",")
    var extra: String = v.isHidden ? " H" : ""
    if !ks.isEmpty { extra += " <\(ks)>" }
    out.append(String(format: "%d:%@(%.0f,%.0f,%.0f,%.0f a%.2f%@)", d, String(NSStringFromClass(type(of: v)).suffix(26)), f.minX, f.minY, f.width, f.height, l.opacity, extra))
    if d < 4 { v.subviews.forEach { collect($0, d + 1, &out) } }
  }
  @objc func tick() {
    var out: [String] = []
    collect(tabBar, 0, &out)
    if let w = view.window { out.append("WIDE"); wide(w, &out) }
    if tabBar.responds(to: NSSelectorFromString("_isMinimized")) { out.append("min=\(tabBar.value(forKey: "_isMinimized") ?? "?")") }
    let s = out.joined(separator: " ")
    if s != last { last = s; log("F " + s) }
  }
}

final class AppDel: UIResponder, UIApplicationDelegate {
  var window: UIWindow?
  func application(_ a: UIApplication, didFinishLaunchingWithOptions o: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
    window = UIWindow(frame: UIScreen.main.bounds)
    window?.rootViewController = TabVC(); window?.makeKeyAndVisible()
    log("iOS \(UIDevice.current.systemVersion) mode \(probeMode)")
    if probeMode == "dump" { DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { dumpMethods(); log("DUMP END") } }
    return true
  }
}
UIApplicationMain(CommandLine.argc, CommandLine.unsafeArgv, nil, NSStringFromClass(AppDel.self))
