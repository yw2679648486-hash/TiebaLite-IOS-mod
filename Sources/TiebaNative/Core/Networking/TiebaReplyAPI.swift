// 回帖 / 回复楼层 / 楼中楼回复（fork 新增，移植自 Android TiebaLite 的 addPost）。
//
// 通道：官方 v12 protobuf `POST /c/c/post/add?cmd=309731&format=protobuf`。
// 本仓生成 proto 缺 AddPostRequest，按 Android `AddPostRequestData.proto` 的字段号用
// TiebaProtoWire 手工编码；common 用 12.35.1.0（Android TIEBA_V12_POST：发帖与风控参数
// 绑定，带 tbs / device_score）。写入只提交一次，返回编号后另行读取。
//
// 字段取值与 Android MixedTiebaApiImpl.addPostFlow 逐项对齐：
//  - 回主题帖：postId / subPostId 都空，post_from=13，带空串 v_fid/v_fname 与 barrage_time=0；
//  - 回复楼层：quote_id = repostid = 楼层 pid，post_from=0，reply_uid = 楼主 uid；
//  - 楼中楼回复某条子回复：再带 sub_post_id，post_from 不发。
import Foundation

struct TiebaReplyResult: Sendable, Codable, Equatable {
  let threadId: String
  let postId: String
  /// 服务端提示（如经验 +N），可能为空。
  let message: String
}

enum TiebaReplyCheck: Sendable {
  case thread(TiebaThreadPage, TiebaThreadSort, String)
  case floor(TiebaThreadFloorPage, String)
  case pending(String)
}

enum TiebaReplyAPI {
  /// 仅核对当前账号可见性。账号历史命中和原帖命中是不同的证据。
  static func check(_ receipt: TiebaReplyResult, author: String, parent: String?,
                    forum: String) async -> TiebaReplyCheck {
    let changed = TiebaReplyCheck.pending("登录账号已变化，无法核对这条回复。")
    guard !author.isEmpty, TiebaBackgroundSnapshot.shared.uid == author else { return changed }
    var readFailed = false
    var historyHint: String?
    var lastPage = 0
    // 先按编号定位。未命中时核对个人记录，再读最新一页，避免首页和新回复不在同一页。
    // 所有请求均为只读，第二次不带定位编号，也不复用旧页面。
    for attempt in 0...1 {
      guard TiebaBackgroundSnapshot.shared.uid == author else { return changed }
      if attempt == 1 {
        do {
          historyHint = try await TiebaProfileAPI.replyHistory(uid: author, receipt: receipt)
        } catch { readFailed = true }
        guard TiebaBackgroundSnapshot.shared.uid == author else { return changed }
      }
      do {
        if let parent, !parent.isEmpty {
          let page = try await TiebaThreadAPI.floor(threadId: receipt.threadId, postId: parent,
            forumId: forum, page: attempt == 0 ? 1 : max(1, lastPage),
            subPostId: attempt == 0 ? receipt.postId : nil, checkingReply: true)
          guard TiebaBackgroundSnapshot.shared.uid == author else { return changed }
          guard page.floorPost == nil || page.floorPost?.id == parent else {
            readFailed = true
            continue
          }
          lastPage = page.lastPageNumber
          if page.subPosts.contains(where: { $0.id == receipt.postId && $0.authorId == author }) {
            return .floor(page, receipt.postId)
          }
        } else {
          let page = try await TiebaThreadAPI.replyPage(threadId: receipt.threadId,
            pid: attempt == 0 ? receipt.postId : nil)
          guard TiebaBackgroundSnapshot.shared.uid == author else { return changed }
          guard page.thread == nil || page.thread?.id == receipt.threadId else {
            readFailed = true
            continue
          }
          if page.posts.contains(where: { $0.id == receipt.postId && $0.authorId == author && $0.floor != 1 }) {
            return .thread(page, attempt == 0 ? .asc : .desc, receipt.postId)
          }
        }
      } catch { readFailed = true }
    }
    guard TiebaBackgroundSnapshot.shared.uid == author else { return changed }
    if let historyHint { return .pending(historyHint) }
    return .pending(readFailed ? "部分查询未完成，无法确认回复是否可见。请稍后重新核对。" :
      "贴吧返回了编号，但原帖和最近回复里都未查到。请勿重复发送，可到官方原帖核对。")
  }

  /// Android ClientVersion.TIEBA_V12_POST。
  private static let postClientVersion = "12.35.1.0"

