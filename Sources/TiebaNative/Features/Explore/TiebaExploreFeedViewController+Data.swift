// 发现流控制器 · 数据面（纯强类型 TiebaTypedFeedItem，零 [String: Any]）
import UIKit

extension TiebaExploreFeedViewController {
  // MARK: - 数据

  func reload() {
    guard !isLoading else {
      cancelPendingTopAnchorRefresh()
      list.endRefreshing()
      return
    }
    if segment.requiresLogin, !isLoggedIn {
      cancelPendingTopAnchorRefresh()
      list.endRefreshing()
      showState(.login(text: "请先登录", secondary: "登录后查看关注动态"), animated: true)
      return
    }
    isLoadingMore = false
    loadGeneration += 1
    let generation = loadGeneration
    let uid = feedOwner
    isLoading = true
    if items.isEmpty { showState(.loading) }
    Task { @MainActor in
      defer {
        if generation == loadGeneration {
          isLoading = false
          isUserRefresh = false
          list.endRefreshing()
        }
      }
      guard uid == TiebaBackgroundSnapshot.shared.uid, generation == loadGeneration else { return }
      do {
        let result = try await fetch(page: 1)
        guard generation == loadGeneration, uid == TiebaBackgroundSnapshot.shared.uid else { return }
        pageTag = result.pageTag
        if segment == .followedForums {
          // 「关注吧」刷新只返回新帖/有新回复的帖（同 Android）：新的顶到最前，
          // 旧的留在下面；没有新内容就保持原列表并提示。
          let kept = TiebaFeedFilter.visible(
            items.filter { result.forums.contains($0.forumName) },
            filterAds: TiebaPreferenceSnapshot.bool("filterAdThreads", default: true))
          if list.isAtTop || items.isEmpty {
            items = (result.items + kept).uniqueThreads()
          } else {
            items = (kept + result.items).uniqueThreads()
          }
          if result.failures > 0 {
            TiebaStatusPill.shared.show(message: "部分吧加载失败，下拉重试", style: .info)
          } else if result.items.isEmpty, !kept.isEmpty {
            TiebaStatusPill.shared.show(message: "暂无新动态", style: .info)
          }
        } else {
          items = result.items.uniqueThreads()
        }
        hasMore = result.hasMore
        page = 2
        lastLoadedAt = Date()
        isLoadingMore = false
        TiebaFeedAPI.saveSnapshot(items, segment: segment.rawValue)
        if segment == .followedForums && !list.isAtTop { publishInPlace() }
        else { publishFresh() }
        if items.isEmpty {
          cancelPendingTopAnchorRefresh()
          showState(emptyState, animated: true)
        } else {
          list.footerState = hasMore ? .more : .none
          showList()
        }
        if isUserRefresh { TiebaSceneHaptics.fire("action-success") }
      } catch {
        guard generation == loadGeneration, uid == TiebaBackgroundSnapshot.shared.uid else { return }
        cancelPendingTopAnchorRefresh()
        if items.isEmpty {
          showState(.error(message: error.localizedDescription), animated: true)
        } else {
          TiebaStatusPill.shared.show(message: "加载失败", style: .error)
        }
        if isUserRefresh { TiebaSceneHaptics.fire("action-fail") }
      }
    }
  }

  func loadMore() {
    guard feedOwner == TiebaBackgroundSnapshot.shared.uid, hasMore, !isLoading, !isLoadingMore, page > 1 else { return }
    isLoadingMore = true
    list.footerState = .loading
    let generation = loadGeneration
    let uid = TiebaBackgroundSnapshot.shared.uid
    Task { @MainActor in
      var didFail = false
      defer {
        if generation == loadGeneration {
          isLoadingMore = false
          list.footerState = didFail ? .retry : (hasMore ? .more : .none)
        }
      }
      do {
        let result = try await fetch(page: page)
        guard uid == TiebaBackgroundSnapshot.shared.uid, generation == loadGeneration else { return }
        page += 1
        pageTag = result.pageTag
        hasMore = result.hasMore
        items = (items + result.items).uniqueThreads()
        if result.failures > 0 {
          TiebaStatusPill.shared.show(message: "部分吧加载失败，下拉重试", style: .info)
        }
        if segment == .followedForums {
          TiebaFeedAPI.saveSnapshot(items, segment: segment.rawValue)
        }
        publishFresh()
      } catch {
        guard uid == TiebaBackgroundSnapshot.shared.uid, generation == loadGeneration else { return }
        didFail = true
        TiebaStatusPill.shared.show(message: "加载失败", style: .error)
      }
    }
  }

