// 头像选择（替旧实现编辑资料页的自建相册网格 + 旧相册库读取路径）。
//
// 为什么是 PHPickerViewController（而不是"原生网格 + PHPhotoLibrary 全量读"）：
//   1) 系统支持的正解：PHPicker 是 Apple 14 起推荐的选图入口，选择行为在系统
//      进程完成，app 只拿到用户选中的那一张；
//   2) **零权限**：不需要任何相册权限，不会弹权限框。原先的自建网格走
//      旧相册库的 requestPermissionsAsync()（full 读取）——但 Info.plist 只声明
//      了 NSPhotoLibraryAddUsageDescription（添加级），真机上申请读取权限会被
//      系统直接终止进程（missing NSPhotoLibraryUsageDescription）；
//   3) 平台组件自带搜索/相簿切换/多选 UI/无障碍/大图预览，手写网格 48 张
//      缩略图逐张 getAssetInfoAsync 的加载链（旧实现）全部不需要了。
//   注：旧网格是"最近 48 张 + 点击即传"，PHPicker 是系统选择器，交互路径
//   不同——这是有意的产品取舍，见本次迁移报告。
//
// 输出：缓存目录里的 JPEG（file:// uri）。为什么转码而不是拷原始字节：
// 头像上传（uploadPortrait）以 FormData 声明 image/jpeg 上传原文件，而相册
// 原图可能是 HEIC——旧链路把 HEIC 当 jpg 传，服务端收不收全凭运气。UIImage
// 转码后 mime 与字节一致，EXIF 方向也被归一（jpegData 重绘）。
//
// 线程：present 必须在主线程（宿主调用经
// onMain 收束）；结果经 completion 回主线程（续体 resume 线程无关，统一走
// 主线程便于推理）。
import PhotosUI
import ImageIO
import UniformTypeIdentifiers
import UIKit

enum TiebaPhotoPickerError: LocalizedError {
  /// 已经有选择器在展示（上层同时只应有一个入口，防御并发调用）。
  case alreadyPresenting
  /// 找不到宿主 VC（原生壳未就绪）。
  case noPresenter
  /// 选中的资源无法解码为图片。
  case loadFailed
  /// JPEG 编码失败（理论上不发生，防御）。
  case encodeFailed

  var errorDescription: String? {
    switch self {
    case .alreadyPresenting: return "相册选择器已在展示"
    case .noPresenter: return "无法打开相册选择器"
    case .loadFailed: return "无法读取所选照片"
    case .encodeFailed: return "无法处理所选照片"
    }
  }
}

/// 按选择顺序串行处理，避免同时解码多张原图。
@MainActor
final class TiebaPhotoPickerDelegate: NSObject, PHPickerViewControllerDelegate {
  private var completion: (@MainActor @Sendable (Result<[URL], Error>) -> Void)?
  private let reply: Bool

  init(reply: Bool, completion: @escaping @MainActor @Sendable (Result<[URL], Error>) -> Void) {
    self.reply = reply
    self.completion = completion
  }

  func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
    picker.dismiss(animated: true)
    guard let completion else { return }
    self.completion = nil
    Task { @MainActor in
      var saved = [URL]()
      do {
        for result in results {
          let url = TiebaPhotoPicker.outputURL(reply: reply)
          try await Self.convert(result.itemProvider, to: url)
          saved.append(url)
        }
        completion(.success(saved))
      } catch {
        for url in saved { try? FileManager.default.removeItem(at: url) }
        completion(.failure(error))
      }
    }
  }

  private static func convert(_ provider: NSItemProvider, to url: URL) async throws {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      provider.loadFileRepresentation(forTypeIdentifier: UTType.image.identifier) { @Sendable file, error in
        guard let file else {
          continuation.resume(throwing: error ?? TiebaPhotoPickerError.loadFailed)
          return
        }
        do {
          try autoreleasepool {
            let options: [CFString: Any] = [
              kCGImageSourceCreateThumbnailFromImageAlways: true,
              kCGImageSourceCreateThumbnailWithTransform: true,
              kCGImageSourceThumbnailMaxPixelSize: 4096
            ]
            guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
                  let data = UIImage(cgImage: image).jpegData(compressionQuality: 0.9) else {
              throw TiebaPhotoPickerError.encodeFailed
            }
            try data.write(to: url, options: [.atomic, .completeFileProtection])
            if url.lastPathComponent.hasPrefix("reply_") {
              TiebaReplyPreview.cache(source: source, url: url)
            }
          }
          continuation.resume()
        } catch {
          continuation.resume(throwing: error)
        }
      }
    }
  }
}

