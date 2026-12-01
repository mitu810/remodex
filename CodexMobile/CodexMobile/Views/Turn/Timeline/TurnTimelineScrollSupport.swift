// FILE: TurnTimelineScrollSupport.swift
// Purpose: Provides scroll geometry batching and UIKit axis clamping for the timeline.
// Layer: View Support
// Exports: ScrollBottomState, TurnTimelineRenderItemsCacheSignature, TurnTimelineRenderItemsCache,
//   TurnTimelinePendingAssistantState, TurnTimelineNativeScrollController,
//   VerticalScrollAxisGuard, ScrollGeometryCoalescer
// Depends on: SwiftUI, UIKit, CodexMessage, TurnTimelineRenderProjection

import SwiftUI
import UIKit

struct ScrollBottomState: Equatable {
    let isAtBottom: Bool
    let isPullingPastTop: Bool

    init(isAtBottom: Bool, isPullingPastTop: Bool = false) {
        self.isAtBottom = isAtBottom
        self.isPullingPastTop = isPullingPastTop
    }

    static func from(_ geometry: ScrollGeometry) -> ScrollBottomState {
        let viewportHeight = geometry.visibleRect.height
        let isAtBottom: Bool
        if geometry.contentSize.height <= 0 || viewportHeight <= 0 {
            isAtBottom = true
        } else if geometry.contentSize.height <= viewportHeight {
            isAtBottom = true
        } else {
            isAtBottom = geometry.visibleRect.maxY
                >= geometry.contentSize.height - TurnScrollStateTracker.bottomThreshold
        }
        return ScrollBottomState(
            isAtBottom: isAtBottom,
            isPullingPastTop: geometry.contentOffset.y + geometry.contentInsets.top <= -60
        )
    }
}

// Keeps scroll-only body passes from deeply hashing every hydrated message.
struct TurnTimelineRenderItemsCacheSignature: Equatable {
    let threadID: String
    let timelineChangeToken: Int
    let visibleTailCount: Int
    let activeTurnID: String?
    let isThreadRunning: Bool
    let messageCount: Int
    let firstMessageID: String?
    let lastMessageID: String?
    let completedTurnIDsHash: Int
}

// Shares projection results between the body read and lifecycle handlers so
// streaming updates do not rebuild timeline render items twice per signature.
final class TurnTimelineRenderItemsCache {
    private var cachedSignature: TurnTimelineRenderItemsCacheSignature?
    private var cachedItems: [TurnTimelineRenderItem] = []

    func items(
        for signature: TurnTimelineRenderItemsCacheSignature,
        messages: ArraySlice<CodexMessage>,
        completedTurnIDs: Set<String>,
        projector: (([CodexMessage], Set<String>) -> [TurnTimelineRenderItem])? = nil
    ) -> [TurnTimelineRenderItem] {
        if signature == cachedSignature {
            return cachedItems
        }

        let sourceMessages = Array(messages)
        let projectedItems = projector.map { $0(sourceMessages, completedTurnIDs) }
            ?? TurnTimelineRenderProjection.project(
                messages: sourceMessages,
                completedTurnIDs: completedTurnIDs
            )
        cachedSignature = signature
        cachedItems = projectedItems
        return projectedItems
    }
}

enum TurnTimelinePendingAssistantState {
    // The optimistic user row appears before the first assistant row; keep both
    // the thinking indicator and bottom anchor active during that short gap.
    static func isWaitingForAssistantResponse(
        isAwaitingAssistantResponse: Bool,
        messages: [CodexMessage]
    ) -> Bool {
        isAwaitingAssistantResponse
            && messages.last?.role == .user
    }

    static func shouldTrackScrollGeometry(
        isAwaitingAssistantResponse: Bool,
        autoScrollMode: TurnScrollOwnership,
        isWaitingForAssistantResponse: Bool
    ) -> Bool {
        !isAwaitingAssistantResponse
            && autoScrollMode != .awaitingAssistantResponse
            && !isWaitingForAssistantResponse
    }

    static func shouldShowIndicator(isRunStartingOrRunning: Bool) -> Bool {
        return isRunStartingOrRunning
    }
}

