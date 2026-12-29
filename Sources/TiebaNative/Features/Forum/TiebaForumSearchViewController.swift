// 吧内搜索（旧实现）：搜索框 + 排序/筛选
// 菜单（UIMenu）+ 吧维度历史 + 结果（信息流卡片；回复类结果直达那一楼或那条评论）。
import UIKit

final class TiebaForumSearchViewController: UIViewController, TiebaNativeScreen {
  private let forumName: String
  private let forumId: String

  var screenTitle: String? { "搜索\(forumName)吧" }

  /// 搜索框放在页内（与全站搜索同口径）。原先直接写宿主的 titleView，
  /// 宿主同步标题栏时会按协议声明把它清掉，于是整页没有搜索的地方。
  private let queryField = UISearchTextField(frame: .zero)
  private let queryRow = UIStackView()
  private let toolRow = UIStackView()
  private let sortButton = UIButton(type: .system)
  private let filterButton = UIButton(type: .system)
  private let historyView = TiebaSearchHistoryView()
  private let list = TiebaKindListContentView()
  /// 整页发布驱动（页键 = forum-search-<seq>）：测量在后台，旧实现后到不覆盖新页。
  private lazy var driver = TiebaRowPageDriver(list: list, keyPrefix: "forum-search")
  private let stateView = TiebaStateContentView()
  private let pill = TiebaPhotoBrowserPillView()

  private var hits: [TiebaSearchAPI.PostHit] = []
  /// 点过「加载更多」的长文，和正在提交点赞的帖子。
  private var expandedIds: Set<String> = []
  private var likesInFlight: Set<String> = []
  private var history: [TiebaSearchHistory.Item] = []
  private var keyword = ""
  private var hasSearched = false
  private var sortType = 1
  private var filterType = 2
  private var sources: [TiebaSearchAPI.PostSource] = []
  /// 按时间排时，比主力那一路当前页更早的结果先留着，等翻到那段时间再放出来。
  private var held: [TiebaSearchAPI.PostHit] = []
  private var hasMore = false
  private var isLoading = false
  private var requestSeq = 0
  private var isUserRefresh = false
  private var historyExpanded = true

  private static let maxHistory = 10

