// 回帖图片上传（fork 新增，移植自 Android TiebaLite 的 ImageUploader）。
//
// 接口：`POST https://c.tieba.baidu.com/c/s/uploadPicture`（JSON 返回），按 512000
// 字节分片上传，每片一个 multipart：业务字段 + 公共参数 + sign（对非文件字段按 key
// 排序拼接 + "tiebaclient!!!" 取 md5，与 Android SortAndSignInterceptor 一致），文件
// 字段名 `chunk`、文件名 `file`。最后一片的返回里有 picId 与原图宽高，回帖正文用
// `#(pic,picId,宽,高)` 引用。
//
// 体积：超过 5MB 时按 Android 的做法压到长边 1920/1080 的 JPEG。
import Foundation
import ImageIO
import UniformTypeIdentifiers
import CryptoKit

struct TiebaUploadedImage: Sendable {
  let picId: String
  let width: Int
  let height: Int

  /// 回帖正文里的图片占位。
  var contentToken: String { "#(pic,\(picId),\(width),\(height))" }
}

enum TiebaImageUploadAPI {
  private static let endpoint = "https://c.tieba.baidu.com/c/s/uploadPicture"
  private static let chunkSize = 512_000
  private static let maxSize = 5_242_880
  private static let clientVersion = "12.41.7.1"
  private static let deviceModel = "SM-G9910"

  /// 上传一张本地图片（file:// URL）。非幂等写，不重试。
  static func upload(fileURL: URL, forumName: String, watermarkType: String,
                     identity: TiebaBackgroundSnapshot.ReplyIdentity) async throws -> TiebaUploadedImage {
    let prepared = try await Task.detached(priority: .userInitiated) {
      try prepare(fileURL: fileURL)
    }.value
    let data = prepared.data
    let fileMd5 = md5Hex(data)
    let total = (data.count + chunkSize - 1) / chunkSize
    guard total > 0 else { throw TiebaReplyError(message: "图片为空") }

    var last: [String: Any] = [:]
    for index in 0..<total {
      let start = index * chunkSize
      let end = min(start + chunkSize, data.count)
      let isFinish = index == total - 1
      var fields: [[String]] = [
        ["alt", "json"],
        ["chunkNo", String(index + 1)],
        ["groupId", "1"],
        ["height", String(prepared.height)],
        ["isFinish", isFinish ? "1" : "0"],
        ["is_bjh", "0"],
        ["pic_water_type", watermarkType],
        ["resourceId", "\(fileMd5)\(chunkSize)"],
        ["saveOrigin", "0"],
        ["size", String(data.count)],
        ["width", String(prepared.width)],
      ]
      if !forumName.isEmpty {
        fields.append(["forum_name", forumName])
        fields.append(["small_flow_fname", forumName])
      }
      try Task.checkCancellation()
      guard identity == TiebaBackgroundSnapshot.shared.replyIdentity() else { throw TiebaReplyFailure.accountChanged }
      fields += commonFields(identity)
      last = try await sendChunk(fields: fields, chunk: data.subdata(in: start..<end))
    }
    let picId = string(last["picId"])
    guard !picId.isEmpty else {
      let message = string(last["error_msg"])
      throw TiebaReplyError(message: message.isEmpty ? "图片上传失败（没有返回图片 ID）" : message)
    }
    var width = prepared.width
    var height = prepared.height
    if let info = last["picInfo"] as? [String: Any], let origin = info["originPic"] as? [String: Any] {
      width = Int(string(origin["width"])) ?? width
      height = Int(string(origin["height"])) ?? height
    }
    return TiebaUploadedImage(picId: picId, width: width, height: height)
  }

  // MARK: - 请求