  static func addPost(
    content: String,
    forumId: String,
    forumName: String,
    threadId: String,
    nameShow: String,
    author: String,
    postId: String? = nil,
    subPostId: String? = nil,
    replyUserId: String? = nil
  ) async throws -> TiebaReplyResult {
    let text = content.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty, !threadId.isEmpty else { throw TiebaForumAPIError.invalidResponse }
    guard (Int64(threadId) ?? 0) > 0, (Int64(forumId) ?? 0) > 0,
          !forumName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw TiebaReplyError(message: "帖子或吧信息不完整，请从吧主页重新打开帖子。")
    }
    if let parent = postId, (Int64(parent) ?? 0) <= 0 {
      throw TiebaReplyError(message: "缺少被回复楼层的编号，请刷新后重试。")
    }
    if let sub = subPostId, postId == nil || (Int64(sub) ?? 0) <= 0 || (Int64(replyUserId ?? "") ?? 0) <= 0 {
      throw TiebaReplyError(message: "楼中楼回复对象不完整，请刷新后重试。")
    }
    let tbs = try await TiebaSession.requireTbs()

    let snapshot = TiebaBackgroundSnapshot.shared
    guard !snapshot.bduss.isEmpty, !author.isEmpty, snapshot.uid == author else {
      throw TiebaReplyError(message: "登录状态已变化，未发送回复。")
    }
    let zid = snapshot.zid
    var common = TiebaForumAPI.commonRequest(clientVersion: postClientVersion)
    common.tbs = tbs
    common.deviceScore = deviceScore
    common.zID = zid
    common.userAgent = userAgent
    common.applist = ""
    let commonBytes = [UInt8](try common.serializedData())

    let quoteId = (postId ?? "").isEmpty ? nil : postId
    let subId = (subPostId ?? "").isEmpty ? nil : subPostId
    let isThreadReply = quoteId == nil

    var body: [UInt8] = []
    body += TiebaProtoWire.fieldMessage(1, commonBytes)
    // 与 Android AddPostRequestData 一致，tbs 只写入 common。
    body += TiebaProtoWire.fieldString(6, "1") // anonymous
    body += TiebaProtoWire.fieldString(7, "0") // can_no_forum
    body += TiebaProtoWire.fieldString(8, "0") // is_feedback
    body += TiebaProtoWire.fieldString(9, "0") // takephoto_num
    body += TiebaProtoWire.fieldString(10, "0") // entrance_type
    body += TiebaProtoWire.fieldString(16, "12") // vcode_tag
    body += TiebaProtoWire.fieldString(18, "1") // new_vcode
    body += TiebaProtoWire.fieldString(19, text) // content
    if quoteId != nil, let replyUserId, (Int64(replyUserId) ?? 0) > 0 {
      body += present(20, replyUserId) // reply_uid
    }
    body += TiebaProtoWire.fieldString(26, forumId) // fid
    if isThreadReply {
      body += present(28, "") // v_fid
      body += present(29, "") // v_fname
    }
    body += TiebaProtoWire.fieldString(30, forumName) // kw
    body += present(31, "0") // is_barrage
    if isThreadReply {
      body += present(32, "0") // barrage_time
    }
    body += TiebaProtoWire.fieldString(45, threadId) // tid
    if let quoteId {
      body += present(46, quoteId) // quote_id
    }
    body += present(47, "0") // is_twzhibo_thread
    body += present(48, "0") // floor_num
    if let quoteId {
      body += present(49, quoteId) // repostid
    }
    if let subId {
      body += present(50, subId) // sub_post_id
    }
    body += TiebaProtoWire.fieldString(51, "0") // is_ad
    body += present(52, "0") // is_addition
    body += present(53, "0") // is_giftpost
    if quoteId == nil && subId == nil {
      body += present(55, "13") // post_from
    } else if subId == nil {
      body += present(55, "0")
    }
    body += TiebaProtoWire.fieldString(58, nameShow) // name_show
    body += TiebaProtoWire.fieldString(60, "0") // is_pictxt
    body += presentZero(64) // show_custom_figure
    body += presentZero(67) // is_show_bless
    let payload = Data(TiebaProtoWire.fieldMessage(1, body))

