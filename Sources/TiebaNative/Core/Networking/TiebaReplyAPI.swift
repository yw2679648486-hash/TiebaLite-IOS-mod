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

    var common = TiebaForumAPI.commonRequest(clientVersion: postClientVersion)
    common.tbs = tbs
    common.deviceScore = "1.0479"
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

    let data = try await TiebaForumAPI.protoPost(
      path: "/c/c/post/add",
      cmd: "309731&format=protobuf",
      clientVersion: postClientVersion,
      coalescingKey: nil,
      allowRetry: false
    ) { _ in
      TiebaRawProtoMessage(payload: payload)
    }
    return try parse(data, fallbackThreadId: threadId)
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
  /// data { tid = 2; pid = 3; msg = 5; pre_msg = 6; ... }。
  private static func parse(_ data: Data, fallbackThreadId: String) throws -> TiebaReplyResult {
    var reader = TiebaProtoReader(data)
    var threadId = ""
    var postId = ""
    var message = ""
    var hasData = false
    while let field = try reader.nextField() {
      if field.field == 1, field.wire == 2 {
        try TiebaProtoChannel.throwIfError(try reader.readBytes())
      } else if field.field == 2, field.wire == 2 {
        hasData = true
        var inner = TiebaProtoReader(try reader.readBytes())
        while let sub = try inner.nextField() {
          switch (sub.field, sub.wire) {
          case (2, 2): threadId = try inner.readString()
          case (3, 2): postId = try inner.readString()
          case (5, 2): message = try inner.readString()
          default: try inner.skip(wire: sub.wire)
          }
        }
      } else {
        try reader.skip(wire: field.wire)
      }
    }
    guard hasData else { throw TiebaForumAPIError.invalidResponse }
    return TiebaReplyResult(
      threadId: threadId.isEmpty ? fallbackThreadId : threadId,
      postId: postId,
      message: message
    )
  }
}