  private static func sendChunk(fields: [[String]], chunk: Data) async throws -> [String: Any] {
    let sign = TiebaSigner.signFields(fields)
    let boundary = TiebaSigner.boundary
    var body = Data()
    func append(_ text: String) { body.append(contentsOf: text.utf8) }
    for field in fields + [["sign", sign]] {
      append("--\(boundary)\r\n")
      append("Content-Disposition: form-data; name=\"\(field[0])\"\r\n\r\n")
      append(field[1])
      append("\r\n")
    }
    append("--\(boundary)\r\n")
    append("Content-Disposition: form-data; name=\"chunk\"; filename=\"file\"\r\n\r\n")
    body.append(chunk)
    append("\r\n--\(boundary)--\r\n")

    guard let url = URL(string: endpoint) else { throw TiebaClientError.invalidUrl }
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.timeoutInterval = 60
    request.httpBody = body
    request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
    let cuid = TiebaForumAPI.cuidValue()
    request.setValue("bdtb for Android \(clientVersion)", forHTTPHeaderField: "User-Agent")
    request.setValue("ka=open; CUID=\(cuid); TBBRAND=\(deviceModel)", forHTTPHeaderField: "Cookie")
    request.setValue(cuid, forHTTPHeaderField: "cuid")
    request.setValue(cuid, forHTTPHeaderField: "cuid_galaxy2")
    request.setValue("", forHTTPHeaderField: "cuid_gid")
    request.setValue(cuid, forHTTPHeaderField: "cuid_galaxy3")

    let data = try await TiebaHttpClient.shared.sendData(request)
    guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      throw TiebaReplyError(message: "图片上传失败（返回格式异常）")
    }
    let code = string(object["error_code"])
    if !code.isEmpty, code != "0" {
      let message = string(object["error_msg"])
      throw TiebaReplyError(message: message.isEmpty ? "图片上传失败（错误码 \(code)）" : message)
    }
    return object
  }

  /// Android OFFICIAL_TIEBA_API 的公共参数（去掉 swan_game_ver / sdk_ver）。
  private static func commonFields(_ snapshot: TiebaBackgroundSnapshot.ReplyIdentity) -> [[String]] {
    let cuid = TiebaForumAPI.cuidValue()
    let clientId = TiebaForumAPI.clientIdValue()
    let now = Int64(Date().timeIntervalSince1970 * 1000)
    var fields: [[String]] = [
      ["BDUSS", snapshot.bduss],
      ["_client_id", clientId],
      ["_client_type", "2"],
      ["_client_version", clientVersion],
      ["_os_version", "31"],
      ["_phone_imei", clientId],
      ["model", deviceModel],
      ["net_type", "1"],
      ["timestamp", String(now)],
      ["active_timestamp", String(now)],
      ["android_id", ""],
      ["brand", "samsung"],
      ["cmode", "1"],
      ["cuid", cuid],
      ["cuid_galaxy2", cuid],
      ["cuid_galaxy3", cuid],
      ["cuid_gid", ""],
      ["event_day", TiebaForumAPI.eventDay()],
      ["extra", ""],
      ["first_install_time", String(now - 86_400_000 * 30)],
      ["framework_ver", "3340042"],
      ["from", "tieba"],
      ["is_teenager", "0"],
      ["last_update_time", String(now - 86_400_000)],
      ["mac", "02:00:00:00:00:00"],
      ["oaid", "{\"id\":\"\",\"oaid\":\"\",\"aaid\":\"\",\"vaid\":\"\"}"],
      ["sample_id", clientId],
      ["start_scheme", ""],
      ["start_type", "1"],
    ]
    if !snapshot.stoken.isEmpty {
      fields.append(["stoken", snapshot.stoken])
    }
    return fields
  }

  // MARK: - 图片预处理

  static func webImage(_ file: URL) async throws -> String {
    try await Task.detached(priority: .userInitiated) {
      try prepare(fileURL: file).data.base64EncodedString()
    }.value
  }

  private struct Prepared: Sendable {
    let data: Data
    let width: Int
    let height: Int
  }

  /// 读文件、取像素尺寸；超过 5MB 时按长边 1920 → 1080 依次压缩。
  private static func prepare(fileURL: URL) throws -> Prepared {
    let original = try Data(contentsOf: fileURL)
    guard let source = CGImageSourceCreateWithData(original as CFData, nil),
          let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
      throw TiebaReplyError(message: "无法读取所选图片")
    }
    let width = (props[kCGImagePropertyPixelWidth] as? Int) ?? 0
    let height = (props[kCGImagePropertyPixelHeight] as? Int) ?? 0
    guard width > 0, height > 0 else { throw TiebaReplyError(message: "图片宽高不正确") }
    if original.count <= maxSize {
      return Prepared(data: original, width: width, height: height)
    }
    for edge in [1920, 1080] {
      if let scaled = downscale(source: source, maxEdge: edge), scaled.data.count <= maxSize {
        return scaled
      }
    }
    throw TiebaReplyError(message: "图片太大（压缩后仍超过 5MB）")
  }

  private static func downscale(source: CGImageSource, maxEdge: Int) -> Prepared? {
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: maxEdge,
    ]
    guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
      return nil
    }
    let output = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(
      output as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil
    ) else { return nil }
    let quality: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.9]
    CGImageDestinationAddImage(destination, image, quality as CFDictionary)
    guard CGImageDestinationFinalize(destination) else { return nil }
    return Prepared(data: output as Data, width: image.width, height: image.height)
  }

  // MARK: - 工具

  private static func md5Hex(_ data: Data) -> String {
    Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }

  private static func string(_ value: Any?) -> String {
    if let text = value as? String { return text }
    if let number = value as? NSNumber { return number.stringValue }
    return ""
  }
}
