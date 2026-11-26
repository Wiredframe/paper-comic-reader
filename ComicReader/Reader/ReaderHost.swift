//
//  ReaderHost.swift
//  Comic Reader
//
//  Bridges the UIKit reader into SwiftUI: reports the current page, forwards taps, applies
//  reading-mode / paper changes, and jumps. The reader is ReaderContainerController, which shows
//  the strip in portrait and the paging reader in landscape; all three speak `ReaderControlling`.
//

import SwiftUI

/// What the SwiftUI side needs from either reader controller.
@MainActor
protocol ReaderControlling: UIViewController {
    var currentPage: Int { get }
    var onPageChanged: ((Int) -> Void)? { get set }
    var onReachedEnd: (() -> Void)? { get set }
    var onToggleChrome: (() -> Void)? { get set }
    /// A pull down asked to close the comic (landscape, where the system's drag-down dismiss
    /// is off; see ReaderView).
    var onDismissRequest: (() -> Void)? { get set }
    func syncLayoutMode()
    func setBackground(_ color: UIColor)
    func reloadCurrent()
    func jump(to page: Int)
    /// VoiceOver's page step (swipe up / down on the page): one page or spread on, at once and
    /// without the turn animation, so the counter is already right when VoiceOver reads it out.
    func accessibilityStep(forward: Bool)
    /// A game controller's page command (step, turn, scroll, zoom); see ReaderGamepad. The rest
    /// of the controller's buttons (chrome, bookmark, close) are handled by the container.
    func perform(_ command: ReaderGamepadCommand)
}

/// The live reader, for the one thing that can't wait for the next SwiftUI update: a VoiceOver
/// page step has to have landed before VoiceOver reads the new page out (see ReaderView).
@MainActor
final class ReaderHandle {
    weak var controller: ReaderControlling?
}

extension ReaderCollectionController: ReaderControlling {}

struct ReaderHost: UIViewControllerRepresentable {

    let store: PageImageStore
    let settings: ReaderSettings
    /// The live double-page setting, passed as a plain value rather than read off `settings`.
    /// `ReaderView.body` reads it so that, under `@Observable` fine-grained tracking, a flip of
    /// the reader's own Double-Page toggle re-renders the host and reaches `syncLayoutMode()`
    /// below — `settings` is no longer an `@ObservedObject`, so nothing else would trigger it.
    var doublePage: Bool
    let startIndex: Int
    @Binding var currentPage: Int
    var paperVersion: Int
    @Binding var jumpTarget: Int?
    var backgroundColor: UIColor
    var onToggleChrome: () -> Void
    var onReachedEnd: () -> Void
    var onRequestClose: () -> Void
    /// Game controller buttons that act on the reader screen rather than the page.
    var onToggleBookmark: () -> Void = {}
    var onToggleLandscape: () -> Void = {}
    /// Every page the reader reports, as it reports it (before the end-reached call that may
    /// follow), unlike the binding, which SwiftUI hands on later.
    var onPageReported: ((Int) -> Void)? = nil
    var handle: ReaderHandle? = nil

    func makeUIViewController(context: Context) -> UIViewController {
        let controller = ReaderContainerController(store: store, settings: settings, startIndex: startIndex,
                                                   backgroundColor: backgroundColor)
        controller.onPageChanged = { index in
            onPageReported?(index)
            if currentPage != index { currentPage = index }
        }
        controller.onToggleChrome = onToggleChrome
        controller.onReachedEnd = onReachedEnd
        controller.onDismissRequest = onRequestClose
        controller.onToggleBookmark = onToggleBookmark
        controller.onToggleLandscape = onToggleLandscape
        context.coordinator.controller = controller
        handle?.controller = controller
        context.coordinator.lastPaperVersion = paperVersion
        return controller
    }

    func updateUIViewController(_ viewController: UIViewController, context: Context) {
        guard let controller = context.coordinator.controller else { return }
        // Pick up a live double-page toggle (idempotent — a no-op unless the mode
        // actually changed for the current orientation).
        controller.syncLayoutMode()
        controller.setBackground(backgroundColor)
        if context.coordinator.lastPaperVersion != paperVersion {
            context.coordinator.lastPaperVersion = paperVersion
            controller.reloadCurrent()
        }
        // One-shot jump (page grid / bookmarks), then clear so a later scroll can't
        // re-trigger it.
        if let target = jumpTarget {
            if target != controller.currentPage { controller.jump(to: target) }
            let binding = $jumpTarget
            DispatchQueue.main.async { binding.wrappedValue = nil }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        weak var controller: ReaderControlling?
        var lastPaperVersion = 0
    }
}
