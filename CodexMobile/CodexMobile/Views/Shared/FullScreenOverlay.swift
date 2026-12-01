// FILE: FullScreenOverlay.swift
// Purpose: `.fullScreenOverlay(isPresented:)` — covers the whole screen from a
//          small view without presenting a view controller, so the current first
//          responder (and its keyboard) is left completely alone.
// Layer: View Component (UIKit bridge)
// Exports: View.fullScreenOverlay(isPresented:content:)
// Depends on: SwiftUI, UIKit
//
// Design notes
// ------------
// * Presenting a view controller — `fullScreenCover`, or even a UIKit
//   `.overFullScreen` presentation — makes UIKit end editing in the presenting
//   hierarchy: the keyboard slides away and comes back on dismissal. The overlay
//   lives in its OWN `UIWindow` instead, with the hosting controller as that
//   window's root. The window is never made key, so the composer keeps its
//   first responder; and because the host is a proper window root (not a
//   detached or foreign-subview controller), UIKit menus and sheets can present
//   from inside the overlay without "detached view controller" warnings.
// * The window sits just above the app's windows and below the system keyboard
//   window, so a `.ultraThinMaterial` in the content blurs the live app while
//   the keyboard stays visible on top.
// * The original window tracks the docked keyboard. The content receives the
//   overlap so it can keep controls clear of it while retaining its full bounds.
// * The content runs in its own `UIHostingController`, so it inherits UIKit
//   traits (color scheme, Dynamic Type) but NOT the SwiftUI environment of the
//   anchoring view. Pass anything else it needs in explicitly.
// * Appearance and dismissal animations belong to the content: it is inserted
//   and removed without animation, so it should fade/settle itself in
//   `onAppear` and animate out before calling its dismiss callback.

import SwiftUI
import UIKit

extension View {
    // Shows `content` over the whole screen while this view keeps its keyboard.
    func fullScreenOverlay<OverlayContent: View>(
        isPresented: Bool,
        @ViewBuilder content: @escaping (CGFloat) -> OverlayContent
    ) -> some View {
        background(
            FullScreenOverlayAnchor(isPresented: isPresented, content: content)
                .allowsHitTesting(false)
        )
    }
}

// MARK: - Anchor bridge

private struct FullScreenOverlayAnchor<OverlayContent: View>: UIViewControllerRepresentable {
    let isPresented: Bool
    let content: (CGFloat) -> OverlayContent

    func makeUIViewController(context: Context) -> FullScreenOverlayAnchorController<OverlayContent> {
        FullScreenOverlayAnchorController()
    }

    func updateUIViewController(
        _ controller: FullScreenOverlayAnchorController<OverlayContent>,
        context: Context
    ) {
        controller.update(isPresented: isPresented, content: content)
    }

    // The anchoring view can go away without the flag flipping (the thread it
    // belongs to closes); the overlay must not outlive it.
    static func dismantleUIViewController(
        _ controller: FullScreenOverlayAnchorController<OverlayContent>,
        coordinator: ()
    ) {
        controller.removeOverlay()
    }
}

// MARK: - Anchor controller

final class FullScreenOverlayAnchorController<OverlayContent: View>: UIViewController {
    private var overlayWindow: UIWindow?
    private var host: FullScreenOverlayHostController<FullScreenOverlayRoot<OverlayContent>>?
    private var keyboardFrame: CGRect?
    private var latestContent: ((CGFloat) -> OverlayContent)?
    private var wantsOverlay = false

    override func loadView() {
        let container = UIView()
        container.backgroundColor = .clear
        container.isOpaque = false
        // Purely a lifecycle anchor: it must never intercept the host view's taps.
        container.isUserInteractionEnabled = false
        view = container
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        NotificationCenter.default.addObserver(
            self, selector: #selector(keyboardFrameDidChange(_:)),
            name: UIResponder.keyboardWillChangeFrameNotification, object: nil
        )
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // Covers the case where the flag flipped before this view had a scene.
        syncOverlay()
    }

    func update(isPresented: Bool, content: @escaping (CGFloat) -> OverlayContent) {
        wantsOverlay = isPresented
        latestContent = content
        // Keep a live overlay in sync with the anchoring view's state (the model
        // and effort labels change while the slider is being dragged).
        updateHostedContent()
        syncOverlay()
    }

    func removeOverlay() {
        wantsOverlay = false
        latestContent = nil
        guard let overlayWindow else { return }
        self.overlayWindow = nil
        host = nil
        overlayWindow.isHidden = true
        overlayWindow.rootViewController = nil
    }

    // MARK: - Installation

    private func syncOverlay() {
        if wantsOverlay {
            installOverlayIfNeeded()
        } else if overlayWindow != nil {
            removeOverlay()
        }
    }

    private func installOverlayIfNeeded() {
        guard overlayWindow == nil, let latestContent, let sourceWindow = view.window,
              let windowScene = sourceWindow.windowScene else { return }

        let host = FullScreenOverlayHostController(
            rootView: FullScreenOverlayRoot(content: latestContent(keyboardOverlap(in: sourceWindow)))
        )
        let window = UIWindow(windowScene: windowScene)
        window.rootViewController = host
        window.backgroundColor = .clear
        window.isOpaque = false
        // Above the app's windows, below the system keyboard window. Showing it
        // WITHOUT `makeKey` is what keeps the composer's keyboard alive: key
        // status (and the first responder with it) never moves.
        window.windowLevel = .normal + 1
        window.frame = windowScene.coordinateSpace.bounds
        self.host = host
        overlayWindow = window
        window.isHidden = false
    }

    @objc private func keyboardFrameDidChange(_ notification: Notification) {
        if let keyboardScreen = notification.object as? UIScreen,
           let windowScreen = view.window?.windowScene?.screen,
           keyboardScreen !== windowScreen { return }
        keyboardFrame = (notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
        updateHostedContent()
    }

    private func updateHostedContent() {
        guard let host, let latestContent, let sourceWindow = view.window else { return }
        host.rootView = FullScreenOverlayRoot(content: latestContent(keyboardOverlap(in: sourceWindow)))
    }

    private func keyboardOverlap(in window: UIWindow) -> CGFloat {
        guard let keyboardFrame, let screen = window.windowScene?.screen else { return 0 }
        let safeArea = window.safeAreaLayoutGuide.layoutFrame
        let intersection = window.convert(keyboardFrame, from: screen.coordinateSpace).intersection(safeArea)
        // The undocked iPad keyboard does not shrink the usable bottom edge.
        guard !intersection.isEmpty, intersection.maxY >= safeArea.maxY else { return 0 }
        return intersection.height
    }
}

private struct FullScreenOverlayRoot<Content: View>: View {
    let content: Content

    var body: some View {
        content.ignoresSafeArea(.keyboard)
    }
}

// MARK: - Content host

// Transparent host so the content's own material blurs the app underneath
// instead of compositing against an opaque background.
final class FullScreenOverlayHostController<OverlayContent: View>: UIHostingController<OverlayContent> {
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        view.isOpaque = false
    }
}
