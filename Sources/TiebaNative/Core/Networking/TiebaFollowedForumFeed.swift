import Foundation

// 每个列表持有独立游标，按已显示的记录判重。请求失败不提交游标。
actor TiebaFollowedForumFeed {
  struct Page: Sendable {
    var items: [TiebaTypedFeedItem]
    var hasMore: Bool
    var forums: Set<String>
    var failures: Int
  }

  private var remaining: [String] = []
  private var allowed = Set<String>()
  private var owner: String?
  private var generation = 0

  func fetch(refresh: Bool, previous: [TiebaTypedFeedItem]) async throws -> Page {
    generation += 1
    let token = generation
    let uid = TiebaBackgroundSnapshot.shared.uid
    var queue = remaining
    var names = allowed
    if refresh || owner != uid {
      let forums = try await TiebaFollowedForums.fetchAll()
      try validate(token, uid)
      names.removeAll()
      queue = []
      for forum in forums.sorted(by: { $0.levelId > $1.levelId }) {
        let name = forum.forumName
        if !name.isEmpty, names.insert(name).inserted { queue.append(name) }
      }
    }
    var seen: [String: Double] = [:]
    for item in previous { seen[item.feedIdentity] = item.lastTime }
    var items: [TiebaTypedFeedItem] = []
    var failures = 0
    var successes = 0
    for _ in 0..<3 {
      if queue.isEmpty { break }
      let batch = Array(queue.prefix(4))
      queue.removeFirst(batch.count)
      let results = await withTaskGroup(of: [TiebaTypedFeedItem]?.self) { group in
        for name in batch {
          group.addTask { await Self.fetchForum(name) }
        }
        var pages: [[TiebaTypedFeedItem]?] = []
        for await result in group { pages.append(result) }
        return pages
      }
      try validate(token, uid)
      for result in results {
        guard let result else { failures += 1; continue }
        successes += 1
        for item in result {
          if let time = seen[item.feedIdentity], item.lastTime <= time { continue }
          items.append(item)
        }
      }
      if items.count >= 5 || successes == 0 { break }
    }
    if successes == 0 && failures > 0 { throw URLError(.cannotLoadFromNetwork) }
    try validate(token, uid)
    owner = uid
    remaining = queue
    allowed = names
    let sorted = items.uniqueThreads().sorted { $0.lastTime > $1.lastTime }
    return Page(items: sorted, hasMore: !queue.isEmpty, forums: names, failures: failures)
  }

  private func validate(_ token: Int, _ uid: String) throws {
    guard generation == token, uid == TiebaBackgroundSnapshot.shared.uid else {
      throw CancellationError()
    }
  }

  private static func fetchForum(_ name: String) async -> [TiebaTypedFeedItem]? {
    do {
      let page = try await TiebaForumFeedAPI.preview(name)
      return page.threads.filter { !$0.isTop }.prefix(5).map { thread in
        var item = thread
        if item.forumName.isEmpty { item.forumName = name }
        item.showForumPill = true
        return item
      }
    } catch {
      return nil
    }
  }
}
