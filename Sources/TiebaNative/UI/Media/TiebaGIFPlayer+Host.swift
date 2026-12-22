// TiebaGIFPlayer 视图宿主（S3 千行拆分：从 TiebaGIFPlayer.swift 逐字搬出，纯搬运）。
// 职责：TiebaGIFImageView（自带播放器的 UIImageView，让"播放器↔视图"由类型保证）+
//       UIView.tiebaIsVisibleInWindow（离屏判定，播放器与图片请求优先级共用）。
// 说明：独立顶层类型/扩展，非 TiebaGIFPlayer 的 extension。

import UIKit

// MARK: - 视图宿主（Gifu 的 GIFImageView 替代品）

/// 一个自带播放器的 UIImageView。存在的意义只有一个：**让"哪个播放器对应哪个视图"这件事
/// 由类型保证**，调用方不必自己维护一对并行数组/字典（列表行里那种"视图与播放器错位"的 bug 极难查）。
final class TiebaGIFImageView: UIImageView {
    let gifPlayer = TiebaGIFPlayer()

    /// 复用/换图时调它：停表 + 释放帧缓存 + 清空当前图（对齐 Gifu 的 prepareForReuse 用法）。
    func prepareForGIFReuse() {
        self.suspendGIF()
        self.gifPlayer.recycle()
        self.image = nil
    }

    // MARK: 列表播放调度（见 TiebaGIFScheduler）

    /// 下载并起播的动作；nil = 这一格没有动图在排队或播放。
    private(set) var gifLoad: (@MainActor () -> Void)?
    /// 正在下载或解析帧表（占一个名额）。
    var isGIFLoading = false

    /// 登记一张动图，等调度器分配名额。
    func enqueueGIF(_ load: @escaping @MainActor () -> Void) {
        self.suspendGIF()
        self.gifLoad = load
        TiebaGIFScheduler.shared.add(self)
    }

    /// 撤掉登记、取消在途下载并停播，保留屏幕上的当前帧。
    func suspendGIF() {
        self.gifPlayer.stop()
        guard self.gifLoad != nil else { return }
        self.gifLoad = nil
        self.isGIFLoading = false
        TiebaGIFScheduler.shared.remove(self)
        tiebaCancelGifLoad(self)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard self.gifLoad != nil else { return }
        TiebaGIFScheduler.shared.update()
    }
}

/// 列表动图的唯一调度者：谁能下载、谁能播、什么时候停。
///
/// 播放中的动图各自按帧推进；没在播的（滚出屏幕、名额已满）不再占用 display link，
/// 只由这里每 0.25 秒统一看一眼。进入下一页后（window 为 nil）连这一眼也没有。
@MainActor
final class TiebaGIFScheduler {
    static let shared = TiebaGIFScheduler()

    private struct Box { weak var view: TiebaGIFImageView? }
    private var boxes: [Box] = []
    private var recheck: Task<Void, Never>?

    private init() {
        self.installPowerObservers()
    }

    private func installPowerObservers() {
        for name in [Notification.Name.NSProcessInfoPowerStateDidChange, ProcessInfo.thermalStateDidChangeNotification] {
            let _ = NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil, using: { [weak self] _ in
                Task { @MainActor in
                    self?.update()
                }
            })
        }
    }

    func add(_ view: TiebaGIFImageView) {
        self.boxes.append(Box(view: view))
        self.update()
    }

    func remove(_ view: TiebaGIFImageView) {
        self.boxes.removeAll { $0.view == nil || $0.view === view }
    }

    /// 重新分配名额。已在播的优先保留，空位按登记顺序（大致自上而下）补上。
    func update() {
        self.recheck?.cancel()
        self.recheck = nil
        self.boxes.removeAll { $0.view == nil }
        guard !self.boxes.isEmpty else { return }

        let budget = TiebaPowerBudget.current
        let limit = TiebaGIFPauseGate.shared.isPaused ? 0 : budget.animations
        var active: [TiebaGIFImageView] = []
        var waiting: [TiebaGIFImageView] = []
        // 还有没在播、但条件变化后可能要播的动图；canStart = 短时间内就可能起播。
        var pending = false
        var canStart = false
        for view in self.boxes.compactMap(\.view) {
            let player = view.gifPlayer
            guard view.window != nil else {
                player.park()
                continue
            }
            if player.didFinishPlayback { continue }
            let visible = view.tiebaIsVisibleInWindow
            if !visible { player.park() }
            if !visible || !(view.isGIFLoading || player.isPlaying) {
                pending = true
                if player.isReadyToPlay || budget.loadsAnimations { canStart = true }
            }
            guard visible else { continue }
            if view.isGIFLoading || player.isPlaying {
                active.append(view)
            } else {
                waiting.append(view)
            }
        }
        for view in active.dropFirst(limit) {
            view.gifPlayer.stop()
            pending = true
        }
        var free = max(0, limit - active.count)
        for view in waiting where free > 0 {
            if view.gifPlayer.isReadyToPlay {
                view.gifPlayer.startListPlayback()
                free -= 1
            } else if budget.loadsAnimations, let load = view.gifLoad {
                load()
                view.isGIFLoading = true
                free -= 1
            }
        }
        // 全都在播时不用查：播放器离屏会自己上报。
        guard pending, !TiebaGIFPauseGate.shared.isPaused else { return }
        // 省电、发热或省流量时放慢到 15 秒，只为等条件恢复。
        self.scheduleRecheck(after: limit > 0 && canStart ? 0.25 : 15)
    }

    private func scheduleRecheck(after seconds: Double) {
        self.recheck = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(seconds), tolerance: .seconds(seconds * 0.4))
            } catch { return }
            self?.update()
        }
    }
}

extension UIView {
    /// 视图是否还在屏幕上（与宿主窗口求交）。
    ///
    /// 为什么不用 `window != nil`：滚出可视区的 cell 仍在窗口里（只是 frame 在可视区外），
    /// 而预取趟里建出来、还没上屏的 cell 也照样在窗口里 —— 只有求交能同时覆盖这两种。
    /// 尺寸还没布局（≤1pt）时按"在屏"处理：那种时刻的播放/取图请求本就不该被离屏逻辑吃掉。
    ///
    /// 两个消费方：TiebaGIFPlayer（离屏停解帧 + 放帧缓存）与 tiebaGIFRequestPriority
    ///（离屏的动图档请求降一档优先级，见 TiebaPostRowInline）。
    var tiebaIsVisibleInWindow: Bool {
        guard !self.isHidden else { return false }
        guard self.bounds.width > 1, self.bounds.height > 1 else { return true }
        guard let window = self.window else { return false }
        return self.convert(self.bounds, to: window).intersects(window.bounds)
    }
}
