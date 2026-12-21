// 贴吧移动网页的表单和回执。字段对照 TiebaPure-iOS 的公开协议测试。
// 这里不接触网络和登录凭据存储，便于用本地样本独立回归。
import Foundation

enum TiebaWebReplyForm {
  enum Failure: Error, Equatable {
    case invalidTarget, invalidImage, verification, rejected(Int32), unknown, noIdentifier
  }

  static func fields(thread: String, forum: String, name: String, author: String,
                     parent: String?, floor: Int?, child: String?, recipient: String?,
                     body: String, images: [String], token: String, timestamp: String) throws -> [String: String] {
    guard validID(thread), validID(forum), !name.isEmpty, !token.isEmpty,
          !body.isEmpty || !images.isEmpty else { throw Failure.invalidTarget }
    guard images.count <= 9, images.allSatisfy(validImage), images.isEmpty || parent == nil else {
      throw Failure.invalidImage
    }
    var form = [
      "z": thread, "fid": forum, "word": name, "co": body, "nick_name": author,
      "upload_img_info": images.joined(separator: "|"), "tbs": token,
      "lp": "6026", "src": "1", "tag": "11", "_t": timestamp, "_BSK": timestamp
    ]
    if let parent {
      guard validID(parent), let floor, floor > 0 else { throw Failure.invalidTarget }
      form["pid"] = parent
      form["floor"] = String(floor)
    }
    if let child {
      guard parent != nil, child != parent, validID(child),
            let recipient = recipient?.trimmingCharacters(in: .whitespacesAndNewlines),
            !recipient.isEmpty, recipient.rangeOfCharacter(from: .controlCharacters) == nil else {
        throw Failure.invalidTarget
      }
      form["lzl_id"] = child
      form["co"] = "回复 \(recipient) : \(body)"
    }
    return form
  }

  static func replyID(_ data: Data, thread: String, parent: String?, child: String?) throws -> String {
    let parts = try response(data, upload: false)
    var ids = Set<String>()
    for part in parts {
      if let tid = part["tid"], try integer(tid) != thread { throw Failure.unknown }
      for key in ["pid", "post_id"] {
        guard let raw = part[key] else { continue }
        let id = try integer(raw)
        guard validID(id), id != parent, id != child else { throw Failure.unknown }
        ids.insert(id)
      }
    }
    guard let id = ids.first else { throw Failure.noIdentifier }
    guard ids.count == 1 else { throw Failure.unknown }
    return id
  }

  static func imageInfo(_ data: Data) throws -> String {
    let parts = try response(data, upload: true)
    for part in parts {
      if let value = (part["image_info"] ?? part["imageInfo"]) as? String, validImage(value) {
        return value
      }
    }
    throw Failure.invalidImage
  }

  private static func validImage(_ value: String) -> Bool {
    !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && value.utf8.count <= 16384 &&
      !value.contains("|") && value.rangeOfCharacter(from: .controlCharacters) == nil
  }

  private static func validID(_ id: String) -> Bool {
    guard let number = Int64(id), number > 0 else { return false }
    return String(number) == id
  }

  private static func integer(_ raw: Any) throws -> String {
    if let value = raw as? String, let number = Int64(value), String(number) == value { return value }
    // JSONSerialization 也把布尔值表示成 NSNumber。拒绝布尔、浮点、超范围和截断值。
    guard let number = raw as? NSNumber,
          ["i", "q", "s", "l", "Q"].contains(String(cString: number.objCType)),
          Int64(number.stringValue) != nil else { throw Failure.unknown }
    return number.stringValue
  }

  private static func response(_ data: Data, upload: Bool) throws -> [[String: Any]] {
    guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      throw Failure.unknown
    }
    var parts = [root]
    if let nested = root["data"] as? [String: Any] { parts.append(nested) }
    var codes = Set<Int32>()
    var results = Set<String>()
    for part in parts {
      for key in ["vcode_md5", "vcode_pic_url", "vcode_url", "verify_url", "captcha_url", "need_vcode"] {
        guard let raw = part[key], !(raw is NSNull) else { continue }
        let flag = String(describing: raw).trimmingCharacters(in: .whitespacesAndNewlines)
        if !["", "0", "false"].contains(flag.lowercased()) { throw Failure.verification }
      }
      for key in ["err_msg", "error_msg", "error", "msg", "message"] {
        if let hint = part[key] as? String, hint.contains("验证") { throw Failure.verification }
      }
      for key in ["no", "errno", "error_no", "error_code", "err_code"] {
        guard let raw = part[key] else { continue }
        guard let code = Int32(try integer(raw)) else { throw Failure.unknown }
        codes.insert(code)
      }
      if let raw = part["result"] { results.insert(try integer(raw)) }
    }
    guard codes.count <= 1, results.count <= 1 else { throw Failure.unknown }
    if let code = codes.first, code != 0 {
      if results.contains("1") { throw Failure.unknown }
      throw Failure.rejected(code)
    }
    if let result = results.first, result != "1" { throw Failure.unknown }
    guard upload || codes.contains(0) || results.contains("1") else { throw Failure.unknown }
    return parts
  }
}
