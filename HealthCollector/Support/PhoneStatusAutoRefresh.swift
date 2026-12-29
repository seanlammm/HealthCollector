import Foundation
import SwiftUI
import UIKit
import HealthSyncCore

/// 011q-20：只调度非关键自动刷新；手动刷新、范围/权限/模式/异常与新鲜度边界仍直接调用 reload。
/// 合并窗口 300ms；自动刷新按当前曲线范围限制为 6h/30s、全天/60s；滚动期间暂停，静止后再处理尾次。
@MainActor
final class PhoneStatusAutoRefreshController {
    private var pendingWork: (@MainActor () async -> Void)?
    private var scheduled: Task<Void, Never>?
    private var pending = false
    private var lastRequestAt: Date?
    private var lastCompletedAt: Date?
    private var minimumInterval: TimeInterval = 30
    private(set) var isScrolling = false
    private(set) var requestCount = 0
    private(set) var runCount = 0

    nonisolated static let coalesceSeconds: TimeInterval = 0.3
    nonisolated static let scrollSettleSeconds: TimeInterval = 0.25

    nonisolated static func minimumInterval(for range: PhoneCurveRange) -> TimeInterval {
        range == .allDay ? 60 : 30
    }

    /// 纯函数便于边界单测：同时满足 300ms 合并窗口与范围对应最小自动刷新间隔。
    nonisolated static func nextDelay(
        now: Date, lastRequestAt: Date?, lastCompletedAt: Date?, minimumInterval: TimeInterval
    ) -> TimeInterval {
        let coalesce = lastRequestAt.map { max(0, coalesceSeconds - now.timeIntervalSince($0)) } ?? 0
        let interval = lastCompletedAt.map { max(0, minimumInterval - now.timeIntervalSince($0)) } ?? 0
        return max(coalesce, interval)
    }

    func request(minimumInterval: TimeInterval, work: @escaping @MainActor () async -> Void) {
        self.minimumInterval = minimumInterval
        pendingWork = work
        pending = true
        requestCount += 1
        lastRequestAt = Date()
        arm()
    }

    func setScrolling(_ active: Bool) {
        guard isScrolling != active else { return }
        isScrolling = active
        if active {
            scheduled?.cancel()
            scheduled = nil
        } else if pending {
            lastRequestAt = Date()
            arm()
        }
    }

    private func arm() {
        scheduled?.cancel()
        scheduled = nil
        guard pending, !isScrolling, pendingWork != nil else { return }
        let delay = Self.nextDelay(
            now: Date(), lastRequestAt: lastRequestAt,
            lastCompletedAt: lastCompletedAt, minimumInterval: minimumInterval
        )
        scheduled = Task { @MainActor [weak self] in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled, let self, self.pending, !self.isScrolling else { return }
            guard let work = self.pendingWork else { return }
            self.pending = false
            self.scheduled = nil
            self.runCount += 1
            await work()
            self.lastCompletedAt = Date()
            if self.pending { self.arm() }
        }
    }
}

/// 通过 KVO 观察所属 UIScrollView 的 contentOffset，不改 ScrollView 身份和内容；
/// 250ms 无位移才认为静止，避免惯性滚动尚未结束就恢复非必要刷新。
struct PhoneScrollActivityObserver: UIViewRepresentable {
    /// contentOffset.y 达此阈值即可预挂下方历史/统计卡；仅首次触发，之后不卸载。
    nonisolated static let deferredMountOffset: CGFloat = 300

    let onChange: (Bool) -> Void
    let onOffset: ((CGFloat) -> Void)?

    init(onChange: @escaping (Bool) -> Void, onOffset: ((CGFloat) -> Void)? = nil) {
        self.onChange = onChange
        self.onOffset = onOffset
    }

    func makeCoordinator() -> Coordinator { Coordinator(onChange: onChange, onOffset: onOffset) }

    func makeUIView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.coordinator = context.coordinator
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        view.setContentHuggingPriority(.defaultLow, for: .vertical)
        return view
    }

    func updateUIView(_ uiView: ObserverView, context: Context) {
        context.coordinator.onChange = onChange
        context.coordinator.onOffset = onOffset
        uiView.coordinator = context.coordinator
        uiView.attachIfNeeded()
    }

    final class Coordinator {
        var onChange: (Bool) -> Void
        var onOffset: ((CGFloat) -> Void)?
        private let queue = DispatchQueue.main
        private var idleTimer: DispatchWorkItem?
        private var lastOffset: CGFloat?
        init(onChange: @escaping (Bool) -> Void, onOffset: ((CGFloat) -> Void)?) {
            self.onChange = onChange
            self.onOffset = onOffset
        }

        func handle(offset: CGFloat, size: CGSize) {
            guard lastOffset != offset else { return }
            lastOffset = offset
            onOffset?(offset)
            onChange(true)
            idleTimer?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.lastOffset = nil
                self.onChange(false)
            }
            idleTimer = work
            queue.asyncAfter(deadline: .now() + PhoneStatusAutoRefreshController.scrollSettleSeconds, execute: work)
        }

        func stopObserving() {
            idleTimer?.cancel()
            idleTimer = nil
            lastOffset = nil
            onChange(false)
        }
    }

    final class ObserverView: UIView {
        weak var coordinator: Coordinator?
        private var observation: NSKeyValueObservation?
        private var scrollView: UIScrollView?
        private weak var observed: UIScrollView?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            attachIfNeeded()
        }

        func attachIfNeeded() {
            guard let coordinator else { return }
            var candidate = superview
            while let current = candidate {
                if let scrollView = current as? UIScrollView { break }
                candidate = current.superview
            }
            guard let scrollView = candidate as? UIScrollView else { return }
            if observed === scrollView { return }
            observation?.invalidate()
            self.scrollView = scrollView
            observed = scrollView
            observation = scrollView.observe(\.contentOffset, options: [.new]) { [weak self] view, _ in
                let offset = view.contentOffset.y
                DispatchQueue.main.async { self?.coordinator?.handle(offset: offset, size: view.bounds.size) }
            }
        }

        override func willMove(toWindow newWindow: UIWindow?) {
            super.willMove(toWindow: newWindow)
            if newWindow == nil {
                observation?.invalidate()
                observation = nil
                observed = nil
                coordinator?.stopObserving()
            }
        }
    }
}
