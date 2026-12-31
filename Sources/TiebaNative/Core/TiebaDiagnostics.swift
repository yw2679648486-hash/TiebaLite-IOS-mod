// TiebaDiagnostics —— 本机诊断记录（fork 新增）。
//
// 记什么：
//   · 崩溃：致命信号和未捕获异常的调用栈；系统（MetricKit）事后给的崩溃/卡死报告
//   · 异常退出：上次在前台时进程突然没了（含被系统强制结束、没留下调用栈的情况）
//   · 主线程卡顿、内存告警、发热档位、打开过的页面、各接口的次数/耗时/失败/流量
// 不记什么：账号、凭据、搜索词、帖子内容、请求参数。只存本机，由用户自己导出。
//
// 开销：没有定时器，也不轮询。日志只在事件发生时在后台队列追加一行；请求统计是锁内
// 几次加法；卡顿检测是 RunLoop 观察者里一次取时间。
import Darwin
import Foundation
import MachO
import MetricKit
import UIKit
import os

// MARK: - 崩溃现场（信号处理函数只能碰这两个预先备好的全局量）

nonisolated(unsafe) private var tiebaCrashFD: Int32 = -1
nonisolated(unsafe) private var tiebaCrashFrames: UnsafeMutablePointer<UnsafeMutableRawPointer?>?
private let tiebaCrashFrameLimit: Int32 = 96

/// 写完就返回：默认处理已恢复，返回后系统照常结束进程并生成它自己的报告。
private func tiebaCrashSignalHandler(_ number: Int32) {
  // 必须手动恢复：SA_RESETHAND 对 SIGTRAP/SIGILL 无效，不恢复会反复进来、进程不退出。
  signal(number, SIG_DFL)
  guard tiebaCrashFD >= 0, let frames = tiebaCrashFrames else { return }
  // 万一取调用栈时死锁，3 秒后由系统结束，不会变成卡死。
  alarm(3)
  var line: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) = (
    83, 73, 71, 32,
    48 &+ UInt8(truncatingIfNeeded: number / 10), 48 &+ UInt8(truncatingIfNeeded: number % 10), 10
  )
  _ = write(tiebaCrashFD, &line, 7)
  let count = backtrace(frames, tiebaCrashFrameLimit)
  backtrace_symbols_fd(frames, count, tiebaCrashFD)
  tiebaCrashFD = -1
}

/// 系统报告的接收方：崩溃/卡死报告在下次启动时送达，耗电等汇总每天一份。
private final class TiebaMetricReceiver: NSObject, MXMetricManagerSubscriber, Sendable {
  func didReceive(_ payloads: [MXDiagnosticPayload]) {
    for payload in payloads {
      TiebaDiagnostics.store(report: payload.jsonRepresentation(), prefix: "system-crash", keep: 5)
    }
  }

  func didReceive(_ payloads: [MXMetricPayload]) {
    for payload in payloads {
      TiebaDiagnostics.store(report: payload.jsonRepresentation(), prefix: "system-daily", keep: 3)
    }
  }
}