// Gives app-owned scroll actions a narrow bridge to UIKit. SwiftUI's scrollTo
// does not reliably interrupt an in-flight UIScrollView deceleration by itself.
@MainActor
final class TurnTimelineNativeScrollController {
    private weak var scrollView: UIScrollView?
    private let historyMarkers = NSMapTable<NSString, TurnTimelineHistoryMarkerView>.strongToWeakObjects()
    private var historyPosition: [ReadingPosition] = []
    private var historyRestoreTask: Task<Void, Never>?

    private struct ReadingPosition {
        let itemID: String
        let viewportY: CGFloat
    }

    func attach(_ scrollView: UIScrollView) {
        if self.scrollView !== scrollView {
            cancelHistoryRestore()
        }
        self.scrollView = scrollView
    }

    func registerHistoryMarker(_ marker: TurnTimelineHistoryMarkerView) {
        historyMarkers.setObject(marker, forKey: marker.itemID as NSString)
    }

    func unregisterHistoryMarker(_ marker: TurnTimelineHistoryMarkerView) {
        let key = marker.itemID as NSString
        if historyMarkers.object(forKey: key) === marker {
            historyMarkers.removeObject(forKey: key)
        }
    }

    @discardableResult
    func captureHistoryPosition() -> Bool {
        cancelHistoryRestore()
        guard let scrollView else { return false }
        let contentRange = verticalScrollRange(in: scrollView)
        // Capture the resting viewport, independent of how far the pull stretched it.
        let restingOffset = min(max(scrollView.contentOffset.y, contentRange.lowerBound), contentRange.upperBound)
        let inset = scrollView.adjustedContentInset
        let visibleTop = restingOffset + inset.top
        let visibleBottom = restingOffset + scrollView.bounds.height - inset.bottom
        let visibleMarkers = historyMarkers.objectEnumerator()?.allObjects.compactMap { object
            -> (marker: TurnTimelineHistoryMarkerView, frame: CGRect)? in
            guard let marker = object as? TurnTimelineHistoryMarkerView,
                  let frame = historyFrame(of: marker, in: scrollView),
                  frame.maxY > visibleTop, frame.minY < visibleBottom else { return nil }
            return (marker, frame)
        } ?? []

        historyPosition = visibleMarkers.sorted { first, second in
            if first.marker.priority != second.marker.priority {
                return first.marker.priority < second.marker.priority
            }
            return max(first.frame.minY, visibleTop) < max(second.frame.minY, visibleTop)
        }.map { ReadingPosition(itemID: $0.marker.itemID, viewportY: $0.frame.minY - restingOffset) }
        return !historyPosition.isEmpty
    }

    func restoreHistoryPositionAfterLayout() {
        guard historyRestoreTask == nil, !historyPosition.isEmpty else { return }
        historyRestoreTask = Task { @MainActor [weak self] in
            // The SwiftUI update can lay out the same row more than once while
            // inserting the page. Every pass uses the original viewport position.
            await Task.yield()
            for pass in 0..<4 {
                if pass > 0 { try? await Task.sleep(for: .milliseconds(16)) }
                guard let self, !Task.isCancelled else { return }
                applyHistoryPosition()
            }
            self?.cancelHistoryRestore()
        }
    }

    func cancelHistoryRestore() {
        historyRestoreTask?.cancel()
        historyRestoreTask = nil
        historyPosition = []
    }

    private func applyHistoryPosition() {
        guard let scrollView else { return }
        scrollView.layoutIfNeeded()
        for position in historyPosition {
            guard let marker = historyMarkers.object(forKey: position.itemID as NSString),
                  let frame = historyFrame(of: marker, in: scrollView) else { continue }
            let range = verticalScrollRange(in: scrollView)
            let target = min(max(frame.minY - position.viewportY, range.lowerBound), range.upperBound)
            if abs(scrollView.contentOffset.y - target) > 0.5 {
                cancelUserMomentum()
                scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: target), animated: false)
            }
            return
        }
    }

    private func historyFrame(of marker: TurnTimelineHistoryMarkerView, in scrollView: UIScrollView) -> CGRect? {
        guard marker.window != nil, marker.isDescendant(of: scrollView), marker.bounds.height > 0 else { return nil }
        // Both captures use the scroll view's native content coordinate space.
        return marker.convert(marker.bounds, to: scrollView)
    }

    private func verticalScrollRange(in scrollView: UIScrollView) -> ClosedRange<CGFloat> {
        let minimumY = -scrollView.adjustedContentInset.top
        let maximumY = max(minimumY, scrollView.contentSize.height
            - scrollView.bounds.height + scrollView.adjustedContentInset.bottom)
        return minimumY...maximumY
    }

    func cancelUserMomentum() {
        guard let scrollView,
              scrollView.isDragging || scrollView.isDecelerating else {
            return
        }

        let currentOffset = scrollView.contentOffset
        // Cancelling and immediately restoring the pan recognizer terminates
        // UIKit's current drag/deceleration without moving the viewport.
        scrollView.panGestureRecognizer.isEnabled = false
        scrollView.panGestureRecognizer.isEnabled = true
        scrollView.setContentOffset(currentOffset, animated: false)
    }
}

