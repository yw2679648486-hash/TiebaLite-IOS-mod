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

func dumpAll(_ c: AnyClass) {
  var k: AnyClass? = c
  while let cls = k, cls != NSObject.self {
    var m: UInt32 = 0
    let name = NSStringFromClass(cls)
    if let ms = class_copyMethodList(cls, &m) { for j in 0..<Int(m) { log("ALL \(name) \(NSStringFromSelector(method_getName(ms[j])))") }; free(ms) }
    var n: UInt32 = 0
    if let iv = class_copyIvarList(cls, &n) { for j in 0..<Int(n) { log("IVAR \(name) \(ivar_getName(iv[j]).map { String(cString: $0) } ?? "")") }; free(iv) }
    k = class_getSuperclass(cls)
  }
}
func dumpMethods() {
  if let t = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.windows.first?.rootViewController as? TabVC }).first {
    if let p = t.provider() { dumpAll(type(of: p)) } else { log("NO PROVIDER") }
    for n in ["_UITabBarControllerVisualStyle"] { if let c = NSClassFromString(n) { dumpAll(c) } }
    if let v = (t.responds(to: NSSelectorFromString("_visualStyle")) ? t.perform(NSSelectorFromString("_visualStyle"))?.takeUnretainedValue() as? NSObject : nil) { dumpAll(type(of: v)) }
  }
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
  lazy var minimizer = TiebaTabBarMinimizer(controller: self)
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
    if probeMode.hasPrefix("final") { minimizer.policy = .followFinger; minimizer.attach(to: view) }
    CADisplayLink(target: self, selector: #selector(tick)).add(to: .main, forMode: .common)
  }
  func callExpand() {
    let sel = NSSelectorFromString("_setMinimized:")
    guard let m = class_getInstanceMethod(UITabBar.self, sel) else { log("NO SELECTOR"); return }
    typealias Fn = @convention(c) (AnyObject, Selector, Bool) -> Void
    unsafeBitCast(method_getImplementation(m), to: Fn.self)(tabBar, sel, false)
    log("CALLED")
  }
  func provider() -> NSObject? {
    let sel = NSSelectorFromString("_visualProvider")
    if tabBar.responds(to: sel) { return tabBar.perform(sel)?.takeUnretainedValue() as? NSObject }
    if let v = class_getInstanceVariable(UITabBar.self, "_visualProvider") { return object_getIvar(tabBar, v) as? NSObject }
    return nil
  }
  func callProvider() {
    let sel = NSSelectorFromString("setMinimized:")
    guard let p = provider() else { log("NO PROVIDER"); return }
    log("PROVIDER \(NSStringFromClass(type(of: p))) resp \(p.responds(to: sel))")
    guard let m = class_getInstanceMethod(type(of: p), sel) else { return }
    typealias Fn = @convention(c) (AnyObject, Selector, Bool) -> Void
    unsafeBitCast(method_getImplementation(m), to: Fn.self)(p, sel, false)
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
    if probeMode == "native" || probeMode.hasPrefix("final") { return }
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
    case "prov": callProvider()
    case "provAnim":
      UIView.animate(withDuration: 0.5, delay: 0, usingSpringWithDamping: 0.8, initialSpringVelocity: 0, options: [.allowUserInteraction, .beginFromCurrentState]) { self.callProvider() }
    case "select": let i = selectedIndex; selectedIndex = i
    case "scrollUpMode": tabBarMinimizeBehavior = .onScrollUp
    case "tap", "flick", "dump": break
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
    out.append("beh=\(tabBarMinimizeBehavior.rawValue)")
    let s = out.joined(separator: " ")
    if s != last { last = s; log("F " + s) }
  }
}

NSSetUncaughtExceptionHandler { e in log("EXC \(e.name.rawValue) \(e.reason ?? "")") }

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
