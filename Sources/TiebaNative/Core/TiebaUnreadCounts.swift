// 未读数（fork 新增）：接口返回的计数减去本机已读的部分，就是红点该显示的数字。
// 前台轮询、后台任务、消息页和「一键清除」都从这里取数，避免各算各的。
import Foundation

struct TiebaNotificationCounts: Equatable, Sendable {
  var reply = 0
  var at = 0
  var agree = 0
  var total: Int { reply + at + agree }

  static let zero = TiebaNotificationCounts()

  subscript(tab: TiebaMessageTab) -> Int {
    get {
      switch tab {
      case .reply: return reply
      case .at: return at
      case .agree: return agree
      }
    }
    set {
      switch tab {
      case .reply: reply = newValue
      case .at: at = newValue
      case .agree: agree = newValue
      }
    }
  }
}

/// 单个账号的未读账本。
struct TiebaUnreadLedger: Codable, Equatable, Sendable {
  /// 接口最近一次返回的计数。
  private var server: [String: Int] = [:]
  /// 其中已在本机看过或清除的部分。
  private var read: [String: Int] = [:]
  /// 一键清除的时间（毫秒）：此前的消息不再显示未读点。
  private(set) var clearedAt: Double = 0

  init() {}

  var unread: TiebaNotificationCounts {
    var counts = TiebaNotificationCounts()
    for tab in TiebaMessageTab.allCases {
      counts[tab] = max((server[tab.rawValue] ?? 0) - (read[tab.rawValue] ?? 0), 0)
    }
    return counts
  }

  mutating func record(_ counts: TiebaNotificationCounts) {
    for tab in TiebaMessageTab.allCases {
      let key = tab.rawValue
      // 计数变小说明服务端已清零重计，剩下的都是新消息。
      if counts[tab] < (read[key] ?? 0) { read[key] = 0 }
      server[key] = counts[tab]
    }
  }

  mutating func markRead(_ tabs: [TiebaMessageTab]) {
    for tab in tabs { read[tab.rawValue] = server[tab.rawValue] ?? 0 }
  }

  mutating func clearAll(at time: Double) {
    markRead(TiebaMessageTab.allCases)
    clearedAt = max(clearedAt, time)
  }
}

nonisolated enum TiebaUnreadStore {
  /// 未读数有更新（消息页的分段红点据此刷新）。
  static let didChange = Notification.Name("tiebalite.unread.didChange")

  private static let lock = TiebaMutex<Void>(())

  private static func key(_ uid: String) -> String { "tiebalite.native.unread.\(uid)" }

  static func ledger(uid: String) -> TiebaUnreadLedger {
    guard let data = UserDefaults.standard.data(forKey: key(uid)),
          let ledger = try? JSONDecoder().decode(TiebaUnreadLedger.self, from: data)
    else { return TiebaUnreadLedger() }
    return ledger
  }

  @discardableResult
  static func update(
    uid: String, _ change: (inout TiebaUnreadLedger) -> Void
  ) -> TiebaNotificationCounts {
    guard !uid.isEmpty else { return .zero }
    return lock.withLock { _ in
      let old = ledger(uid: uid)
      var updated = old
      change(&updated)
      if updated != old, let data = try? JSONEncoder().encode(updated) {
        UserDefaults.standard.set(data, forKey: key(uid))
      }
      return updated.unread
    }
  }

  /// 把当前未读数写到底栏、桌面图标和后台任务的通知基线。
  static func publish(uid: String) {
    guard !uid.isEmpty, uid == TiebaBackgroundSnapshot.shared.uid else { return }
    let counts = ledger(uid: uid).unread
    TiebaBackgroundSync.shared.setNotificationCounts(uid: uid, counts)
    showTabBadge(counts.total)
    NotificationCenter.default.post(name: didChange, object: nil)
    Task { await TiebaNotificationCenter.shared.setBadge(counts.total) }
  }

  static func showTabBadge(_ total: Int) {
    TiebaAppHooks.setTabBadge(
      index: TiebaTabIndex.notifications,
      text: total > 99 ? "99+" : (total > 0 ? String(total) : "")
    )
  }
}
