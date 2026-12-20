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

  private var rotation = 0
  private var retry = [String]()
  private var order = "balanced"

  private struct Response: Sendable {
    let name: String
    let rows: [TiebaTypedFeedItem]?
  }

  // 不等待已超时的网络回调。离开本批后，迟到的结果无法更新列表或游标。
  private static func responses(_ names: [String], sort: Int, deadline: ContinuousClock.Instant)
    -> AsyncStream<Response> {
    AsyncStream { continuation in
      let worker = Task {
        await withTaskGroup(of: Response.self) { group in
          for name in names {
            group.addTask { Response(name: name, rows: await fetchForum(name, sort: sort)) }
          }
          for await value in group { continuation.yield(value) }
        }
        continuation.finish()
      }
      let timer = Task {
        do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
        continuation.finish()
      }
      continuation.onTermination = { _ in worker.cancel(); timer.cancel() }
    }
  }

  func fetch(refresh: Bool, previous: [TiebaTypedFeedItem], mode: String,
             manual: Bool, preview: @MainActor @Sendable ([TiebaTypedFeedItem], Set<String>) -> Void
  ) async throws -> Page {
    generation += 1
    let token = generation
    let uid = TiebaBackgroundSnapshot.shared.uid
    let same = owner == uid
    var queue = remaining
    var names = allowed
    var offset = same ? rotation : 0
    let selected = refresh || !same ? mode : order
    let pending = same ? retry : []
    if refresh || !same {
      let forums = try await TiebaFollowedForums.fetchAll()
      try validate(token, uid)
      if manual && same { TiebaFollowedForums.revalidateIfNeeded(uid: uid) }
      names.removeAll()
      queue = []
      let ranked = forums.sorted {
        if $0.levelId == $1.levelId { return $0.forumName < $1.forumName }
        return $0.levelId > $1.levelId
      }
      for forum in ranked {
        let name = forum.forumName
        if !name.isEmpty, names.insert(name).inserted { queue.append(name) }
      }
      if selected != "level", queue.count > 4 {
        let fixed = selected == "balanced" ? 2 : 0
        let tail = Array(queue.dropFirst(fixed))
        let start = offset % tail.count
        queue = Array(queue.prefix(fixed)) + Array(tail.dropFirst(start)) + Array(tail.prefix(start))
        offset = (start + 4 - fixed) % tail.count
      }
      let failed = Set(pending)
      queue = pending.filter { names.contains($0) } + queue.filter { !failed.contains($0) }
    }
    let rankedNamesForSort = selected == "level" ? Array(queue.prefix(12)) : []
    var seen = [String: Double]()
    for item in previous {
      seen[item.feedIdentity] = selected == "new" ? item.createTime : item.lastTime
    }
    var items = [TiebaTypedFeedItem]()
    var failed = [String]()
    var successes = 0
    var shown = 0
    let byCreation = selected == "new"
    let deadline = ContinuousClock.now.advanced(by: .seconds(10))
    let ads = TiebaPreferenceSnapshot.bool("filterAdThreads", default: true)
    let budget = TiebaPowerBudget.current
    let rounds = budget.hot ? 1 : budget.saving || budget.constrained ? 2 : 3
    for _ in 0..<rounds {
      guard !queue.isEmpty, ContinuousClock.now < deadline else { break }
      let batch = Array(queue.prefix(budget.saving || budget.constrained ? 2 : 4))
      queue.removeFirst(batch.count)
      var outstanding = Set(batch)
      for await response in Self.responses(batch, sort: byCreation ? 1 : 0, deadline: deadline) {
        try validate(token, uid)
        guard let rows = response.rows else { continue }
        outstanding.remove(response.name)
        successes += 1
        for item in TiebaFeedFilter.visible(rows, filterAds: ads) {
          let time = byCreation ? item.createTime : item.lastTime
          if let old = seen[item.feedIdentity], old >= time { continue }
          seen[item.feedIdentity] = time
          items.append(item)
        }
        if refresh && shown == 0 && !items.isEmpty && selected != "level" {
          shown = items.count
          await preview(items, names)
        }
      }
      failed.append(contentsOf: batch.filter { outstanding.contains($0) })
      if items.count >= 5 { break }
    }
    try validate(token, uid)
    if successes == 0 && !failed.isEmpty && (refresh || queue.isEmpty) {
      throw URLError(.cannotLoadFromNetwork)
    }
    owner = uid
    rotation = offset
    order = selected
    // 失败的吧可单独补拉一次，避免触底后无限重试。
    let newFailures = failed.filter { !pending.contains($0) }
    retry = pending.filter { queue.contains($0) } + newFailures
    remaining = newFailures + queue
    allowed = names
    var rank = [String: Int]()
    for (index, name) in rankedNamesForSort.enumerated() { rank[name] = index }
    let sorted = items.uniqueThreads().sorted { a, b in
      if selected == "level", a.forumName != b.forumName {
        return (rank[a.forumName] ?? Int.max) < (rank[b.forumName] ?? Int.max)
      }
      return byCreation ? a.createTime > b.createTime : a.lastTime > b.lastTime
    }
    return Page(items: sorted, hasMore: !remaining.isEmpty, forums: names, failures: failed.count)
  }

  private func validate(_ token: Int, _ uid: String) throws {
    guard !Task.isCancelled, generation == token, uid == TiebaBackgroundSnapshot.shared.uid else {
      throw CancellationError()
    }
  }

  private static func fetchForum(_ name: String, sort: Int) async -> [TiebaTypedFeedItem]? {
    do {
      let page = try await TiebaForumFeedAPI.preview(name, sort: sort)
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