struct TurnTimelineHistoryMarker: UIViewRepresentable {
    let itemID: String
    let priority: Int
    let controller: TurnTimelineNativeScrollController

    func makeUIView(context: Context) -> TurnTimelineHistoryMarkerView {
        let view = TurnTimelineHistoryMarkerView(itemID: itemID, priority: priority, controller: controller)
        controller.registerHistoryMarker(view)
        return view
    }

    func updateUIView(_ view: TurnTimelineHistoryMarkerView, context: Context) {
        view.priority = priority
    }

    static func dismantleUIView(_ view: TurnTimelineHistoryMarkerView, coordinator: ()) {
        view.controller?.unregisterHistoryMarker(view)
    }
}

final class TurnTimelineHistoryMarkerView: UIView {
    let itemID: String
    var priority: Int
    weak var controller: TurnTimelineNativeScrollController?

    init(itemID: String, priority: Int, controller: TurnTimelineNativeScrollController) {
        self.itemID = itemID
        self.priority = priority
        self.controller = controller
        super.init(frame: .zero)
        isUserInteractionEnabled = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

// Pins SwiftUI's backing UIScrollView to the vertical axis when an oversized row
// briefly makes UIKit preserve a horizontal content offset.
struct VerticalScrollAxisGuard: UIViewRepresentable {
    let nativeScrollController: TurnTimelineNativeScrollController

    func makeUIView(context: Context) -> VerticalScrollAxisGuardView {
        VerticalScrollAxisGuardView(nativeScrollController: nativeScrollController)
    }

    func updateUIView(_ uiView: VerticalScrollAxisGuardView, context: Context) {
        uiView.nativeScrollController = nativeScrollController
        uiView.attachToNearestScrollViewIfNeeded()
    }
}

// Internal because UIViewRepresentable witnesses expose this concrete UIView type.
final class VerticalScrollAxisGuardView: UIView {
    var nativeScrollController: TurnTimelineNativeScrollController
    private weak var guardedScrollView: UIScrollView?
    private var contentOffsetObservation: NSKeyValueObservation?
    private var boundsObservation: NSKeyValueObservation?

    init(nativeScrollController: TurnTimelineNativeScrollController) {
        self.nativeScrollController = nativeScrollController
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        attachToNearestScrollViewIfNeeded()
    }

    func attachToNearestScrollViewIfNeeded() {
        guard let scrollView = enclosingScrollView() else {
            return
        }
        nativeScrollController.attach(scrollView)
        guard guardedScrollView !== scrollView else {
            clampHorizontalOffset()
            return
        }

        guardedScrollView = scrollView
        scrollView.alwaysBounceHorizontal = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.isDirectionalLockEnabled = true

        contentOffsetObservation = scrollView.observe(\.contentOffset, options: []) { [weak self] _, _ in
            self?.clampHorizontalOffset()
        }
        boundsObservation = scrollView.observe(\.bounds, options: []) { [weak self] _, _ in
            self?.clampHorizontalOffset()
        }
        clampHorizontalOffset()
    }

    private func enclosingScrollView() -> UIScrollView? {
        sequence(first: superview, next: { $0?.superview })
            .first { $0 is UIScrollView } as? UIScrollView
    }

    private func clampHorizontalOffset() {
        guard let scrollView = guardedScrollView else { return }
        let pinnedX = -scrollView.adjustedContentInset.left
        guard abs(scrollView.contentOffset.x - pinnedX) > 0.5 else { return }

        var offset = scrollView.contentOffset
        offset.x = pinnedX
        scrollView.setContentOffset(offset, animated: false)
    }
}

/// Batches rapid `onScrollGeometryChange` callbacks so at most one @State
/// commit reaches SwiftUI per display-frame window, preventing the
/// "tried to update multiple times per frame" cycling.
@MainActor
final class ScrollGeometryCoalescer {
    var pending: (old: ScrollBottomState, new: ScrollBottomState)?
    private(set) var latestObservedIsAtBottom: Bool?
    private var applyTask: Task<Void, Never>?
    private var applyGeneration = 0
    private var followBottomTask: Task<Void, Never>?
    private var followBottomGeneration = 0
    private var isFollowBottomCorrectionAnimating = false
    private var pendingFollowBottomRequest: (@MainActor () -> Void)?

    func record(old: ScrollBottomState, new: ScrollBottomState) {
        if let pending {
            self.pending = (old: pending.old, new: new)
        } else {
            pending = (old: old, new: new)
        }
    }

    func observe(_ state: ScrollBottomState) {
        latestObservedIsAtBottom = state.isAtBottom
    }

    func markLatestObservedNotAtBottom() {
        latestObservedIsAtBottom = false
    }

    func scheduleApply(
        after nanoseconds: UInt64,
        action: @escaping @MainActor (ScrollBottomState, ScrollBottomState) -> Void
    ) {
        guard applyTask == nil else { return }
        applyGeneration &+= 1
        let expectedGeneration = applyGeneration
        applyTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: nanoseconds)
            guard let self,
                  !Task.isCancelled,
                  applyGeneration == expectedGeneration,
                  let pending else {
                return
            }
            self.pending = nil
            applyTask = nil
            action(pending.old, pending.new)
        }
    }

