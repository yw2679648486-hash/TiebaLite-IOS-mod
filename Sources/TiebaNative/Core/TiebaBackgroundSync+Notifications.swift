import Foundation

/// 通知轮询：BGAppRefreshTask 工作体、未读计数读写、本地通知投递。
extension TiebaBackgroundSync {
  func performNotificationSync() async throws {
    let snapshot = TiebaBackgroundSnapshot.shared
    guard !snapshot.bduss.isEmpty else { return }
    // 与消息页共用同一份解析：此前这里读错了字段名，计数永远是 0，红点要点进消息页才出现。
    let uid = snapshot.uid
    let counts = try await TiebaMessageAPI.counts()
    guard uid == snapshot.uid else { return }
    let (reply, at, agree, total) = (counts.reply, counts.at, counts.agree, counts.total)

    let previous = loadLastCounts(uid: uid)
    if let previous {
      let newReply = reply - previous.reply
      let newAt = at - previous.at
      let newAgree = agree - previous.agree
      if total > previous.total {
        if newReply > 0 {
          sendNotification(
            "回复我的 (\(reply))",
            "你有 \(newReply) 条新回复",
            identifier: "msg_reply",
            deepLink: "tiebalite://notifications/0"
          )
        }
        if newAt > 0 {
          sendNotification(
            "提到我的 (\(at))",
            "有 \(newAt) 人@了你",
            identifier: "msg_at",
            deepLink: "tiebalite://notifications/1"
          )
        }
        if newAgree > 0 {
          sendNotification(
            "赞我的 (\(agree))",
            "有 \(newAgree) 人赞了你",
            identifier: "msg_agree",
            deepLink: "tiebalite://notifications/2"
          )
        }
      }
    }
    TiebaUnreadStore.publish(uid: uid)
  }

  func setNotificationCounts(uid: String, _ counts: TiebaNotificationCounts) {
    saveLastCounts(
      uid: uid, reply: counts.reply, at: counts.at, agree: counts.agree, total: counts.total)
  }

  func clearNotificationCounts(uid: String) {
    defaults.removeObject(forKey: lastCountsKey(uid))
  }

  private func loadLastCounts(uid: String) -> (reply: Int, at: Int, agree: Int, total: Int)? {
    guard let raw = defaults.string(forKey: lastCountsKey(uid)),
          let json = decodeJSON(raw) as? [String: Any]
    else {
      return nil
    }
    return (
      reply: int(json["reply"]),
      at: int(json["at"]),
      agree: int(json["agree"]),
      total: int(json["total"])
    )
  }

  private func saveLastCounts(uid: String, reply: Int, at: Int, agree: Int, total: Int) {
    saveJSON(
      ["reply": reply, "at": at, "agree": agree, "total": total],
      forKey: lastCountsKey(uid)
    )
  }

  /// 本地通知投递：轮询（回复/@/赞）与自动签到完成通知共用，跨文件调用故
  /// 保持 internal（原 private 只在单文件内可见）。
  /// silent = 偏好 signSilent（静默模式：横幅照常、不发声、不打断）。
  func sendNotification(
    _ title: String,
    _ body: String,
    identifier: String,
    deepLink: String? = nil,
    silent: Bool = false
  ) {
    TiebaNotificationCenter.shared.deliver(
      identifier: identifier,
      title: title,
      body: body,
      playSound: !silent,
      interruptionLevel: silent ? .passive : nil,
      dataType: "message",
      deepLink: deepLink
    )
  }
}