nonisolated enum TiebaDiagnostics {
  struct Endpoint: Sendable {
    var count = 0
    var failures = 0
    var cancelled = 0
    var totalMs = 0
    var maxMs = 0
    var bytes = 0
  }

  private struct State: Sendable {
    var logFD: Int32 = -1
    var endpoints: [String: Endpoint] = [:]
    var hangs = 0
    var longestHangMs = 0
    var page = "启动"
    var foreground = false
    /// 上次是在前台突然退出的。
    var abnormalExit = false
    /// 本次启动时归档了上次的崩溃现场。
    var newCrash = false
  }

  private static let state = TiebaMutex(State())
  private static let queue = DispatchQueue(label: "com.tiebalite.diagnostics", qos: .utility)
  private static let phaseKey = "tiebalite.diagnostics.phase"
  private static let hangThreshold: CFTimeInterval = 0.5
  private static let receiver = TiebaMetricReceiver()

  static let modVersion = (Bundle.main.object(forInfoDictionaryKey: "TiebaLiteModVersion") as? String) ?? "?"

  private static let directory: URL = {
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
      ?? FileManager.default.temporaryDirectory
    return base.appendingPathComponent("Diagnostics", isDirectory: true)
  }()
  private static var logURL: URL { directory.appendingPathComponent("log.txt") }
  private static var oldLogURL: URL { directory.appendingPathComponent("log-old.txt") }
  private static var liveCrashURL: URL { directory.appendingPathComponent("crash-live.txt") }

  // MARK: - 安装

  /// 启动最早一步调用：之后任何位置崩溃都能留下调用栈。
  static func install() {
    guard state.withLock({ $0.logFD }) < 0 else { return }
    let files = FileManager.default
    try? files.createDirectory(at: directory, withIntermediateDirectories: true)
    keepPreviousCrash()
    let size = (try? files.attributesOfItem(atPath: logURL.path)[.size] as? Int) ?? 0
    if size > 200_000 {
      try? files.removeItem(at: oldLogURL)
      try? files.moveItem(at: logURL, to: oldLogURL)
    }
    let fd = open(logURL.path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
    state.withLock { $0.logFD = fd }
    installCrashHandlers()
    // 基址用来把崩溃地址对回源码：每次启动都不同。
    let base = String(UInt(bitPattern: _dyld_get_image_header(0)), radix: 16)
    log("—— 启动 v\(modVersion) \(ProcessInfo.processInfo.operatingSystemVersionString) 基址 0x\(base)")
    MXMetricManager.shared.add(receiver)
  }

  /// 首个界面建立时调用（后台唤起不算，否则被系统正常回收会误判成异常退出）。
  @MainActor
  static func beginForegroundSession() {
    let defaults = UserDefaults.standard
    let previous = defaults.string(forKey: phaseKey) ?? ""
    if previous == "launching" || previous == "active" {
      state.withLock { $0.abnormalExit = true }
      log("上次异常退出，当时阶段：\(previous == "launching" ? "启动中" : "使用中")")
    }
    if UIApplication.shared.applicationState != .background { defaults.set("launching", forKey: phaseKey) }
    installHangObserver()
    let center = NotificationCenter.default
    center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: nil) { _ in
      setForeground(false)
    }
    center.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil) { _ in
      log("内存告警，剩余可用 \(availableMemoryMB())MB，页面 \(state.withLock { $0.page })")
    }
    center.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: nil) { _ in
      log("发热档位 \(thermalName())")
    }
  }

  static func setForeground(_ foreground: Bool) {
    UserDefaults.standard.set(foreground ? "active" : "inactive", forKey: phaseKey)
    state.withLock { $0.foreground = foreground }
    if foreground { log("进入前台，剩余可用内存 \(availableMemoryMB())MB，发热 \(thermalName())") }
  }

  static func didEnterBackground() {
    log("进入后台\n" + requestSummary(limit: 6))
  }

  // MARK: - 记录

  static func log(_ text: String) {
    let date = Date()
    queue.async {
      let fd = state.withLock { $0.logFD }
      guard fd >= 0 else { return }
      let stamp = date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true, timeZone: .current))
      let bytes = Array("\(stamp) \(text)\n".utf8)
      _ = write(fd, bytes, bytes.count)
    }
  }

  static func page(_ name: String) {
    state.withLock { $0.page = name }
    log("页面 \(name)")
  }

  /// 帖子类页面带编号（复现问题要用），其余只记页面名。
  static func page(_ route: TiebaRoute) {
    switch route {
    case .thread(let id, let postId, _, _):
      page("thread/\(id) post=\(postId ?? "-")")
    case .subposts(let threadId, let postId, _, _, _, _, _, let focusId):
      page("subposts/\(threadId) post=\(postId) focus=\(focusId ?? "-")")
    default:
      page(route.name)
    }
  }

  static func request(path: String, startedAt: UInt64, bytes: Int, error: Error?) {
    let ms = Int((DispatchTime.now().uptimeNanoseconds &- startedAt) / 1_000_000)
    var cancelled = false
    if let client = error as? TiebaClientError, case .cancelled = client { cancelled = true }
    state.withLock {
      var item = $0.endpoints[path] ?? Endpoint()
      item.count += 1
      item.bytes += bytes
      if cancelled {
        item.cancelled += 1
      } else {
        if error != nil { item.failures += 1 }
        item.totalMs += ms
        item.maxMs = max(item.maxMs, ms)
      }
      $0.endpoints[path] = item
    }
    if let error, !cancelled {
      let detail = error as NSError
      log("请求失败 \(path) \(ms)ms \(detail.domain) \(detail.code)")
    }
  }

  // MARK: - 卡顿

  @MainActor private static var hangObserver: CFRunLoopObserver?

  /// 主线程两次检查点之间的工作超过 0.5 秒就记一条；休眠时间不算。
  @MainActor
  private static func installHangObserver() {
    guard hangObserver == nil else { return }
    var last = CACurrentMediaTime()
    var sleeping = false
    let activities: CFRunLoopActivity = [.beforeTimers, .beforeSources, .beforeWaiting, .afterWaiting]
    let observer = CFRunLoopObserverCreateWithHandler(nil, activities.rawValue, true, .max) { _, activity in
      let now = CACurrentMediaTime()
      let spent = now - last
      let wasSleeping = sleeping
      last = now
      sleeping = activity == .beforeWaiting
      guard spent > hangThreshold, !wasSleeping else { return }
      noteHang(ms: Int(spent * 1000))
    }
    hangObserver = observer
    CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
  }

  private static func noteHang(ms: Int) {
    let page = state.withLock { state -> String? in
      // 不在前台时进程会被挂起，时间不可信。
      guard state.foreground else { return nil }
      state.hangs += 1
      state.longestHangMs = max(state.longestHangMs, ms)
      return state.page
    }
    if let page { log("卡顿 \(ms)ms，页面 \(page)") }
  }

  // MARK: - 崩溃

  private static func installCrashHandlers() {
    let fd = open(liveCrashURL.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
    guard fd >= 0 else { return }
    let frames = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: Int(tiebaCrashFrameLimit))
    frames.initialize(repeating: nil, count: Int(tiebaCrashFrameLimit))
    // 先取一次：首次调用会加载符号库，不能留到崩溃时才做。
    _ = backtrace(frames, tiebaCrashFrameLimit)
    tiebaCrashFrames = frames
    tiebaCrashFD = fd
    NSSetUncaughtExceptionHandler { exception in
      let text = "EXC \(exception.name.rawValue): \(exception.reason ?? "")\n"
        + exception.callStackSymbols.joined(separator: "\n") + "\n"
      let bytes = Array(text.utf8)
      _ = write(tiebaCrashFD, bytes, bytes.count)
    }
    for number in [SIGABRT, SIGTRAP, SIGSEGV, SIGBUS, SIGILL, SIGFPE] {
      var action = sigaction()
      action.__sigaction_u.__sa_handler = tiebaCrashSignalHandler
      action.sa_flags = Int32(SA_RESETHAND)
      sigaction(number, &action, nil)
    }
  }

  /// 上次的现场文件非空就是崩过：改名留档；当时的版本和基址在日志里那次启动的首行。
  private static func keepPreviousCrash() {
    guard let body = try? Data(contentsOf: liveCrashURL), !body.isEmpty else { return }
    store(report: body, prefix: "crash", keep: 5, fileExtension: "txt")
    state.withLock { $0.newCrash = true }
    log("上次崩溃已存档")
  }

  static func store(report: Data, prefix: String, keep: Int, fileExtension: String = "json") {
    let files = FileManager.default
    try? files.createDirectory(at: directory, withIntermediateDirectories: true)
    let name = "\(prefix)-\(Int(Date().timeIntervalSince1970 * 1000)).\(fileExtension)"
    try? report.write(to: directory.appendingPathComponent(name), options: .atomic)
    for old in reports(prefix: prefix).dropLast(keep) { try? files.removeItem(at: old) }
  }

  private static func reports(prefix: String) -> [URL] {
    let all = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
    return all.filter { $0.lastPathComponent.hasPrefix(prefix + "-1") }
      .sorted { $0.lastPathComponent < $1.lastPathComponent }
  }

  // MARK: - 展示与导出

  static var crashCount: Int { reports(prefix: "crash").count + reports(prefix: "system-crash").count }
  static var hasNewCrash: Bool { state.withLock { $0.newCrash } }

  static func summary() -> String {
    let now = state.withLock { $0 }
    let calls = now.endpoints.values.reduce(0) { $0 + $1.count }
    let failed = now.endpoints.values.reduce(0) { $0 + $1.failures }
    let bytes = now.endpoints.values.reduce(0) { $0 + $1.bytes }
    return "崩溃记录 \(crashCount) 份，上次\(now.abnormalExit ? "异常" : "正常")退出\n"
      + "本次启动：卡顿 \(now.hangs) 次（最长 \(now.longestHangMs) 毫秒），"
      + "请求 \(calls) 次（失败 \(failed)），数据 \(bytes / 1024) KB"
  }

  private static func requestSummary(limit: Int) -> String {
    let items = state.withLock { $0.endpoints }.sorted { $0.value.totalMs > $1.value.totalMs }
    return items.prefix(limit).map { path, item in
      let done = max(item.count - item.cancelled, 1)
      return "  \(path) 次数\(item.count) 失败\(item.failures) 取消\(item.cancelled) "
        + "平均\(item.totalMs / done)ms 最长\(item.maxMs)ms \(item.bytes / 1024)KB"
    }.joined(separator: "\n")
  }

  /// 拼成一份文本放进临时目录，交给系统分享面板。
  static func export() async -> URL? {
    await withCheckedContinuation { continuation in
      queue.async { continuation.resume(returning: writeExport()) }
    }
  }

  private static func writeExport() -> URL? {
    var system = utsname()
    uname(&system)
    let model = withUnsafeBytes(of: &system.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    var text = "贴吧Lite 诊断记录\n版本 v\(modVersion)  机型 \(model)  "
      + "系统 \(ProcessInfo.processInfo.operatingSystemVersionString)\n"
      + "低电量模式 \(ProcessInfo.processInfo.isLowPowerModeEnabled ? "开" : "关")  发热 \(thermalName())  "
      + "剩余可用内存 \(availableMemoryMB())MB\n\n\(summary())\n\n== 本次启动各接口 ==\n\(requestSummary(limit: 60))\n"
    let logs = [oldLogURL, logURL]
    let files = reports(prefix: "crash") + reports(prefix: "system-crash") + logs + reports(prefix: "system-daily")
    for url in files {
      guard let data = try? Data(contentsOf: url) else { continue }
      text += "\n== \(url.lastPathComponent) ==\n" + String(decoding: data, as: UTF8.self) + "\n"
    }
    let target = FileManager.default.temporaryDirectory
      .appendingPathComponent("贴吧Lite诊断-v\(modVersion)-\(Int(Date().timeIntervalSince1970)).txt")
    do {
      try Data(text.utf8).write(to: target, options: .atomic)
      return target
    } catch {
      return nil
    }
  }

  static func clear() {
    queue.sync {
      let old = reports(prefix: "crash") + reports(prefix: "system-crash") + reports(prefix: "system-daily")
      for url in old + [oldLogURL] { try? FileManager.default.removeItem(at: url) }
      let fd = state.withLock { state -> Int32 in
        state.abnormalExit = false
        state.hangs = 0
        state.longestHangMs = 0
        state.endpoints = [:]
        return state.logFD
      }
      if fd >= 0 { ftruncate(fd, 0) }
    }
  }

  private static func availableMemoryMB() -> Int { Int(os_proc_available_memory() / 1_048_576) }

  private static func thermalName() -> String {
    switch ProcessInfo.processInfo.thermalState {
    case .nominal: return "正常"
    case .fair: return "微热"
    case .serious: return "较热"
    case .critical: return "过热"
    @unknown default: return "未知"
    }
  }
}