  init(name: String, forumId: String) {
    self.forumName = name
    self.forumId = forumId.isEmpty ? name : forumId
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = TiebaListAppearance.pageBackground
    setupQueryRow()
    historyView.emptyText = "搜索本吧的帖子"
    setupToolButtons()
    historyView.onSelect = { [weak self] text in self?.commit(text) }
    historyView.onDelete = { [weak self] text in self?.confirmDeleteHistory(text) }
    historyView.onClear = { [weak self] in self?.clearHistory() }
    historyView.onToggleExpand = { [weak self] in
      guard let self else { return }
      historyExpanded.toggle()
      refreshHistory()
    }
    stateView.isDark = TiebaChromeTheme.current.dark
    stateView.onButtonPress = { [weak self] _ in self?.runSearch(reset: true) }
    // 吧内搜索骨架：thread 卡片（旧实现同款：6 行、thread 变体）
    stateView.skeletonVariant = .thread
    stateView.skeletonCount = 6
    list.onListEvent = { [weak self] event in self?.handleEvent(event) }

    for subview in [queryRow, toolRow, historyView, list, stateView, pill] as [UIView] {
      subview.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(subview)
    }
    toolRow.axis = .horizontal
    toolRow.spacing = 12
    toolRow.alignment = .center
    toolRow.addArrangedSubview(sortButton)
    toolRow.addArrangedSubview(filterButton)
    toolRow.addArrangedSubview(UIView())
    NSLayoutConstraint.activate([
      queryRow.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
      queryRow.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
      queryRow.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 4),
      queryRow.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
      toolRow.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
      toolRow.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
      toolRow.topAnchor.constraint(equalTo: queryRow.bottomAnchor, constant: 8),
      toolRow.heightAnchor.constraint(equalToConstant: 34),
      historyView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      historyView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      historyView.topAnchor.constraint(equalTo: toolRow.bottomAnchor),
      historyView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
      list.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      list.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      list.topAnchor.constraint(equalTo: toolRow.bottomAnchor),
      list.bottomAnchor.constraint(equalTo: view.bottomAnchor),
      stateView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      stateView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      stateView.topAnchor.constraint(equalTo: toolRow.bottomAnchor),
      stateView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
      pill.centerXAnchor.constraint(equalTo: view.centerXAnchor),
      pill.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -16),
      pill.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, multiplier: 0.82),
      pill.widthAnchor.constraint(lessThanOrEqualToConstant: TiebaLayout.floatingMaxWidth),
    ])
    list.isHidden = true
    stateView.isHidden = true
    refreshHistory()
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    // 首次进入才弹键盘，从帖子返回时保留搜索结果和阅读位置。
    if !hasSearched { queryField.becomeFirstResponder() }
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    // 行宽契约 = 列表宽 − 2×horizontalInset（内缩含内容列居中留白）。
    driver.updateWidth(list.bounds.width - list.horizontalInset * 2)
    list.contentInsetBottom = view.safeAreaInsets.bottom + 16
  }

  // MARK: - 顶部控件

  private func setupQueryRow() {
    queryField.placeholder = "搜索吧内帖子"
    queryField.returnKeyType = .search
    queryField.autocorrectionType = .no
    queryField.autocapitalizationType = .none
    queryField.clearButtonMode = .whileEditing
    queryField.delegate = self
    let submit = UIButton(type: .system)
    submit.setTitle("搜索", for: .normal)
    submit.addTarget(self, action: #selector(submitQuery), for: .touchUpInside)
    submit.setContentCompressionResistancePriority(.required, for: .horizontal)
    submit.widthAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
    queryRow.spacing = 8
    queryRow.addArrangedSubview(queryField)
    queryRow.addArrangedSubview(submit)
  }

  @objc private func submitQuery() {
    // 输入法还没上屏的字也算进去。
    if queryField.markedTextRange != nil { queryField.unmarkText() }
    commit(queryField.text ?? "")
  }

  private func setupToolButtons() {
    for button in [sortButton, filterButton] {
      var config = UIButton.Configuration.tinted()
      config.image = UIImage(systemName: "chevron.down")
      config.imagePlacement = .trailing
      config.imagePadding = 4
      config.cornerStyle = .capsule
      config.buttonSize = .small
      button.configuration = config
      button.showsMenuAsPrimaryAction = true
    }
    rebuildMenus()
  }

  private func rebuildMenus() {
    let sorts: [(value: Int, title: String)] = [(1, "按时间"), (2, "按相关性")]
    let filters: [(value: Int, title: String)] = [(2, "全部"), (1, "仅主题贴"), (3, "仅回复")]
    sortButton.menu = UIMenu(children: sorts.map { option in
      UIAction(title: option.title, state: sortType == option.value ? .on : .off) { [weak self] _ in
        guard let self, sortType != option.value else { return }
        sortType = option.value
        rebuildMenus()
        if hasSearched { runSearch(reset: true) }
      }
    })
    filterButton.menu = UIMenu(children: filters.map { option in
      UIAction(title: option.title, state: filterType == option.value ? .on : .off) { [weak self] _ in
        guard let self, filterType != option.value else { return }
        filterType = option.value
        rebuildMenus()
        if hasSearched { runSearch(reset: true) }
      }
    })
    var sortConfig = sortButton.configuration
    sortConfig?.title = sorts.first { $0.value == sortType }?.title ?? "排序"
    sortConfig?.image = UIImage(systemName: "arrow.up.arrow.down")
    sortButton.configuration = sortConfig
    var filterConfig = filterButton.configuration
    filterConfig?.title = filters.first { $0.value == filterType }?.title ?? "筛选"
    // 先取值再写回：同一 Optional 存储的读写重叠会触发独占访问错误（Swift 5/6 都报）。
    let filterTitle = filterConfig?.title
    filterConfig?.image = filterTitle == nil ? nil : UIImage(systemName: "line.3.horizontal.decrease.circle")
    filterButton.configuration = filterConfig
  }

  // MARK: - 历史

  private func refreshHistory() {
    history = TiebaSearchHistory.load(forumId: forumId, limit: Self.maxHistory)
    historyView.configure(
      suggestions: [],
      history: history,
      expanded: historyExpanded
    )
  }

  private func confirmDeleteHistory(_ text: String) {
    let alert = UIAlertController(
      title: "删除搜索历史",
      message: "确定删除“\(text)”？",
      preferredStyle: .alert
    )
    alert.addAction(UIAlertAction(title: "取消", style: .cancel))
    alert.addAction(UIAlertAction(title: "删除", style: .destructive) { [weak self] _ in
      guard let self else { return }
      history = TiebaSearchHistory.remove(keyword: text, forumId: forumId, limit: Self.maxHistory)
      refreshHistory()
    })
    present(alert, animated: true)
  }

  private func clearHistory() {
    TiebaSceneHaptics.fire("press")
    TiebaSearchHistory.clear(forumId: forumId)
    refreshHistory()
  }

  // MARK: - 搜索

  private func commit(_ text: String) {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    queryField.text = trimmed
    queryField.resignFirstResponder()
    keyword = trimmed
    hasSearched = true
    historyView.isHidden = true
    list.isHidden = true
    stateView.isHidden = true
    (parent as? TiebaRouteHostViewController)?.syncNativeScreenChrome()
    runSearch(reset: true)
    // 历史写盘（3 条写 + 重读）不在主线程同步跑；回来后只更内存副本。
    Task { @MainActor in
      history = await TiebaSearchHistory.append(keyword: trimmed, forumId: forumId, limit: Self.maxHistory)
    }
  }

  private func showState(_ state: TiebaState) {
    stateView.state = state
    stateView.isHidden = false
    list.isHidden = true
  }

  private func showList() {
    // 数据到手 ≠ 行能画：整页测量在后台跑，提前让位就是状态视图先消失、正文空白。
    list.revealWhenReady { [weak self] in
      self?.stateView.isHidden = true
      self?.list.isHidden = false
    }
  }

  private func runSearch(reset: Bool) {
    guard !keyword.isEmpty, !forumName.isEmpty else { return }
    if reset {
      sources = TiebaSearchAPI.postSources(sortType: sortType, filterType: filterType)
      held = []
    }
    requestSeq += 1
    let seq = requestSeq
    isLoading = true
    if reset {
      hits = []
      expandedIds = []
      publish(fresh: true)
      showState(.loading)
    }
    Task { @MainActor in
      defer {
        if seq == requestSeq {
          isLoading = false
          list.endRefreshing()
          isUserRefresh = false
        }
      }
      do {
        // 服务端会重复回同一页：一轮没有新内容就接着取，最多三轮。
        for _ in 0..<3 {
          // 页码只在成功后提交，失败可以原样重试。
          var next = sources
          let pages = try await TiebaSearchAPI.nextPosts(
            keyword: keyword, forumName: forumName, sources: &next)
          guard seq == requestSeq else { return }
          sources = next
          let count = hits.count
          merge(pages)
          if hits.count > count || !sources.contains(where: \.hasMore) { break }
        }
        hasMore = sources.contains(where: \.hasMore)
        publish(fresh: reset)
        if hits.isEmpty {
          showState(.empty(
            image: "doc.text.magnifyingglass",
            text: "未找到相关内容",
            secondary: "换个关键词试试吧"
          ))
        } else {
          list.footerState = hasMore ? .more : .none
          showList()
          if isUserRefresh { TiebaSceneHaptics.fire("toggle") }
        }
      } catch {
        guard seq == requestSeq else { return }
        if hits.isEmpty {
          showState(.error(message: error.localizedDescription))
        } else {
          // 失败也要复位页脚：loadMore 把页脚设成了 .loading，没人复位就会永远
          // 停在转圈上，"加载更多"再也回不来（用户 2026-09-15 报的那个观感）。
          list.footerState = hasMore ? .more : .none
          pill.showResult(success: false, text: "加载失败")
        }
      }
    }
  }

  /// 把各路结果去重后接到列表末尾。
  private func merge(_ pages: [[TiebaSearchAPI.PostHit]?]) {
    var known = Set((hits + held).map(\.id))
    let groups = pages.map { ($0 ?? []).filter { known.insert($0.id).inserted } }
    if sortType == 1 {
      held = (held + groups.joined()).sorted { $0.item.createTime > $1.item.createTime }
      // 主力还有下一页时，只放出它已经覆盖到的时间段，后面才不会乱序。
      let floor = sources.first?.hasMore == true
        ? (pages.first ?? nil)?.map(\.item.createTime).min() ?? 0 : 0
      let split = held.firstIndex { $0.item.createTime < floor } ?? held.count
      hits.append(contentsOf: held.prefix(split))
      held.removeFirst(split)
      return
    }
    // 按相关性排时没有可比的分数：每两条主结果夹一条补充的回复。
    let extras = groups.dropFirst().flatMap { $0 }
    var rest = extras[...]
    for (index, hit) in (groups.first ?? []).enumerated() {
      hits.append(hit)
      if index % 2 == 1, let extra = rest.popFirst() { hits.append(extra) }
    }
    hits.append(contentsOf: rest)
  }

  private func loadMore() {
    guard hasMore, !isLoading else { return }
    list.footerState = .loading
    runSearch(reset: false)
  }

  // MARK: - 发布行

  /// 与全站搜索、信息流同一套卡片：作者、时间、正文、配图、回复与点赞数。
  private func makeTypedRows() -> [TiebaTypedKindRow] {
    let threadOptions = TiebaTypedFeedRowOptions.current(closeMenuOptions: [], cardContextMenu: false)
    var replyOptions = threadOptions
    // 接口不给回复的点赞、回复数，操作栏只会是一排 0。
    replyOptions.hideActions = true
    return hits.map { hit in
      .feed(TiebaTypedFeedRowInput(
        item: hit.item,
        options: hit.kind == .thread ? threadOptions : replyOptions,
        expanded: expandedIds.contains(hit.id),
        timeType: "create",
        highlightQuery: keyword,
        flushContent: true
      ))
    }
  }

  // MARK: - 事件

  private func handleEvent(_ event: TiebaKindListEvent) {
    switch event {
    case .rowTap(let index, let region, let actionIndex):
      guard hits.indices.contains(index) else { return }
      handleTap(hits[index], region: region, actionIndex: actionIndex)
    case .mediaAction(let index, _, let action, let url, let originURL):
      guard hits.indices.contains(index) else { return }
      let source = originURL.flatMap { $0.isEmpty ? nil : $0 } ?? url ?? ""
      guard !source.isEmpty else { return }
      if action == "save-image" {
        TiebaFeedImageActions.save(url: source, forumName: forumName, presenter: self)
      } else {
        TiebaFeedImageActions.share(
          url: source, forumName: forumName, presenter: self,
          sourceRect: CGRect(x: view.bounds.midX, y: view.bounds.maxY - 40, width: 1, height: 1)
        )
      }
    case .reachEnd, .footerTap:
      loadMore()
    case .refreshRequested:
      isUserRefresh = true
      runSearch(reset: true)
    default:
      break
    }
  }

  private func handleTap(_ hit: TiebaSearchAPI.PostHit, region: String, actionIndex: Int?) {
    switch region {
    case "avatar":
      guard !hit.item.authorId.isEmpty else { return }
      TiebaSceneHaptics.fire("press")
      TiebaNavigator.shared.navigate(.user(uid: hit.item.authorId))
    case "showMore":
      guard expandedIds.insert(hit.id).inserted else { return }
      TiebaSceneHaptics.fire("toggle")
      publish(fresh: false)
    case "quote":
      TiebaSceneHaptics.fire("press")
      TiebaNavigator.shared.navigate(.thread(id: hit.threadId))
    case "action" where actionIndex == 1:
      let url = "https://tieba.baidu.com/p/\(hit.threadId)"
      let title = hit.item.title
      TiebaShareSheet.present(text: title.isEmpty ? url : "\(title)\n\(url)", from: self)
    case "action" where actionIndex == 2:
      toggleLike(hit)
    default:
      openPost(hit)
    }
  }

  /// 主题帖直接打开；楼层回复定位到那一楼；楼中楼打开评论详情并定位到那条。
  private func openPost(_ hit: TiebaSearchAPI.PostHit) {
    TiebaSceneHaptics.fire("press")
    switch hit.kind {
    case .thread:
      TiebaNavigator.shared.navigate(.thread(id: hit.threadId))
    case .reply:
      TiebaNavigator.shared.navigate(
        .thread(id: hit.threadId, postId: hit.postId.isEmpty ? nil : hit.postId))
    case .comment:
      TiebaNavigator.shared.navigate(
        .subposts(
          threadId: hit.threadId, postId: hit.postId,
          // 没有编号时 forumId 存的是吧名（历史记录的键），不能当编号传。
          forumId: Int64(forumId) == nil ? "" : forumId, floor: nil,
          threadAuthorId: "", forumName: forumName,
          threadTitle: hit.item.originThread?.title ?? "", focusId: hit.commentId
        )
      )
    }
  }

  private func toggleLike(_ hit: TiebaSearchAPI.PostHit) {
    guard !TiebaBackgroundSnapshot.shared.bduss.isEmpty else {
      TiebaNavigator.shared.navigate(.login)
      return
    }
    guard likesInFlight.insert(hit.id).inserted else { return }
    let next = !hit.item.hasAgree
    TiebaSceneHaptics.fire("like")
    applyLike(hit.id, next)
    Task { @MainActor in
      defer { likesInFlight.remove(hit.id) }
      do {
        try await TiebaThreadActionAPI.setAgree(
          threadId: hit.threadId, postId: hit.threadId, agree: next)
        TiebaSceneHaptics.fire("action-success")
      } catch {
        // 接口不给「我赞过没有」，点到已赞过的帖子算成功。
        if let error = error as? TiebaViewModelError, error.message.contains("点过赞") { return }
        TiebaSceneHaptics.fire("action-fail")
        applyLike(hit.id, !next)
        pill.showResult(success: false, text: "点赞失败，请稍后重试")
      }
    }
  }

  private func applyLike(_ id: String, _ liked: Bool) {
    guard let index = hits.firstIndex(where: { $0.id == id }) else { return }
    hits[index].item.hasAgree = liked
    hits[index].item.zanNum = max(0, hits[index].item.zanNum + (liked ? 1 : -1))
    publish(fresh: false)
  }

  private func publish(fresh: Bool) {
    driver.publishTypedRows(fresh: fresh, makeRows: { [weak self] in self?.makeTypedRows() ?? [] })
  }
}

