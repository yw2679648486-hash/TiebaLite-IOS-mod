// 回帖表情面板（fork 新增，对应 Android ReplyPage 的 EmoticonPanel）。
//
// 作为输入框的 inputView 替换键盘；点一个表情就在光标处插入 `#(名字)`，
// 发出后服务端按名字渲染成贴吧经典表情。图片走与帖子正文相同的地址与 Nuke 缓存。
import Nuke
import UIKit

final class TiebaEmoticonPanel: UIView, UICollectionViewDataSource, UICollectionViewDelegate {
  /// 经典表情（编号 1…50，与 TiebaViewModelMapper.emoticonNameMap 一致，按编号排列）。
  static let names: [String] = [
    "呵呵", "哈哈", "吐舌", "啊", "酷", "怒", "开心", "汗", "泪", "黑线",
    "鄙视", "不高兴", "真棒", "钱", "疑问", "阴险", "吐", "咦", "委屈", "花心",
    "呼~", "笑眼", "冷", "太开心", "滑稽", "勉强", "狂汗", "乖", "睡觉", "惊哭",
    "生气", "惊讶", "喷", "爱心", "心碎", "玫瑰", "礼物", "彩虹", "星星月亮", "太阳",
    "钱币", "灯泡", "茶杯", "蛋糕", "音乐", "haha", "胜利", "大拇指", "弱", "OK",
  ]

  var onSelect: ((String) -> Void)?
  var onDelete: (() -> Void)?

  private let collectionView: UICollectionView
  private let deleteButton = UIButton(type: .system)

  override init(frame: CGRect) {
    let layout = UICollectionViewFlowLayout()
    layout.itemSize = CGSize(width: 44, height: 44)
    layout.minimumInteritemSpacing = 4
    layout.minimumLineSpacing = 8
    layout.sectionInset = UIEdgeInsets(top: 12, left: 12, bottom: 56, right: 12)
    collectionView = UICollectionView(frame: .zero, collectionViewLayout: layout)
    super.init(frame: frame)
    backgroundColor = .secondarySystemBackground
    autoresizingMask = [.flexibleWidth, .flexibleHeight]

    collectionView.backgroundColor = .clear
    collectionView.dataSource = self
    collectionView.delegate = self
    collectionView.register(Cell.self, forCellWithReuseIdentifier: "emoticon")
    collectionView.translatesAutoresizingMaskIntoConstraints = false
    addSubview(collectionView)

    deleteButton.setImage(UIImage(systemName: "delete.left"), for: .normal)
    deleteButton.backgroundColor = .systemBackground
    deleteButton.layer.cornerRadius = 10
    deleteButton.layer.cornerCurve = .continuous
    deleteButton.accessibilityLabel = "删除"
    deleteButton.addTarget(self, action: #selector(handleDelete), for: .touchUpInside)
    deleteButton.translatesAutoresizingMaskIntoConstraints = false
    addSubview(deleteButton)

    NSLayoutConstraint.activate([
      collectionView.topAnchor.constraint(equalTo: topAnchor),
      collectionView.leadingAnchor.constraint(equalTo: leadingAnchor),
      collectionView.trailingAnchor.constraint(equalTo: trailingAnchor),
      collectionView.bottomAnchor.constraint(equalTo: bottomAnchor),
      deleteButton.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -16),
      deleteButton.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor, constant: -10),
      deleteButton.widthAnchor.constraint(equalToConstant: 56),
      deleteButton.heightAnchor.constraint(equalToConstant: 40),
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  @objc private func handleDelete() {
    onDelete?()
  }

  func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
    Self.names.count
  }

  func collectionView(
    _ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath
  ) -> UICollectionViewCell {
    let cell = collectionView.dequeueReusableCell(withReuseIdentifier: "emoticon", for: indexPath)
    if let cell = cell as? Cell {
      cell.configure(number: indexPath.item + 1, name: Self.names[indexPath.item])
    }
    return cell
  }

  func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
    TiebaSceneHaptics.fire("press")
    onSelect?("#(\(Self.names[indexPath.item]))")
  }

  private final class Cell: UICollectionViewCell {
    private let imageView = UIImageView()
    private var currentSrc = ""

    override init(frame: CGRect) {
      super.init(frame: frame)
      imageView.contentMode = .scaleAspectFit
      imageView.translatesAutoresizingMaskIntoConstraints = false
      contentView.addSubview(imageView)
      NSLayoutConstraint.activate([
        imageView.centerXAnchor.constraint(equalTo: contentView.centerXAnchor),
        imageView.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
        imageView.widthAnchor.constraint(equalToConstant: 32),
        imageView.heightAnchor.constraint(equalToConstant: 32),
      ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(number: Int, name: String) {
      accessibilityLabel = name
      isAccessibilityElement = true
      let src = TiebaViewModelMapper.buildEmoticonSrc(number)
      currentSrc = src
      imageView.image = nil
      guard let url = URL(string: src) else { return }
      let request = ImageRequest(url: TiebaNuke.secureURL(url))
      if let cached = TiebaNuke.pipeline.cache[request] {
        imageView.image = cached.image
        return
      }
      TiebaNuke.pipeline.loadImage(with: request) { [weak self] result in
        guard let self, self.currentSrc == src else { return }
        if case .success(let response) = result {
          self.imageView.image = response.image
        }
      }
    }
  }
}
