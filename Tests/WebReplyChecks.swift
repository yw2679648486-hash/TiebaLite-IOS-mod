// Offline only. Compile with swiftc -swift-version 6 -parse-as-library together with
// Core/Networking/TiebaWebReplyForm.swift and Core/Routing/TiebaRoutePath.swift.
import Foundation

@main
enum WebReplyChecks {
  typealias Form = TiebaWebReplyForm
  static func form(parent: String? = nil, floor: Int? = nil, child: String? = nil,
                   recipient: String? = nil, body: String = "文本 + & # [滑稽]", images: [String] = []) throws -> [String: String] {
    try Form.fields(thread: "11", forum: "12", name: "示例", author: "甲", parent: parent,
                    floor: floor, child: child, recipient: recipient, body: body, images: images,
                    token: "fixture", timestamp: "100")
  }

  static func failure<T>(_ expected: Form.Failure, _ work: () throws -> T) {
    do { _ = try work(); fatalError("Unexpected success") }
    catch { precondition(error as? Form.Failure == expected) }
  }

  static func read(_ json: String) throws -> String {
    try Form.replyID(Data(json.utf8), thread: "11", parent: "22", child: "33")
  }

  static func main() throws {
    let topic = try form()
    precondition(topic["pid"] == nil && topic["floor"] == nil && topic["lzl_id"] == nil)
    precondition(TiebaRoutePath.formBody(topic).contains("%2B%20%26%20%23"))
    let reply = try form(parent: "22", floor: 7)
    precondition(reply["pid"] == "22" && reply["floor"] == "7" && reply["lzl_id"] == nil)
    for child in ["33", "34"] {
      let nested = try form(parent: "22", floor: 7, child: child, recipient: "乙")
      precondition(nested["pid"] == "22" && nested["lzl_id"] == child)
      precondition(nested["co"] == "回复 乙 : 文本 + & # [滑稽]")
    }
    failure(.invalidTarget) { try form(parent: "22") }
    failure(.invalidTarget) { try form(parent: "22", floor: 7, child: "22", recipient: "乙") }
    failure(.invalidTarget) { try form(child: "33", recipient: "乙") }
    failure(.invalidImage) { try form(images: ["x|y"]) }
    failure(.invalidImage) { try form(parent: "22", floor: 7, images: ["x"]) }
    let picture = try Form.imageInfo(Data(#"{"error_code":0,"image_info":"one"}"#.utf8))
    let pictures = try form(body: "", images: [picture, "two"])
    precondition(pictures["upload_img_info"] == "one|two")
    failure(.rejected(6)) { try Form.imageInfo(Data(#"{"error_code":6,"image_info":"one"}"#.utf8)) }

    for json in [#"{"no":0,"data":{"tid":11,"pid":9000000001}}"#,
                 #"{"result":"1","post_id":"9000000001"}"#,
                 #"{"err_code":0,"data":{"result":1,"pid":"9000000001"}}"#] {
      let id = try read(json)
      precondition(id == "9000000001")
    }
    for json in [#"{"result":1,"pid":22}"#, #"{"no":0,"pid":33}"#,
                 #"{"no":0,"pid":true}"#, #"{"no":0,"pid":5.3}"#,
                 #"{"result":1,"pid":45,"data":{"pid":46}}"#, #"{"result":1,"tid":99,"pid":46}"#,
                 #"{"result":1,"errno":42,"pid":45}"#, #"{"pid":"45"}"#,
                 #"{"result":0,"no":0,"pid":45}"#, "<html>"] {
      failure(.unknown) { try read(json) }
    }
    failure(.verification) { try read(#"{"no":0,"pid":45,"data":{"need_vcode":"1"}}"#) }
    failure(.rejected(42)) { try read(#"{"error_code":"42","result":0}"#) }
    failure(.noIdentifier) { try read(#"{"result":1}"#) }
    print("Web reply form, target, image and receipt checks passed")
  }
}