  struct FetchResult {
    var items: [TiebaTypedFeedItem] = []
    var hasMore = false
    var pageTag = ""
    var forums = Set<String>()
    var failures = 0
  }

  func fetch(page: Int) async throws -> FetchResult {
    let filterAds = TiebaPreferenceSnapshot.bool("filterAdThreads", default: true)
    let loadType = page == 1 ? 1 : 2
    var result = FetchResult()
    switch segment {
    case .personalized:
      let page1 = try await TiebaFeedAPI.personalized(loadType: loadType, page: page)
      result.items = TiebaFeedFilter.visible(page1.items, filterAds: filterAds)
      result.hasMore = page1.hasMore
    case .concern:
      guard isLoggedIn else { return result }
      let page1 = try await TiebaFeedAPI.userLike(
        pageTag: page == 1 ? "" : pageTag,
        loadType: loadType
      )
      result.items = TiebaFeedFilter.visible(page1.items, filterAds: filterAds)
      result.hasMore = page1.hasMore
      result.pageTag = page1.pageTag
    case .followedForums:
      guard isLoggedIn else { return result }
      let generation = loadGeneration
      let owner = TiebaBackgroundSnapshot.shared.uid
      let mode = TiebaPreferences.string("followedFeedOrder",
        allowed: ["balanced", "reply", "new", "level"], default: "balanced")
      let feed = try await followedFeed.fetch(refresh: page == 1, previous: items,
        mode: mode, manual: isUserRefresh) { [weak self] rows, names in
        guard let self, generation == self.loadGeneration, owner == TiebaBackgroundSnapshot.shared.uid,
              self.items.isEmpty || self.list.isAtTop else { return }
        let kept = TiebaFeedFilter.visible(self.items.filter { names.contains($0.forumName) }, filterAds: filterAds)
        self.items = (rows + kept).uniqueThreads()
        self.publishInPlace()
        self.showList()
      }
      result.forums = feed.forums
      result.failures = feed.failures
      result.items = TiebaFeedFilter.visible(feed.items, filterAds: filterAds)
      result.hasMore = feed.hasMore
    }
    return result
  }

  func seedItems() -> [TiebaTypedFeedItem]? {
    let snapshot = TiebaFeedAPI.cachedSnapshot(segment: segment.rawValue)
    guard !snapshot.isEmpty else { return nil }
    let filtered = TiebaFeedFilter.visible(
      snapshot,
      filterAds: TiebaPreferenceSnapshot.bool("filterAdThreads", default: true)
    )
    return filtered.isEmpty ? nil : filtered.uniqueThreads()
  }

  // MARK: - 强类型发布

  func rowSignature() -> String {
    let options = TiebaTypedFeedRowOptions.current()
    return "\(options.fontScale)#\(options.hideMedia)#\(options.showIpLocation)"
      + "#\(options.showBothUsername)#\(options.timestampStyle)#\(options.imageGridLayout)#\(expandedIds.count)"
  }

  func republishIfPreferencesChanged() {
    guard !items.isEmpty else { return }
    let oldCount = items.count
    items = TiebaFeedFilter.visible(items, filterAds: TiebaPreferenceSnapshot.bool("filterAdThreads", default: true))
    guard items.count != oldCount || rowSignature() != lastRowSignature else { return }
    publishFresh()
    if items.isEmpty { showState(emptyState) }
  }

  func contentSizeDidChange() {
    guard isViewLoaded else { return }
    TiebaTypography.invalidateForSystemContentSizeCategoryChange()
    publishFresh()
  }

  func publishFresh() {
    lastRowSignature = rowSignature()
    driver.publishTypedFeed(fresh: true, makeInputs: { [weak self] in self?.makeTypedInputs() ?? [] })
  }

  func publishInPlace() {
    lastRowSignature = rowSignature()
    driver.publishTypedFeed(fresh: false, makeInputs: { [weak self] in self?.makeTypedInputs() ?? [] })
  }

  func makeTypedInputs() -> [TiebaTypedFeedRowInput] {
    let options = TiebaTypedFeedRowOptions.current(
      closeMenuOptions: ["dislike", "block", "block-forum", "copy-title"],
      imageContextMenu: true,
      cardContextMenu: true
    )
    return items.map { item in
      TiebaTypedFeedRowInput(
        item: item,
        options: options,
        expanded: expandedIds.contains(item.id)
      )
    }
  }
}
