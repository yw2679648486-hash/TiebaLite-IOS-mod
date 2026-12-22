import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// 只响应用户在编辑器内主动点击发送。不重定向，不切换通道重发。
enum TiebaWebReplyAPI {
  private final class StopRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
      completionHandler(nil)
    }
  }

  /// 不设置时 URLSession 会发出 CFNetwork 默认标识，与移动网页表单不符。
  private static let userAgent =
    "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 "
    + "(KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

  private static let session: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.httpCookieStorage = nil
    config.httpShouldSetCookies = false
    config.urlCredentialStorage = nil
    config.urlCache = nil
    config.timeoutIntervalForResource = 90
    return URLSession(configuration: config, delegate: StopRedirects(), delegateQueue: nil)
  }()

  /// 热门排序有时没有楼层号。缺失时只读查询该楼，避免用 1 楼代替实际回复对象。
  static func resolveFloor(_ known: Int?, thread: String, parent: String?, forum: String) async throws -> Int? {
    guard let parent else { return nil }
    if let known, known > 0 { return known }
    guard let page = try? await TiebaThreadAPI.floor(threadId: thread, postId: parent,
                                                     forumId: forum, page: 1, checkingReply: true),
          let row = page.floorPost, row.id == parent, row.floor > 0 else {
      throw TiebaReplyError(message: "无法确定回复楼层，请在正序列表打开该楼后再试。未发送回复。")
    }
    return row.floor
  }

  static func upload(file: URL, thread: String, identity: TiebaBackgroundSnapshot.ReplyIdentity) async throws -> String {
    let image = try await TiebaImageUploadAPI.webImage(file)
    let stamp = Int64(Date().timeIntervalSince1970 * 1000)
    let data = try await post(path: "cooluploadpic?type=ajax&r=\(stamp)", thread: thread,
                              fields: ["pic": image], identity: identity, timeout: 60)
    do {
      return try TiebaWebReplyForm.imageInfo(data)
    } catch TiebaWebReplyForm.Failure.verification {
      throw TiebaReplyFailure.verification
    }
  }

  static func submit(thread: String, forum: String, name: String, author: String,
                     parent: String?, floor: Int?, child: String?, recipient: String?,
                     body: String, images: [String], token: String,
                     identity: TiebaBackgroundSnapshot.ReplyIdentity) async throws -> TiebaReplyResult {
    let stamp = String(Int64(Date().timeIntervalSince1970 * 1000))
    let fields: [String: String]
    do {
      fields = try TiebaWebReplyForm.fields(thread: thread, forum: forum, name: name, author: author,
        parent: parent, floor: floor, child: child, recipient: recipient,
        body: body, images: images, token: token, timestamp: stamp)
    } catch {
      throw TiebaReplyFailure.invalidTarget
    }
    let response = try await post(path: "apubpost?_t=\(stamp)", thread: thread, fields: fields,
                                  identity: identity, timeout: 20)
    do {
      let id = try TiebaWebReplyForm.replyID(response, thread: thread, parent: parent, child: child)
      return TiebaReplyResult(threadId: thread, postId: id, message: "")
    } catch TiebaWebReplyForm.Failure.verification {
      throw TiebaReplyFailure.verification
    } catch TiebaWebReplyForm.Failure.rejected(let code) {
      throw TiebaReplyFailure.rejected(code)
    } catch TiebaWebReplyForm.Failure.noIdentifier {
      throw TiebaReplyFailure.noIdentifier
    } catch {
      throw TiebaReplyFailure.badReceipt
    }
  }

  private static func post(path: String, thread: String, fields: [String: String],
                           identity: TiebaBackgroundSnapshot.ReplyIdentity, timeout: TimeInterval) async throws -> Data {
    guard let url = URL(string: "https://tieba.baidu.com/mo/q/" + path), !identity.bduss.isEmpty,
          identity == TiebaBackgroundSnapshot.shared.replyIdentity() else { throw TiebaReplyFailure.accountChanged }
    let blocked = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: ";"))
    guard identity.bduss.rangeOfCharacter(from: blocked) == nil,
          identity.stoken.rangeOfCharacter(from: blocked) == nil else { throw TiebaReplyFailure.invalidSession }
    var cookies = "BDUSS=\(identity.bduss)"
    if !identity.stoken.isEmpty { cookies += "; STOKEN=\(identity.stoken)" }
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
    request.httpMethod = "POST"
    request.httpShouldHandleCookies = false
    request.setValue(cookies, forHTTPHeaderField: "Cookie")
    request.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
    request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
    request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
    request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
    request.setValue("no-cache", forHTTPHeaderField: "Pragma")
    request.setValue("zh-CN,zh;q=0.9", forHTTPHeaderField: "Accept-Language")
    request.setValue("https://tieba.baidu.com", forHTTPHeaderField: "Origin")
    request.setValue("https://tieba.baidu.com/p/\(thread)?lp=5028&mo_device=1&is_jingpost=0&pn=1&",
                     forHTTPHeaderField: "Referer")
    request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
    request.httpBody = Data(TiebaRoutePath.formBody(fields).utf8)
    try Task.checkCancellation()
    guard identity == TiebaBackgroundSnapshot.shared.replyIdentity() else { throw TiebaReplyFailure.accountChanged }
    let (data, response) = try await session.data(for: request)
    guard let http = response as? HTTPURLResponse else { throw TiebaWebReplyForm.Failure.unknown }
    if http.statusCode == 401 { throw TiebaReplyFailure.invalidSession }
    if http.statusCode == 403 { throw TiebaReplyFailure.restricted }
    guard (200..<300).contains(http.statusCode) else { throw TiebaWebReplyForm.Failure.unknown }
    return data
  }
}