// MARK: - UITextFieldDelegate

extension TiebaForumSearchViewController: UITextFieldDelegate {
  func textFieldDidBeginEditing(_ textField: UITextField) {
    // 提交搜索时 commit 把历史区 isHidden=true，此后无任何代码置回——重新聚焦即恢复入口，
    // 否则改词/清空/失败重试都再也拿不回「全部/收起/清空」。
    historyView.isHidden = false
    list.isHidden = true
    stateView.isHidden = true
  }

  func textFieldDidEndEditing(_ textField: UITextField) {
    // 收起键盘：搜过就回结果（历史区让位），没搜过就留在历史区。
    if hasSearched {
      historyView.isHidden = true
      // 最后一次发布是 0 行页时 showList() 的 reveal 会永远挂在 pendingReveal 上（列表/空态/历史
      // 三者全隐藏 ⇒ 整页空白，只能靠再次聚焦脱身），这里按命中数直接给空态。
      if hits.isEmpty, isLoading {
        showState(.loading)
      } else if hits.isEmpty {
        showState(.empty(
          image: "doc.text.magnifyingglass",
          text: "未找到相关内容",
          secondary: "换个关键词试试吧"
        ))
      } else {
        showList()
      }
    }
  }

  func textFieldShouldReturn(_ textField: UITextField) -> Bool {
    submitQuery()
    return false
  }
}
