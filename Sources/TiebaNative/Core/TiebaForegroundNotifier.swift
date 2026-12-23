import Foundation
import UIKit
import UserNotifications
import os

/// 前台消息轮询（旧实现轮询器的原生等价物）。
///
/// 工作体直接复用 TiebaBackgroundSync.performNotificationSync()——与
/// BGAppRefreshTask 走同一份逻辑、同一份 uid 基线，这里只补「回前台触发一次」
/// 与「前台每 2 分钟补查一次」两层；切到后台后由系统后台任务负责（BGTask）。
@MainActor
final class TiebaForegroundNotifier {
  static let shared = TiebaForegroundNotifier()
  private static let log = Logger(subsystem: "com.tiebalite.app", category: "notifier")

  private var started = false
  private var polling = false
  /// 频繁切回 App 时至少隔 60 秒才再查一次未读。
  private var lastPollAt: TimeInterval = -.infinity
  /// 上次轮询所属 uid：登出后 TiebaSession 已清空快照，只有这里还知道该清谁的基线。
  private var lastKnownUid = ""
  private static let interval: TimeInterval = 120
  private var nextPoll: Task<Void, Never>?
  private var sessionObserver: NSObjectProtocol?

  private init() {}

  func start() {
    guard !started else { return }
    started = true
    sessionObserver = NotificationCenter.default.addObserver(
      forName: TiebaSession.didChangeNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.syncBackgroundRegistration() }
    }
    // 先显示上次的未读数，不等网络。
    TiebaUnreadStore.showTabBadge(
      TiebaUnreadStore.ledger(uid: TiebaBackgroundSnapshot.shared.uid).unread.total)
    if UIApplication.shared.applicationState == .active {
      poll()
    }
  }

  /// sceneDidBecomeActive 转发（AppDelegate → TiebaAppBootstrap）。start() 尚未
  /// 跑完时交给 start() 的 active 分支补首次轮询，避免冷启动双发。
  func handleDidBecomeActive() {
    guard started, ProcessInfo.processInfo.systemUptime - lastPollAt >= 60 else { return }
    poll()
  }

  private func syncBackgroundRegistration() {
    guard TiebaSession.isLoggedIn else {
      TiebaBackgroundSync.shared.cancelNotificationSync()
      // 旧实现的 clearNotificationBaseline(previousUid)：清基线，重新登录后
      // 登出期间的增量才会再提醒一次（同 uid 再登录时基线不会残留）。
      if !lastKnownUid.isEmpty {
        TiebaBackgroundSync.shared.clearNotificationCounts(uid: lastKnownUid)
        lastKnownUid = ""
      }
      TiebaAppHooks.setTabBadge(index: TiebaTabIndex.notifications, text: "")
      Task { await TiebaNotificationCenter.shared.setBadge(0) }
      return
    }
    // 角标不依赖通知权限，登录后直接查。
    poll()
    Task {
      let status = await TiebaNotificationCenter.shared.permissionStatus()
      guard Self.allowsDelivery(status) else { return }
      try? TiebaBackgroundSync.shared.registerNotificationPoll(minutes: Self.preferredBackgroundMinutes)
    }
  }

  /// 授权状态 → 是否允许投递（granted/provisional/ephemeral 同判）。
  /// nonisolated：启动延迟段（非主 actor）也要用它决定后台注册去留。
  nonisolated static func allowsDelivery(_ status: UNAuthorizationStatus) -> Bool {
    status == .authorized || status == .provisional || status == .ephemeral
  }

  /// 后台 BGTask 间隔 = 偏好 notificationPollMinutes（设置页 30/60/120，坏值 30）。
  nonisolated static var preferredBackgroundMinutes: Double {
    let raw = TiebaPreferences.number("notificationPollMinutes", default: 30)
    return raw == 60 || raw == 120 ? raw : 30
  }

  private func poll() {
    guard !polling, UIApplication.shared.applicationState == .active else { return }
    polling = true
    let uid = TiebaBackgroundSnapshot.shared.uid
    if !uid.isEmpty { lastKnownUid = uid }
    Task { @MainActor in
      defer {
        self.polling = false
        self.scheduleNextPoll()
      }
      do {
        try await TiebaBackgroundSync.shared.performNotificationSync()
      } catch {
        Self.log.error("foreground poll failed: \(String(describing: error), privacy: .public)")
        return
      }
      self.lastPollAt = ProcessInfo.processInfo.systemUptime
    }
  }

  /// 停留在前台时继续补查；退到后台后 poll() 自己会跳过，回前台再接上。
  private func scheduleNextPoll() {
    nextPoll?.cancel()
    guard TiebaSession.isLoggedIn else { return }
    nextPoll = Task { @MainActor [weak self] in
      do { try await Task.sleep(for: .seconds(Self.interval)) } catch { return }
      self?.poll()
    }
  }
}
