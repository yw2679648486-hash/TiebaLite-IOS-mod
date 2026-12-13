// TiebaSearchViewController 的布局/外观片（由 TiebaSearchViewController.swift 拆出，逐字搬运；
// 成员跨文件可见性只在确实被引用的那一处放宽）。
//
import UIKit

extension TiebaSearchViewController {

  // MARK: - 顶部控件

  func setupSearchBar() {
    host = parent as? TiebaRouteHostViewController
    queryField.placeholder = "搜吧、搜贴、搜人"
    queryField.returnKeyType = .search
    queryField.autocorrectionType = .no
    queryField.autocapitalizationType = .none
    queryField.clearButtonMode = .whileEditing
    queryField.delegate = self
    queryField.addTarget(self, action: #selector(queryChanged), for: .editingChanged)
    queryField.addTarget(self, action: #selector(queryFocusChanged), for: [.editingDidBegin, .editingDidEnd])
    let submit = UIButton(type: .system)
    submit.setTitle("搜索", for: .normal)
    submit.addTarget(self, action: #selector(submitQuery), for: .touchUpInside)
    submit.setContentCompressionResistancePriority(.required, for: .horizontal)
    let row = UIStackView(arrangedSubviews: [queryField, submit])
    row.spacing = 8
    scopeControl.selectedSegmentIndex = activeTab.rawValue
    scopeControl.addTarget(self, action: #selector(scopeChanged), for: .valueChanged)
    row.translatesAutoresizingMaskIntoConstraints = false
    scopeControl.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(row)
    view.addSubview(scopeControl)
    let safe = view.safeAreaLayoutGuide
    NSLayoutConstraint.activate([
      row.topAnchor.constraint(equalTo: safe.topAnchor, constant: 4),
      row.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 16),
      row.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -16),
      row.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
      submit.widthAnchor.constraint(greaterThanOrEqualToConstant: 44),
      scopeControl.topAnchor.constraint(equalTo: row.bottomAnchor, constant: 8),
      scopeControl.leadingAnchor.constraint(equalTo: row.leadingAnchor),
      scopeControl.trailingAnchor.constraint(equalTo: row.trailingAnchor),
    ])
  }

  func setupSortButton() {
    rebuildSortMenu()
  }

  private func rebuildSortMenu() {
    let options: [(value: Int, title: String)] = [(5, "按时间"), (2, "按相关性")]
    let actions = options.map { option in
      UIAction(
        title: option.title,
        state: order == option.value ? .on : .off
      ) { [weak self] _ in
        guard let self, order != option.value else { return }
        order = option.value
        rebuildSortMenu()
        if !keyword.isEmpty { runSearch(reset: true) }
      }
    }
    sortItem.menu = UIMenu(title: "排序", children: actions)
    sortItem.accessibilityLabel = options.first { $0.value == order }?.title ?? "排序"
  }

  /// 右上角排序按钮的显示条件（原生 UIMenu 收入导航栏；不占内容区高度）。
  private var showsSortItem: Bool { hasSearched && activeTab == .thread }

  var screenRightBarItems: [UIBarButtonItem]? {
    showsSortItem ? [sortItem] : nil
  }

  /// 数据/选中态变化后向宿主重同步顶栏（排序按钮挂在宿主上）。
  func syncBarItems() {
    host?.syncNativeScreenChrome()
  }

  /// 主题变化：背景、空态、行色（行字典里的主题色是发布时注入的）一起重刷。
  func screenThemeDidChange() {
    view.backgroundColor = TiebaListAppearance.pageBackground
    stateView.isDark = TiebaChromeTheme.current.dark
    refreshSuggestionDisplay()
    if hasSearched, !list.isHidden {
      publish(fresh: true)
    }
    syncBarItems()
  }

  func updateChrome() {
    // 聚焦就进历史/建议区（含"搜索后再点搜索框改词"，输入中的联想词才有地方显示）；
    // 收起键盘（commit / 滚动列表）立刻回到结果列表。
    let editing = queryField.isFirstResponder
    let showHistory = !hasSearched || editing
    historyView.isHidden = !showHistory
    if showHistory {
      list.isHidden = true
      stateView.isHidden = true
    } else if let currentState {
      // 退出编辑态要把结果区按原状态放回来：只藏不还原（清空后又输入）会剩下
      // 整块空白——historyView 藏了、列表还被关着。
      showState(currentState)
    } else {
      showList()
    }
    syncBarItems()
  }

  func showState(_ state: TiebaState) {
    if case .loading = state {
      // 贴 tab 的真实行是信息流卡片 → thread 同形；吧/人 = 通用行
      stateView.skeletonVariant = activeTab == .thread ? .thread : .row
    }
    currentState = state
    stateView.state = state
    stateView.isHidden = !historyView.isHidden
    list.isHidden = true
  }

  func showList() {
    currentState = nil
    stateView.isHidden = true
    list.isHidden = false
  }
}
