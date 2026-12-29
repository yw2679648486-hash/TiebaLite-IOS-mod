// TiebaNotificationsViewController 的 数据（登录态/计数） 分片（由 TiebaNotificationsViewController.swift 逐字拆出，行为与原实现完全一致）。
// 拆分纪律：只搬方法；跨文件访问的 private 成员已放宽为 internal。
import UIKit

extension TiebaNotificationsViewController {

  // MARK: - 登录态与计数

  func applyLoginState() {
    pages.forEach { $0.resetAccountIfNeeded() }
    let loggedIn = TiebaUserAPI.isLoggedIn
    stateView.isHidden = loggedIn
    // 分段已进 titleView：未登录时隐藏它（栏中间留空），登录后自动回来。
    segmented.isHidden = !loggedIn
    updateSegmentDots()
    container.isHidden = !loggedIn
    guard loggedIn else {
      var buttons: [TiebaStateButton] = []
      stateView.showsSpinner = false
      stateView.imageName = "bell.slash"
      stateView.text = "请先登录"
      stateView.secondaryText = "登录后查看消息通知"
      buttons.append(
        TiebaStateButton(raw: [
          "id": "login",
          "title": "登录百度账号",
          "style": "glassProminent",
          "icon": "person.crop.circle.badge.checkmark",
          "capsule": true,
        ])
      )
      stateView.buttons = buttons
      return
    }
    if current == nil {
      pager.setViewControllers(
        [pages[activeIndex]] as [UIViewController], direction: .forward, animated: false)
      current = pages[activeIndex]
    }
    // 登录态会影响右栏（私信入口）→ 让宿主重新落地一次原生屏幕壳。
    (parent as? TiebaRouteHostViewController)?.syncNativeScreenChrome()
  }

  /// 哪一类有未读，就在哪个分段标题旁点红点。
  func updateSegmentDots() {
    let unread = TiebaUnreadStore.ledger(uid: TiebaBackgroundSnapshot.shared.uid).unread
    segmented.dottedSegments = Set(
      TiebaMessageTab.allCases.enumerated().filter { unread[$0.element] > 0 }.map(\.offset)
    )
  }

  /// 分页器给回来的是 UIViewController；区分「是不是同一页实例」而不引入强 cast。
  func isSamePage(_ lhs: UIViewController?, _ rhs: UIViewController?) -> Bool {
    guard let lhs, let rhs else { return false }
    return lhs === rhs
  }

  func reloadCurrent() {
    current?.refreshFromReselect()
  }


  /// 聚焦刷新未读计数（失败保留原数字）。
  func refreshCounts() {
    guard TiebaUserAPI.isLoggedIn, !countsInFlight else { return }
    let owner = TiebaBackgroundSnapshot.shared.uid
    countsInFlight = true
    Task { @MainActor in
      defer { countsInFlight = false }
      guard (try? await TiebaMessageAPI.counts()) != nil else { return }
      guard owner == TiebaBackgroundSnapshot.shared.uid else { return }
      TiebaUnreadStore.publish(uid: owner)
      refreshUnreadPage()
    }
  }

  private var activeTab: TiebaMessageTab { TiebaMessageTab.allCases[activeIndex] }

  /// 当前分段还有未读就补拉；拉到以后由 pageDidLoad 消掉这一段的红点。
  func refreshUnreadPage() {
    guard TiebaUserAPI.isLoggedIn, view.window != nil else { return }
    let unread = TiebaUnreadStore.ledger(uid: TiebaBackgroundSnapshot.shared.uid).unread
    if unread[activeTab] > 0 { current?.refreshForUnread() }
  }

  /// 只有正显示在屏幕上的分段才算看过。
  func pageDidLoad(_ page: TiebaMessagePage?) {
    guard let page, isSamePage(page, current), view.window != nil else { return }
    let uid = TiebaBackgroundSnapshot.shared.uid
    let tab = activeTab
    TiebaUnreadStore.update(uid: uid) { $0.markRead([tab]) }
    TiebaUnreadStore.publish(uid: uid)
    TiebaNotificationCenter.shared.cancel(identifier: "msg_\(tab.rawValue)")
    // 服务端可能随列表请求清零：立即重取一次，免得之后的新消息被旧基线抵掉。
    refreshCounts()
  }

  /// 一键清除：三类未读、行内未读点、桌面角标和已弹出的通知。
  func clearUnread() {
    guard TiebaUserAPI.isLoggedIn else { return }
    let uid = TiebaBackgroundSnapshot.shared.uid
    let now = Date().timeIntervalSince1970 * 1000
    TiebaUnreadStore.update(uid: uid) { $0.clearAll(at: now) }
    TiebaUnreadStore.publish(uid: uid)
    pages.forEach { $0.markAllRead() }
    for tab in TiebaMessageTab.allCases {
      TiebaNotificationCenter.shared.cancel(identifier: "msg_\(tab.rawValue)")
    }
    TiebaSceneHaptics.fire("toggle")
    TiebaStatusPill.shared.show(message: "已清除全部未读", style: .info)
    // 本机记录的计数可能已过时，取一次最新的再清。
    Task { @MainActor in
      guard (try? await TiebaMessageAPI.counts()) != nil,
            uid == TiebaBackgroundSnapshot.shared.uid else { return }
      TiebaUnreadStore.update(uid: uid) { $0.clearAll(at: now) }
      TiebaUnreadStore.publish(uid: uid)
    }
  }
}