@MainActor
enum TiebaPhotoPicker {
  /// 展示中的 delegate 由此处强持有。
  /// 改前症状：本枚举用「模拟主线程契约」——静态状态挂 nonisolated(unsafe)、两条早退路径包
  /// MainActor.assumeIsolated，而真正触碰 UIKit 的 host.present 反而没有保护（一半陷阱一半裸奔）。
  /// 改后行为：整个枚举 @MainActor 收口 —— 静态状态天然隔离、present 只能在主线程调用；
  /// 输出路径由主线程分配，文件转换在资源回调中进行。
  private static var activeDelegate: TiebaPhotoPickerDelegate?

  /// 展示单图选择器。completion 在主线程回调；取消回空串。
  static func presentSingleImage(
    completion: @escaping @MainActor @Sendable (Result<String, Error>) -> Void
  ) {
    presentImages(limit: 1, reply: false) { result in
      completion(result.map { $0.first?.absoluteString ?? "" })
    }
  }

  static func presentImages(limit: Int, reply: Bool = true,
    completion: @escaping @MainActor @Sendable (Result<[URL], Error>) -> Void
  ) {
    guard activeDelegate == nil else {
      completion(.failure(TiebaPhotoPickerError.alreadyPresenting))
      return
    }
    guard let host = TiebaTopViewController.find() else {
      completion(.failure(TiebaPhotoPickerError.noPresenter))
      return
    }
    // 独立配置（不传 photoLibrary:）——完全不需要相册权限，也不需要 asset
    // identifier；传 .shared() 才会把 app 与相册读取权限绑在一起。
    var configuration = PHPickerConfiguration()
    configuration.filter = .images
    configuration.selectionLimit = max(1, limit)
    if limit > 1 { configuration.selection = .ordered }
    // .current：系统不做格式转换，转码统一在落盘时做（见文件头）。
    configuration.preferredAssetRepresentationMode = .current

    let picker = PHPickerViewController(configuration: configuration)
    let delegate = TiebaPhotoPickerDelegate(reply: reply) { result in
      // 延后一拍释放 delegate：这个回调还在 delegate 的方法栈上，立即置 nil
      // 会在执行中释放 self。activeDelegate 是静态强引用，晚一拍清无副作用。
      // 延后一拍释放 delegate（这个回调还在 delegate 的方法栈上）：Task 落到下一个主 actor 轮次。
      Task { @MainActor in activeDelegate = nil }
      completion(result)
    }
    picker.delegate = delegate
    activeDelegate = delegate
    host.present(picker, animated: true)
  }

  static let draftDirectory: URL = {
    var folder = URL.applicationSupportDirectory.appendingPathComponent("ReplyDrafts", isDirectory: true)
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try? folder.setResourceValues(values)
    return folder
  }()

  static func outputURL(reply: Bool) -> URL {
    let directory = reply ? draftDirectory : TiebaFileSystem.cacheDirectory
    return directory.appendingPathComponent("\(reply ? "reply" : "portrait")_\(UUID().uuidString).jpg")
  }
}

// 选图时复用已有图源，恢复草稿时串行解码，避免九张原图同时进入内存。
private final class TiebaPreviewCache: @unchecked Sendable {
  let images = NSCache<NSURL, UIImage>()
  init() { images.countLimit = 12 }
}
enum TiebaReplyPreview {
  private static let store = TiebaPreviewCache()
  private static let queue = DispatchQueue(label: "tieba.reply.thumbnails", qos: .userInitiated)
  static func cache(source: CGImageSource, url: URL) {
    let opts: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceShouldCacheImmediately: true,
      kCGImageSourceThumbnailMaxPixelSize: 192
    ]
    if let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary) {
      store.images.setObject(UIImage(cgImage: cg), forKey: url as NSURL)
    }
  }
  static func load(_ url: URL, completion: @escaping @MainActor @Sendable (UIImage?) -> Void) {
    queue.async {
      if store.images.object(forKey: url as NSURL) == nil,
         let source = CGImageSourceCreateWithURL(url as CFURL, nil) {
        cache(source: source, url: url)
      }
      DispatchQueue.main.async { completion(store.images.object(forKey: url as NSURL)) }
    }
  }
}
