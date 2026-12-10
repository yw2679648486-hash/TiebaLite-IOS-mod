// 回帖 / 回复楼层 / 楼中楼回复（fork 新增，移植自 Android TiebaLite 的 addPost）。
//
// 通道：官方 v12 protobuf `POST /c/c/post/add?cmd=309731&format=protobuf`。
// 本仓生成 proto 缺 AddPostRequest，按 Android `AddPostRequestData.proto` 的字段号用
// TiebaProtoWire 手工编码；common 用 12.35.1.0（Android TIEBA_V12_POST：发帖与风控参数
// 绑定，带 tbs / device_score）。发帖不是幂等写：走 protoPost(allowRetry: false)。
//
// 字段取值与 Android MixedTiebaApiImpl.addPostFlow 逐项对齐：
//  - 回主题帖：postId / subPostId 都空，post_from=13，带空串 v_fid/v_fname 与 barrage_time=0；
//  - 回复楼层：quote_id = repostid = 楼层 pid，post_from=0，reply_uid = 楼主 uid；
//  - 楼中楼回复某条子回复：再带 sub_post_id，post_from 不发。
import Foundation

struct TiebaReplyResult: Sendable {
  let threadId: String
  let postId: String
  /// 服务端提示（如经验 +N），可能为空。
  let message: String
}

enum TiebaReplyAPI {
  /// Android ClientVersion.TIEBA_V12_POST。
  private static let postClientVersion = "12.35.1.0"

  static func addPost(
    content: String,
    forumId: String,
    forumName: String,
    threadId: String,
    nameShow: String,
    postId: String? = nil,
    subPostId: String? = nil,
    replyUserId: String? = nil
  ) async throws -> TiebaReplyResult {
    let text = content.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty, !threadId.isEmpty else { throw TiebaForumAPIError.invalidResponse }
    let tbs = try await TiebaSession.requireTbs()

    let snapshot = TiebaBackgroundSnapshot.shared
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
    body += TiebaProtoWire.fieldString(4, tbs)
    body += TiebaProtoWire.fieldString(6, "1") // anonymous
    body += TiebaProtoWire.fieldString(7, "0") // can_no_forum
    body += TiebaProtoWire.fieldString(8, "0") // is_feedback
    body += TiebaProtoWire.fieldString(9, "0") // takephoto_num
    body += TiebaProtoWire.fieldString(10, "0") // entrance_type
    body += TiebaProtoWire.fieldString(16, "12") // vcode_tag
    body += TiebaProtoWire.fieldString(18, "1") // new_vcode
    body += TiebaProtoWire.fieldString(19, text) // content
    if quoteId != nil, let replyUserId, !replyUserId.isEmpty {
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
    // 会加 sign）。只带 stoken、不签名的读通道发帖时会被服务端「受理但吞掉」。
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
    let data = try await TiebaNativeClient.shared.postProto(
      urlString: "https://tiebac.baidu.com/c/c/post/add?cmd=309731&format=protobuf",
      headers: headers,
      formFields: fields,
      protoData: payload,
      skipSign: false,
      requestId: "native-addpost-\(UUID().uuidString)",
      timeout: 20
    )
    return try parse(data, fallbackThreadId: threadId)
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
  /// 成功的唯一判据是拿到 pid：没有 pid（要验证码 / 被拦截）一律按失败上抛，
  /// 不能再显示「回复成功」。
  private static func parse(_ data: Data, fallbackThreadId: String) throws -> TiebaReplyResult {
    var reader = TiebaProtoReader(data)
    var threadId = ""
    var postId = ""
    var message = ""
    var preMessage = ""
    var extMessage = ""
    var needVcode = ""
    var blockContent = ""
    var toastText = ""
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
              case (3, 2): needVcode = try info.readString()
              case (8, 2): blockContent = try info.readString()
              default: try info.skip(wire: item.wire)
              }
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
    let pid = postId.trimmingCharacters(in: .whitespaces)
    guard pid.isEmpty == false, pid != "0" else {
      var reason = ""
      if needVcode == "1" {
        reason = "贴吧要求输入验证码，暂不支持在本 App 内完成。可以先在官方客户端或网页版发一次。"
      }
      for candidate in [blockContent, toastText, preMessage, extMessage, message]
      where reason.isEmpty && candidate.isEmpty == false {
        reason = candidate
      }
      throw TiebaReplyError(message: reason.isEmpty ? "服务器没有返回楼层号，回复可能未发出" : reason)
    }
    return TiebaReplyResult(
      threadId: threadId.isEmpty ? fallbackThreadId : threadId,
      postId: pid,
      message: message
    )
  }
}

struct TiebaReplyError: LocalizedError, Sendable {
  let message: String
  var errorDescription: String? { message }
}
