// 删除自己发的帖子（fork 新增）：长按菜单 →「确定删除？」弹窗 → 提交 → 通知各页面移除。
import UIKit

@MainActor
enum TiebaThreadDeletion {
  /// 删除成功后广播，userInfo["threadId"] = 帖子编号。
  static let didDelete = Notification.Name("TiebaThreadDidDelete")

  struct Target {
    var threadId: String
    var forumId: String
    var forumName: String
    var title: String
    /// 列表给的作者不一定是楼主（如动态流里的回复卡）时，提交前先核对楼主。
    /// 吧务账号有权删别人的帖子，不能靠服务端拦。
    var verifiesAuthor = false
  }

  private enum Failure: LocalizedError {
    case notMine, accountChanged, missingForum
    var errorDescription: String? {
      switch self {
      case .notMine: return "这不是你发的帖子，没有删除"
      case .accountChanged: return "账号已切换，没有删除"
      case .missingForum: return "没有取到帖子所在的吧，没有删除"
      }
    }
  }

  private static var running: Set<String> = []

  static func threadId(from note: Notification) -> String? {
    note.userInfo?["threadId"] as? String
  }

  static func confirm(_ target: Target, from presenter: UIViewController) {
    let uid = TiebaBackgroundSnapshot.shared.uid
    guard !target.threadId.isEmpty, !uid.isEmpty, !running.contains(target.threadId) else { return }
    let title = target.title.trimmingCharacters(in: .whitespacesAndNewlines)
    let short = title.count > 30 ? String(title.prefix(30)) + "…" : title
    let name = title.isEmpty ? "这个帖子" : "「\(short)」"
    let alert = UIAlertController(
      title: "删除帖子",
      message: "确定要删除\(name)吗？删除后无法在本软件里恢复。",
      preferredStyle: .alert
    )
    alert.addAction(UIAlertAction(title: "取消", style: .cancel))
    alert.addAction(UIAlertAction(title: "删除", style: .destructive) { _ in
      submit(target, uid: uid)
    })
    presenter.present(alert, animated: true)
  }

  private static func submit(_ target: Target, uid: String) {
    guard running.insert(target.threadId).inserted else { return }
    TiebaStatusPill.shared.show(message: "正在删除…", style: .info)
    Task { @MainActor in
      defer { running.remove(target.threadId) }
      var submitted = false
      do {
        var forumId = target.forumId == "0" ? "" : target.forumId
        var forumName = target.forumName
        if target.verifiesAuthor || forumId.isEmpty || forumName.isEmpty {
          let page = try await TiebaThreadAPI.page(
            threadId: target.threadId, page: 1, postId: nil, seeLz: false, sort: .asc)
          guard page.thread?.authorId == uid else { throw Failure.notMine }
          if forumId.isEmpty { forumId = page.thread?.forumId ?? "" }
          if forumName.isEmpty { forumName = page.thread?.forumName ?? "" }
        }
        guard !forumId.isEmpty, forumId != "0" else { throw Failure.missingForum }
        guard TiebaBackgroundSnapshot.shared.uid == uid else { throw Failure.accountChanged }
        submitted = true
        try await TiebaThreadActionAPI.delete(
          threadId: target.threadId, forumId: forumId, forumName: forumName, postId: nil)
        TiebaSceneHaptics.fire("action-success")
        NotificationCenter.default.post(
          name: didDelete, object: nil, userInfo: ["threadId": target.threadId])
        TiebaStatusPill.shared.show(message: "帖子已删除", style: .success)
      } catch {
        TiebaSceneHaptics.fire("action-fail")
        TiebaStatusPill.shared.show(message: message(for: error, submitted: submitted), style: .error)
      }
    }
  }

  /// 服务端明确拒绝时照原话说；断网、超时则不知道删没删成，不能说「失败」。
  private static func message(for error: Error, submitted: Bool) -> String {
    switch error {
    case is Failure, is TiebaSessionError:
      return error.localizedDescription
    case TiebaForumAPIError.api:
      return submitted ? "删除失败：\(error.localizedDescription)" : error.localizedDescription
    default:
      return submitted ? "没收到贴吧的回复，请刷新确认是否已删除" : "没能核对这个帖子的信息，没有删除"
    }
  }
}