    // 与 Android OFFICIAL_PROTOBUF_TIEBA_POST_API 对齐：公共参数也作为表单字段发送，
    // 并对表单签名（Android 的 multipart 带 _client_version 时 SortAndSignInterceptor
    // 会加 sign）。收到编号后仍需独立回查。
    let cuid = TiebaForumAPI.cuidValue()
    let clientId = TiebaForumAPI.clientIdValue()
    let fields = formFields(snapshot: snapshot, cuid: cuid, clientId: clientId, zid: zid)
    var cookie = "ka=open; CUID=\(cuid); TBBRAND=\(deviceModel)"
    if !zid.isEmpty {
      cookie = "BAIDUZID=\(zid); " + cookie
    }
    let headers: [String: String] = [
      "User-Agent": userAgent,
      "Accept-Language": "zh-CN,zh;q=0.9",
      "x_bd_data_type": "protobuf",
      "Charset": "UTF-8",
      "client_user_token": snapshot.uid,
      "Cookie": cookie,
      "cuid": cuid,
      "cuid_galaxy2": cuid,
      "cuid_gid": "",
      "cuid_galaxy3": cuid,
    ]
    // 非幂等写：不重试。
    guard snapshot.uid == author else { throw TiebaReplyError(message: "账号已切换，未发送回复。") }
    let data = try await TiebaNativeClient.shared.postProto(
      urlString: "https://tiebac.baidu.com/c/c/post/add?cmd=309731&format=protobuf",
      headers: headers,
      formFields: fields,
      protoData: payload,
      skipSign: false,
      requestId: "native-addpost-\(UUID().uuidString)",
      timeout: 20
    )
    let receipt = try parse(data, fallbackThreadId: threadId)
    guard receipt.postId != quoteId, receipt.postId != subId else {
      throw TiebaReplyError(message: "服务器返回了原回复编号，未能确认新增回复。")
    }
    return receipt
  }

  private static let deviceModel = "SM-G9910"
  private static let deviceScore = "1.0479"
  private static let userAgent =
    "Mozilla/5.0 (Linux; Android 12; SM-G9910 Build/SP1A.210812.016; wv) AppleWebKit/537.36 (KHTML, like Gecko) Version/4.0 Chrome/135.0.0.0 Mobile Safari/537.36 tieba/12.35.1.0"

  /// Android 发帖通道 CommonParamInterceptor 加的表单字段（缺省公共参数 - _os_version
  /// + 发帖专用参数）。身份值与 proto common 里的保持同一份（cuid / client_id）。
  private static func formFields(
    snapshot: TiebaBackgroundSnapshot,
    cuid: String,
    clientId: String,
    zid: String
  ) -> [[String]] {
    let now = Int64(Date().timeIntervalSince1970 * 1000)
    var fields: [[String]] = [
      ["BDUSS", snapshot.bduss],
      ["_client_id", clientId],
      ["_client_type", "2"],
      ["_client_version", postClientVersion],
      ["_phone_imei", clientId],
      ["model", deviceModel],
      ["net_type", "1"],
      ["timestamp", String(now)],
      ["active_timestamp", String(now)],
      ["android_id", ""],
      ["brand", "samsung"],
      ["c3_aid", cuid],
      ["cmode", "1"],
      ["cuid", cuid],
      ["cuid_galaxy2", cuid],
      ["cuid_gid", ""],
      ["device_score", deviceScore],
      ["event_day", TiebaForumAPI.eventDay()],
      ["extra", ""],
      ["first_install_time", String(now - 86_400_000 * 30)],
      ["framework_ver", "3340042"],
      ["from", "tieba"],
      ["is_teenager", "0"],
      ["last_update_time", String(now - 86_400_000)],
      ["mac", "02:00:00:00:00:00"],
      ["naws_game_ver", "1038000"],
      ["oaid", "{\"id\":\"\",\"oaid\":\"\",\"aaid\":\"\",\"vaid\":\"\"}"],
      ["personalized_rec_switch", "1"],
      ["sample_id", clientId],
      ["sdk_ver", "2.34.0"],
      ["start_scheme", ""],
      ["start_type", "1"],
      ["z_id", zid],
    ]
    if !snapshot.stoken.isEmpty {
      fields.append(["stoken", snapshot.stoken])
    }
    return fields
  }

  // MARK: - 编解码

  /// proto3 `optional string`：显式存在，空串也要写出字段头。
  private static func present(_ field: Int, _ text: String) -> [UInt8] {
    TiebaProtoWire.fieldBytes(field, Array(text.utf8))
  }

  /// proto3 `optional int32 = 0`：显式写出 0。
  private static func presentZero(_ field: Int) -> [UInt8] {
    TiebaProtoWire.tag(field, wire: 0) + TiebaProtoWire.varint(0)
  }

  /// AddPostResponse { Error error = 1; AddPostResponseData data = 2 }，
  /// data { tid = 2; pid = 3; msg = 5; pre_msg = 6; info(PostAntiInfo) = 14;
  ///        ext_msg = 18; toast = 19 }。
  /// 编号仅用于后续回查，不能证明回复可见。
  private static func parse(_ data: Data, fallbackThreadId: String) throws -> TiebaReplyResult {
    var reader = TiebaProtoReader(data)
    var threadId = ""
    var postId = ""
    var message = ""
    var preMessage = ""
    var extMessage = ""
    var needVcode = false
    var blockContent = ""
    var toastText = ""
    var restriction = ""
    var limited = false
    while let field = try reader.nextField() {
      if field.field == 1, field.wire == 2 {
        try TiebaProtoChannel.throwIfError(try reader.readBytes())
      } else if field.field == 2, field.wire == 2 {
        var inner = TiebaProtoReader(try reader.readBytes())
        while let sub = try inner.nextField() {
          switch (sub.field, sub.wire) {
          case (2, 2): threadId = try inner.readString()
          case (3, 2): postId = try inner.readString()
          case (5, 2): message = try inner.readString()
          case (6, 2): preMessage = try inner.readString()
          case (18, 2): extMessage = try inner.readString()
          case (14, 2):
            var info = TiebaProtoReader(try inner.readBytes())
            while let item = try info.nextField() {
              switch (item.field, item.wire) {
              case (3, 2):
                let flag = try info.readString()
                if flag == "1" || flag.lowercased() == "true" { needVcode = true }
              case (8, 2): blockContent = try info.readString()
              default: try info.skip(wire: item.wire)
              }
            }
          case (15, 2):
            var status = TiebaProtoReader(try inner.readBytes())
            while let item = try status.nextField() {
              switch (item.field, item.wire) {
              case (5, 2): restriction = try status.readString()
              case (4, 0), (6, 0), (7, 0):
                if try status.readVarint() == 1 { limited = true }
              default: try status.skip(wire: item.wire)
              }
            }
          case (17, 2):
            var challenge = TiebaProtoReader(try inner.readBytes())
            while let item = try challenge.nextField() {
              if item.field == 2, item.wire == 2 {
                let url = try challenge.readString()
                if !url.isEmpty { needVcode = true }
              } else { try challenge.skip(wire: item.wire) }
            }
          case (19, 2):
            var toast = TiebaProtoReader(try inner.readBytes())
            while let item = try toast.nextField() {
              if item.field == 2, item.wire == 2 {
                var content = TiebaProtoReader(try toast.readBytes())
                while let part = try content.nextField() {
                  if part.field == 1, part.wire == 2 {
                    toastText += try content.readString()
                  } else {
                    try content.skip(wire: part.wire)
                  }
                }
              } else {
                try toast.skip(wire: item.wire)
              }
            }
          default: try inner.skip(wire: sub.wire)
          }
        }
      } else {
        try reader.skip(wire: field.wire)
      }
    }
    if needVcode {
      throw TiebaReplyError(message: "贴吧要求验证码，请在官方客户端完成验证。")
    }
    if !blockContent.isEmpty && blockContent != "0" {
      throw TiebaReplyError(message: blockContent)
    }
    let pid = postId.trimmingCharacters(in: .whitespacesAndNewlines)
    let statusText = limited && (restriction.isEmpty || restriction == "0") ? "返回数据含限制标记，请在官方贴吧查看账号和回复状态。" : restriction
    let hint = [statusText, toastText, preMessage, extMessage, message].first {
      !$0.isEmpty && $0 != "0" && !$0.contains("发送成功")
    } ?? ""
    guard let number = Int64(pid), number > 0, String(number) == pid,
          threadId.isEmpty || threadId == fallbackThreadId else {
      throw TiebaReplyError(message: hint.isEmpty ? "未收到与当前帖子匹配的有效回复编号。" : hint)
    }
    return TiebaReplyResult(threadId: fallbackThreadId, postId: pid, message: hint)
  }
}

struct TiebaReplyError: LocalizedError, Sendable {
  let message: String
  var errorDescription: String? { message }
}