    func scheduleFollowBottom(
        after nanoseconds: UInt64,
        action: @escaping @MainActor (@escaping @MainActor () -> Void) -> Void
    ) {
        guard followBottomTask == nil else { return }
        if isFollowBottomCorrectionAnimating {
            pendingFollowBottomRequest = { [weak self] in
                self?.scheduleFollowBottom(after: nanoseconds, action: action)
            }
            return
        }
        followBottomGeneration &+= 1
        let expectedGeneration = followBottomGeneration
        followBottomTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: nanoseconds)
            guard let self,
                  !Task.isCancelled,
                  followBottomGeneration == expectedGeneration else {
                return
            }
            followBottomTask = nil
            // Native size-change anchoring may have repaired the drift while
            // this request waited. Do not start a second, stale scroll animation.
            guard latestObservedIsAtBottom != true else { return }
            isFollowBottomCorrectionAnimating = true
            action { [weak self] in
                self?.completeFollowBottom(generation: expectedGeneration)
            }
        }
    }

    private func completeFollowBottom(generation: Int) {
        guard followBottomGeneration == generation else { return }
        isFollowBottomCorrectionAnimating = false

        let pendingRequest = pendingFollowBottomRequest
        pendingFollowBottomRequest = nil
        guard latestObservedIsAtBottom == false else { return }
        pendingRequest?()
    }

    func cancelFollowBottom() {
        followBottomGeneration &+= 1
        followBottomTask?.cancel()
        followBottomTask = nil
        isFollowBottomCorrectionAnimating = false
        pendingFollowBottomRequest = nil
    }

    func cancel() {
        cancelFollowBottom()
        applyGeneration &+= 1
        applyTask?.cancel()
        applyTask = nil
        pending = nil
        latestObservedIsAtBottom = nil
    }
}

@MainActor
enum TurnTimelineWarmThreadCache {
    private static let maxEntries = 3
    private static var recentThreadIDs: [String] = []

    static func contains(_ threadID: String) -> Bool {
        recentThreadIDs.contains(threadID)
    }

    static func remember(_ threadID: String) {
        recentThreadIDs.removeAll { $0 == threadID }
        recentThreadIDs.append(threadID)
        if recentThreadIDs.count > maxEntries {
            recentThreadIDs.removeFirst(recentThreadIDs.count - maxEntries)
        }
    }
}
