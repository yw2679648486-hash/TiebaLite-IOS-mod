// 「关注吧」信息流（fork 新增，移植自 Android FollowedForumFeedRepository）：
// 只显示已关注的吧里的帖子。
//
// - 关注的吧按等级排序后分批拉取（每批 8 个吧，最多 4 个并发，各取按回复时间排序的
//   第一页前 5 帖，跳过置顶）。
// - 记录已展示过的帖子及其最后回复时间：再次刷新只返回**新帖**和**有新回复的帖子**，
//   不会把没变化的帖子一遍遍重复刷出来；一批里新内容不够时自动往后多查几批吧。
// - 加载更多从上次停下的吧继续往后拉。
import Foundation

actor TiebaFollowedForumFeed {
  static let shared = TiebaFollowedForumFeed()

  struct Page: Sendable {
    var items: [TiebaTypedFeedItem]
    var hasMore: Bool
  }

  private static let forumsPerBatch = 8
  private static let threadsPerForum = 5
  private static let maxConcurrency = 4
  private static let minItemsPerLoad = 10
  private static let maxBatchesPerLoad = 3
  private static let maxSeen = 3000

  private var forumNames: [String] = []
  private var cursor = 0
  /// 帖子 id → 展示时的最后回复时间。
  private var seen: [String: Double] = [:]
  private var seenOrder: [String] = []

  /// 下拉刷新：重新获取关注列表，从优先级最高的吧开始查新内容。
  func refresh() async throws -> Page {
    forumNames = try await Self.loadFollowedForumNames()
    cursor = 0
    return await collectNew()
  }

  /// 加载更多：从上次停下的吧继续。
  func loadMore() async throws -> Page {
    if forumNames.isEmpty {
      forumNames = try await Self.loadFollowedForumNames()
      cursor = 0
    }
    return await collectNew()
  }

  private func collectNew() async -> Page {
    var result: [TiebaTypedFeedItem] = []
    var batches = 0
    while cursor < forumNames.count,
          batches < Self.maxBatchesPerLoad,
          result.count < Self.minItemsPerLoad {
      let end = min(cursor + Self.forumsPerBatch, forumNames.count)
      let batch = Array(forumNames[cursor..<end])
      cursor = end
      batches += 1
      let fetched = await Self.fetchBatch(batch)
      for item in fetched {
        let key = item.threadId.isEmpty ? item.id : item.threadId
        if let lastSeen = seen[key], item.lastTime <= lastSeen { continue }
        remember(key, lastTime: item.lastTime)
        result.append(item)
      }
    }
    var unique: [TiebaTypedFeedItem] = []
    var ids: Set<String> = []
    for item in result where ids.insert(item.id).inserted {
      unique.append(item)
    }
    unique.sort { $0.lastTime > $1.lastTime }
    return Page(items: unique, hasMore: cursor < forumNames.count)
  }

  private func remember(_ key: String, lastTime: Double) {
    if seen[key] == nil {
      seenOrder.append(key)
    }
    seen[key] = lastTime
    if seenOrder.count > Self.maxSeen {
      let overflow = seenOrder.count - Self.maxSeen
      for old in seenOrder.prefix(overflow) {
        seen[old] = nil
      }
      seenOrder.removeFirst(overflow)
    }
  }

  private static func loadFollowedForumNames() async throws -> [String] {
    let forums = try await TiebaFollowedForums.fetchAll()
    let sorted = forums
      .filter { $0.forumName.isEmpty == false }
      .sorted { $0.levelId > $1.levelId }
    return sorted.map { $0.forumName }
  }

  /// 有界并发：每次最多 maxConcurrency 个吧同时请求，避免短时间请求过多触发风控。
  private static func fetchBatch(_ names: [String]) async -> [TiebaTypedFeedItem] {
    var collected: [TiebaTypedFeedItem] = []
    var index = 0
    while index < names.count {
      let end = min(index + maxConcurrency, names.count)
      let chunk = Array(names[index..<end])
      index = end
      let chunkItems = await withTaskGroup(of: [TiebaTypedFeedItem].self) { group in
        for name in chunk {
          group.addTask { await fetchForum(name) }
        }
        var merged: [TiebaTypedFeedItem] = []
        for await items in group {
          merged.append(contentsOf: items)
        }
        return merged
      }
      collected.append(contentsOf: chunkItems)
    }
    return collected
  }

  private static func fetchForum(_ name: String) async -> [TiebaTypedFeedItem] {
    do {
      let page = try await TiebaForumFeedAPI.page(
        forumName: name,
        page: 1,
        sortType: 0,
        isGood: false,
        classifyId: nil,
        allowCachedSeed: false
      )
      let threads = page.threads.filter { $0.isTop == false }
      // 混排多个吧：像推荐流一样在卡片上标出所在的吧（吧页数据默认不显示吧徽章）。
      return threads.prefix(threadsPerForum).map { thread in
        var item = thread
        if item.forumName.isEmpty { item.forumName = name }
        item.showForumPill = true
        return item
      }
    } catch {
      return []
    }
  }
}
