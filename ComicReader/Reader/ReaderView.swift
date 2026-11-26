//
//  ReaderView.swift
//  Comic Reader
//
//  The reading experience: the page strip in portrait, the paged spreads in landscape (see
//  ReaderContainerController). Tap toggles the chrome (top: close + page counter; bottom:
//  bookmark, page grid, landscape).
//  Resumes on the last read page, saves progress, and records the open time so
//  the book surfaces in Recents.
//

import SwiftUI
import SwiftData
import UIKit
import UniformTypeIdentifiers

/// A request to open a comic, optionally at a specific page (e.g. from a bookmark).
struct ReaderTarget: Identifiable {
    let id = UUID()
    let book: ComicBook
    var page: Int?
    /// The `matchedTransitionSource` id the zoom presentation should grow out of. The Library
    /// and Recents decks grow the reader from the *cover* (so this stays nil and they pass
    /// `book.id`); the Bookmarks deck grows it from the *bookmarked page*, whose card is keyed by
    /// the bookmark's id — different from the book's — so it sets this explicitly. A nil (or
    /// unmatched) id simply falls back to the standard slide-up.
    var sourceID: UUID?
}

/// Whether a reader session has become reading progress yet.
///
/// A comic opened on a page of its own (a bookmark, or "Comic" from the start) is often only a
/// look: closing it again must leave the resume page and the read mark as they were. Once the
/// reader moves off the page it opened on, the usual checkpoints apply. A comic opened on its
/// resume page counts from the start, as it always has.
///
/// A class, not view state, because the reader reports a page and then, in the same breath, that
/// the end was reached, and the second report has to see the first.
@MainActor
final class ReadingProgressGate {
    private var openedPage: Int?
    private(set) var movedSinceOpen = false

    /// The page the reader opened on. Reports of that same page are not a move.
    func opened(at page: Int) { openedPage = page }

    /// The reader reports the page it is on.
    func reached(_ page: Int) {
        if let openedPage, page != openedPage { movedSinceOpen = true }
    }

    /// A move the reader doesn't report itself (a page-grid jump).
    func moved() { movedSinceOpen = true }

    /// `peek`: the comic was opened on a page of its own rather than its resume page.
    func countsAsProgress(peek: Bool) -> Bool { !peek || movedSinceOpen }
}

struct ReaderView: View {
    let book: ComicBook
    /// Page to open on (e.g. a bookmark jump); falls back to the resume page.
    var initialPage: Int?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @Environment(\.scenePhase) private var scenePhase
    @Environment(PaperSettings.self) private var paper
    @Environment(ReaderSettings.self) private var settings
    @Environment(DownloadManager.self) private var downloads
    @Environment(FileOpenCoordinator.self) private var fileOpener
    // The reader is a fullScreenCover; `.preferredColorScheme` set on the tab view does
    // not reach it, so it reads the appearance itself to keep the reader background and
    // any presented sheets in the chosen theme.
    @AppStorage(AppAppearance.storageKey) private var appearanceRaw = AppAppearance.system.rawValue
    @Environment(\.colorScheme) private var systemScheme
    /// With VoiceOver on the chrome stays up (no auto-hide) and the page gets an element of its
    /// own to turn pages with, see `voiceOverPage`.
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled

    /// Effective dark/light for the reader. Named colors (assets) don't resolve reliably
    /// inside a fullScreenCover, so the background is computed from this directly.
    private var readerIsDark: Bool {
        switch AppAppearance.from(appearanceRaw) {
        case .dark:   return true
        case .light:  return false
        case .system: return systemScheme == .dark
        }
    }

    /// Letterbox behind the page: a neutral grey so the page edges read without the glare
    /// of white (light) or the harshness of black (dark) — a bright mat in light mode, a
    /// deep one in dark mode. When the paper effect is on, the grey is warmed toward the
    /// page's cream tone, tracking the effect's own *warmth* setting (0 = neutral grey,
    /// 1 = full cream) so the mat always matches how warm the pages actually look; with the
    /// effect off it stays neutral. The UIKit collection view draws the actual letterbox, so
    /// the same colour is handed to it (see `ReaderHost`); the SwiftUI copy backs the loading state.
    private var readerBackground: Color { Color(readerBackgroundUIColor) }
    private var readerBackgroundUIColor: UIColor {
        // Warmth follows the paper effect: its warmth slider (0…1) while enabled, else neutral.
        let warmth = paper.isEnabled ? max(0, min(1, paper.params.warmth)) : 0
        let neutral, warm: (r: CGFloat, g: CGFloat, b: CGFloat)
        if readerIsDark {
            neutral = (0.16, 0.16, 0.17); warm = (0.20, 0.17, 0.13)   // deep mat → warm amber
        } else {
            neutral = (0.64, 0.64, 0.65); warm = (0.68, 0.64, 0.55)   // bright mat → warm cream
        }
        return UIColor(red:   neutral.r + (warm.r - neutral.r) * warmth,
                       green: neutral.g + (warm.g - neutral.g) * warmth,
                       blue:  neutral.b + (warm.b - neutral.b) * warmth,
                       alpha: 1)
    }

    @State private var store: PageImageStore?
    @State private var currentPage = 0
    @State private var chromeVisible = true
    /// Pending auto-hide of the chrome (armed on show, cancelled on manual hide / rotation /
    /// leaving the reader / an open sheet). Nil when nothing is scheduled.
    @State private var autoHideTask: Task<Void, Never>?
    @State private var paperVersion = 0
    @State private var jumpTarget: Int?
    @State private var showGrid = false
    /// The reader settings menu is open, which holds off the auto-hide like the page grid.
    @State private var showSettings = false
    /// The bookmark whose story is being picked from the reader (the bookmark button's long-press
    /// menu). Holds off the auto-hide like the page grid.
    @State private var storyBookmark: Bookmark?
    /// The bookmark button's long-press menu is on screen. The chrome it hangs off must not fade
    /// under it.
    @State private var bookmarkMenuOpen = false
    @State private var bookmarkTick = 0   // nudges the view when bookmarks change
    @State private var bookmarkingPages: Set<Int> = []   // pages with an add in flight — guards double-taps
    /// One open = one count. @State is per-presentation, which is exactly the semantics
    /// wanted — see `setup()`.
    @State private var didCountOpen = false
    /// Guards the one-shot archive open, which `store` can no longer do itself now that it
    /// arrives asynchronously — see `setup()`.
    @State private var didStartOpen = false
    /// Whether the reader is currently sideways, measured rather than inferred from the size
    /// class (which is regular in both orientations on iPad). Gates the drag-down dismiss —
    /// see `body`.
    @State private var isLandscape = false
    /// The reader is holding the interface sideways, because the landscape button in the bottom
    /// bar was tapped. Per presentation on purpose: it is an act on the comic in front of you,
    /// not a preference, so the next comic starts on the device orientation again. Held through
    /// a trip to another app and back, which is what `OrientationGate.holdLandscape` is for.
    @State private var holdsLandscape = false
    /// Reaches the live reader for a VoiceOver page step.
    @State private var readerHandle = ReaderHandle()
    /// Keeps a look at a bookmark from overwriting the resume page, see `ReadingProgressGate`.
    @State private var progressGate = ReadingProgressGate()

    // MARK: Folder-backed fetch (only used when this comic's bytes aren't local)
    //
    // The single funnel: every way into the reader lands here, so materialising a folder-backed
    // comic's archive on demand is done once, in `ensureLocalThenOpen`, rather than at each call
    // site. The fetch itself belongs to `DownloadManager`, and the reader only watches it: opening
    // a comic the library is already fetching joins that download instead of starting a second
    // one, and leaving the reader mid-fetch no longer throws the megabytes away.

    /// True while the archive is being fetched from the library folder — shows the download state
    /// instead of the plain open spinner.
    @State private var isDownloading = false
    /// Set when the fetch fails, which raises the resolve dialog (update folder path / choose a
    /// file / cancel). Nil the rest of the time. Stays set until the source is really sorted out,
    /// so the reader can't be left waiting on a picker that came back empty (see `ComicResolve`).
    @State private var resolveRequest: ComicResolveRequest?
    /// The fetch was stopped rather than failed (from here or from the library), so the reader
    /// waits on nothing and offers to start it again.
    @State private var didStopFetch = false

    private var pageCount: Int { store?.pageCount ?? book.pageCount }
    private var currentBookmark: Bookmark? {
        _ = bookmarkTick
        return book.bookmarks.first { $0.pageIndex == currentPage }
    }
    private var isBookmarked: Bool { currentBookmark != nil }

    var body: some View {
        ZStack {
            readerBackground.ignoresSafeArea()

            if let store, store.pageCount > 0 {
                ReaderHost(store: store,
                           settings: settings,
                           // Threaded in as a plain value (not just the `$settings.doublePage`
                           // binding in the menu) so `body` actually READS it: under fine-grained
                           // @Observable tracking that read is what re-renders here and drives
                           // updateUIViewController → syncLayoutMode when the toggle flips.
                           doublePage: settings.doublePage,
                           startIndex: clampedStart(store.pageCount),
                           currentPage: $currentPage,
                           paperVersion: paperVersion,
                           jumpTarget: $jumpTarget,
                           backgroundColor: readerBackgroundUIColor,
                           onToggleChrome: toggleChrome,
                           onReachedEnd: markRead,
                           onRequestClose: close,
                           onToggleBookmark: toggleBookmark,
                           onToggleLandscape: toggleLandscapeHold,
                           onPageReported: progressGate.reached,
                           handle: readerHandle)
                    .ignoresSafeArea()
                if voiceOverEnabled { voiceOverPage(count: store.pageCount) }
            } else if store != nil {
                // Archive couldn't be opened (missing / corrupt after import). A folder comic's
                // bytes can simply be fetched again, so it gets the way out a hand import can't.
                ReaderUnavailableView(onDownloadAgain: book.sourceRelativePath != nil ? downloadAgain : nil)
            } else if resolveRequest != nil {
                // Fetch failed — the resolve dialog below drives the choice; this is what sits
                // behind it (and what remains if the user dismisses without choosing), with the
                // way back in, since the dialog can be dismissed by tapping outside it.
                ReaderNotDownloadedView(onRetry: retryFetch)
            } else if isDownloading {
                ReaderDownloadingView(book: book) { downloads.cancel(book.id) }
            } else if didStopFetch {
                // The download was stopped, here or from the library. Same state as a failed
                // fetch minus the explanation: there's nothing wrong, it just isn't here.
                ReaderNotDownloadedView(onRetry: retryFetch)
            } else {
                ProgressView().tint(.secondary)   // reads on both the dark and the light letterbox mat
            }

            // Keep the chrome in the hierarchy always (fade via opacity) so the
            // SwiftUI layout is identical whether it's shown or hidden — otherwise
            // removing it changes how the hosted reader is laid out mid-rotation
            // and the resize drops out of the animation (janky rotation). The fade is
            // applied per Liquid-Glass island inside `chrome` (each `.glassEffect`
            // carries its own `.opacity(chromeVisible …)`), NOT here as one group
            // opacity over the whole VStack: a group `.opacity` whose subtree holds
            // backdrop-filter (glass) views forces the render server to re-blur the
            // full-screen backdrop into an offscreen buffer on every frame of the
            // fade, which dropped frames as the chrome faded. Per-island alpha animates
            // each small glass layer against a cached backdrop instead.
            chrome
                .allowsHitTesting(chromeVisible)
                .accessibilityHidden(!chromeVisible)   // faded out is gone for VoiceOver too
        }
        .statusBarHidden(!chromeVisible)
        .preferredColorScheme(AppAppearance.from(appearanceRaw).colorScheme)
        // No SYSTEM drag-down dismiss while sideways. The zoom would have to land back on a cover
        // that only exists in portrait, and the rotation can't be got out of the way first the
        // way the Close button does it (`close()`): an interactive dismiss is already under way
        // by the time anyone could ask. The landscape reader has its own pull down instead,
        // which ends in `close()` and so rotates first (see ReaderCollectionController).
        .interactiveDismissDisabled(isLandscape)
        .onGeometryChange(for: Bool.self) { $0.size.width > $0.size.height } action: { nowLandscape in
            guard nowLandscape != isLandscape else { return }   // a real portrait/landscape flip
            isLandscape = nowLandscape
            // Orientation change: clear the controls at once (no fade) so the glass never has to
            // blur the page grain through the rotation, and the reflow is seen unobstructed.
            var noAnim = Transaction()
            noAnim.disablesAnimations = true
            withTransaction(noAnim) { chromeVisible = false }
            cancelAutoHide()
        }
        .task { await setup() }
        .onAppear { fileOpener.openReaders += 1 }
        // A widget tap while reading: the same comic is simply kept, another one closes this
        // reader so the root can present it (see RootTabView.presentWidgetComic).
        .onChange(of: fileOpener.comicToken) { _, _ in
            guard let id = fileOpener.pendingComicID else { return }
            if id == book.id { _ = fileOpener.consumeComicID() } else { close() }
        }
        .onDisappear {
            fileOpener.openReaders -= 1
            cancelAutoHide()
            persistProgress()   // durable checkpoint on leaving the reader
            // Guaranteed portrait reset on close — a fallback for the controller's
            // viewWillDisappear (which doesn't always fire for a fullScreenCover), so a
            // forced landscape never lingers after leaving the reader.
            OrientationGate.lockPortrait()
        }
        // Save the resume page when the app leaves the foreground (progress only needs to
        // survive backgrounding / closing, not every page turn — see persistProgress).
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                persistProgress()
            }
        }
        .onChange(of: paper.isEnabled) { reloadPaper() }
        .onChange(of: paper.params) { reloadPaper() }
        .onChange(of: voiceOverEnabled) { _, isOn in
            if isOn { cancelAutoHide() } else if chromeVisible { armAutoHide() }
        }
        .onChange(of: showGrid) { _, isOpen in
            // Pause the auto-hide while the page grid is up; resume it when the grid closes.
            if isOpen { cancelAutoHide() } else if chromeVisible { armAutoHide() }
        }
        .onChange(of: showSettings) { _, isOpen in
            // Same for the settings menu: the chrome it hangs off must not fade under it.
            if isOpen { cancelAutoHide() } else if chromeVisible { armAutoHide() }
        }
        .onChange(of: storyBookmark == nil) { _, isClosed in
            // Same for the story picker. Its choice changes the menu's wording, hence the nudge.
            if isClosed {
                bookmarkTick += 1
                if chromeVisible { armAutoHide() }
            } else {
                cancelAutoHide()
            }
        }
        .sheet(item: $storyBookmark) { StoryPickerView(bookmark: $0) }
        .sheet(isPresented: $showGrid) {
            if let store {
                PageGridView(store: store, pageCount: store.pageCount, current: currentPage) { page in
                    // Persist the jump here (a clean user event) and update the counter.
                    // The scroll itself is driven by jumpTarget inside updateUIViewController,
                    // where a state change wouldn't reliably fire onChange.
                    currentPage = page
                    progressGate.moved()
                    persistProgress()
                    jumpTarget = page
                    showGrid = false
                }
                // A default sheet is a narrow centred card on iPad — too skinny for a page grid.
                // `.page` sizes it to near full-screen there so the thumbnails get the width;
                // no effect on a phone, where sheets are already edge-to-edge.
                .presentationSizing(.page)
            }
        }
        // A folder-backed comic that wouldn't fetch. Shared with the library, which can now start
        // the same download and hit the same wall (see `ComicResolve`). Resolving it here means
        // trying this comic again; cancelling means there is nothing to read, so the reader goes.
        .comicResolve($resolveRequest, onResolved: { _ in retryFetch() }, onCancel: close)
    }

    // MARK: Chrome

    private var chrome: some View {
        VStack {
            topBar
            Spacer()
            if hasPages { bottomBar }
        }
        // Standard label colour so the chrome icons are dark on light and white on dark,
        // matching the system reading apps. The buttons sit on Liquid Glass.
        .foregroundStyle(.primary)
    }

    /// False once an archive fails to open (pageCount 0) — the page counter and the reading
    /// controls have nothing to act on, so the chrome shows just the Close button.
    private var hasPages: Bool { pageCount > 0 }

    private var topBar: some View {
        HStack {
            circleButton("xmark", label: "Close", action: close)
            Spacer()
            if hasPages {
                Text("\(currentPage + 1) / \(pageCount)")
                    .font(.subheadline.weight(.semibold))
                    .monospacedDigit()
                    .padding(.horizontal, 14).padding(.vertical, 7)
                    .glassEffect(in: Capsule())
                    .opacity(chromeVisible ? 1 : 0)   // per-island fade — see `chrome`
                    .accessibilityLabel("Page \(currentPage + 1) of \(pageCount)")
            }
            Spacer()
            if hasPages { settingsMenu }
        }
        .padding(.horizontal)
        .padding(.top, 8)
    }

    /// Top-right overlay: the GLOBAL reader toggles (paper effect + double page),
    /// changed right here with the page as a live preview.
    ///
    /// A UIKit menu button rather than a SwiftUI `Menu`, because the reader has to know while the
    /// menu is up: the chrome faded away underneath it after the usual 2 seconds. Its open state
    /// pauses the auto-hide like the page grid's does.
    private var settingsMenu: some View {
        SettingsMenuButton(isPaperOn: paper.isEnabled,
                           isDoublePage: settings.doublePage,
                           onPaper: { paper.isEnabled.toggle() },
                           onDoublePage: { settings.doublePage.toggle() },
                           onMenuPresented: { showSettings = $0 })
            .frame(width: 44, height: 44)   // ≥ 44pt touch target
            .glassEffect(in: Circle())
            .opacity(chromeVisible ? 1 : 0)   // per-island fade — see `chrome`
    }

    private var bottomBar: some View {
        HStack(spacing: 26) {
            // A plain tap toggles the bookmark as before; a long press offers the story picker.
            BookmarkBarButton(isBookmarked: isBookmarked,
                              hasStory: currentBookmark?.hasStory ?? false,
                              onTap: toggleBookmark,
                              onAssignStory: assignStoryToCurrentPage,
                              onMenuPresented: bookmarkMenuPresented)
                .frame(width: 44, height: 44)
            barButton("square.grid.2x2", label: "Page grid") { showGrid = true }
            barButton("rectangle.landscape.rotate",
                      label: holdsLandscape ? "Follow device orientation" : "Read in landscape",
                      tint: holdsLandscape ? .accentColor : .primary) {
                toggleLandscapeHold()
            }
        }
        .padding(.horizontal, 24).padding(.vertical, 13)
        .glassEffect(in: Capsule())
        .opacity(chromeVisible ? 1 : 0)   // per-island fade — see `chrome`
        .padding(.bottom, 10)
    }

    private func circleButton(_ icon: String, label: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.headline)
                .frame(width: 44, height: 44)   // ≥ 44pt touch target
                .glassEffect(in: Circle())
                .opacity(chromeVisible ? 1 : 0)   // per-island fade — see `chrome`
        }
        .accessibilityLabel(label)
    }

    private func barButton(_ icon: String, label: LocalizedStringKey, tint: Color = .primary, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(tint)
                .frame(width: 44, height: 44)   // ≥ 44pt touch target
        }
        .accessibilityLabel(label)
    }

    /// VoiceOver only. The pages are bare images with nothing to read out or adjust, so one
    /// element over the whole reader stands in for them: it says which page this is, swiping up
    /// or down on it turns the page (the reader's own step, so spreads and the strip behave as
    /// they do for an edge tap), a double tap shows or hides the controls, and the escape gesture
    /// closes the comic. Not there at all without VoiceOver, so touches and gestures are untouched.
    private func voiceOverPage(count: Int) -> some View {
        Color.clear
            .contentShape(Rectangle())
            .ignoresSafeArea()
            .accessibilityElement()
            .accessibilityLabel(book.displayTitle)
            .accessibilityValue(Text("Page \(currentPage + 1) of \(count)"))
            .accessibilityHint(Text("Swipe up or down to turn the page."))
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: readerHandle.controller?.accessibilityStep(forward: true)
                case .decrement: readerHandle.controller?.accessibilityStep(forward: false)
                @unknown default: break
                }
            }
            .accessibilityAction { toggleChrome() }
            .accessibilityAction(.escape) { close() }
    }

    // MARK: Chrome visibility

    /// Reveal the chrome, then auto-hide it after a short idle (matching the system reading
    /// apps). The auto-hide is cancelled by a manual hide, an orientation change, an open sheet,
    /// or leaving the reader; see `armAutoHide`.
    private func showChrome() {
        withAnimation(.easeInOut(duration: settings.uiAnimationDuration)) { chromeVisible = true }
        armAutoHide()
    }

    /// Hide the chrome now, cancelling any pending auto-hide.
    private func hideChrome() {
        cancelAutoHide()
        withAnimation(.easeInOut(duration: settings.uiAnimationDuration)) { chromeVisible = false }
    }

    private func toggleChrome() { chromeVisible ? hideChrome() : showChrome() }

    /// Schedule the chrome to fade away after a 2-second idle. Re-arming (another tap) restarts
    /// the clock; an open sheet holds it off until the sheet closes. Uses a cancellable Task so
    /// the fade rides Core Animation on the render server, never a main-thread timer loop.
    /// Never under VoiceOver: the controls would vanish while they are being read out.
    private func armAutoHide() {
        cancelAutoHide()
        guard !showGrid, !showSettings, storyBookmark == nil, !bookmarkMenuOpen,
              !voiceOverEnabled else { return }
        autoHideTask = Task {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            hideChrome()
        }
    }

    private func cancelAutoHide() {
        autoHideTask?.cancel()
        autoHideTask = nil
    }

    /// Closes the reader, rotating back to portrait FIRST when sideways.
    ///
    /// The mask is app-wide and permissive while the reader is up, so everything behind it is
    /// laid out in landscape too — just covered. Dismissing straight away reveals the library
    /// sideways for the moment it takes the rotation to land, which reads as a bug. Rotating
    /// while the reader still covers the screen means there's nothing sideways to see.
    private func close() {
        persistProgress()
        guard OrientationGate.isLandscape else {
            OrientationGate.lockPortrait()
            dismiss()
            return
        }
        OrientationGate.lockPortrait()
        DispatchQueue.main.asyncAfter(deadline: .now() + OrientationGate.settleDuration) {
            dismiss()
        }
    }

    /// Turns the reader sideways and keeps it there, or hands it back to the device.
    ///
    /// The reader is the only thing on screen when this runs, so the rotation is the system's
    /// own animation over the page and the hand-over that rides it (see
    /// `ReaderContainerController.viewWillTransition`). Nothing else in the app is visible to
    /// rotate with it, which is the reason this lives here rather than being decided before the
    /// reader is presented.
    ///
    /// Under the device rotation lock this is the only way to reach the double-page spread at
    /// all: iOS will not turn the interface on its own, so it has to be asked.
    private func toggleLandscapeHold() {
        holdsLandscape.toggle()
        if holdsLandscape { OrientationGate.holdLandscape() } else { OrientationGate.free() }
        // The chrome is cleared by the geometry change that follows (see `body`), so there is
        // deliberately no fade to arrange here.
    }

    // MARK: Actions

    /// Opens the archive, then settles the reader on it.
    ///
    /// The open runs OFF the main actor (`PageImageStore.open`) and everything that needs a real
    /// page count waits for it. It used to happen right here, synchronously: opening is file I/O
    /// that scales with the archive rather than the page, so a big comic — or any comic whose
    /// bytes were cold — froze the whole app until it finished, and the loading state below could
    /// never even draw. Now the spinner shows and the app stays live while it opens.
    ///
    /// Orientation is deliberately not touched here: the reader container handles it in
    /// viewWillAppear/viewWillDisappear (standard UIKit lifecycle) so the rotation rides the
    /// present/dismiss transition instead of flashing afterwards.
    private func setup() async {
        // `store` stays nil for as long as the open takes, so it can't stand in as the guard
        // the way it did when it was assigned synchronously — a second appear would start a
        // second open on top of the first.
        guard !didStartOpen else { return }
        didStartOpen = true

        // The import-time page count came off this same archive, so the counter and the resume
        // page are already right while it opens; the store's own count replaces it below in
        // case the file changed underneath us since.
        currentPage = clampedStart(book.pageCount)

        await ensureLocalThenOpen()
    }

    /// Fetches the archive first when this is a folder-backed comic without local bytes, then
    /// opens it. On a fetch failure it raises the resolve dialog and stops; whatever answers that
    /// dialog comes back through `retryFetch`.
    ///
    /// The presence check is the file system, not `book.hasLocalArchive`: the flag drives the
    /// library badge but can drift (a purged file), and the reader must act on what's actually
    /// on disk. When they disagree, the flag is reconciled below.
    private func ensureLocalThenOpen() async {
        if book.isFolderBacked, !Storage.fm.fileExists(atPath: book.archiveURL.path) {
            guard book.sourceRelativePath != nil else {
                presentResolve(.notConfigured); return
            }
            isDownloading = true
            do {
                // The fetch belongs to `DownloadManager`, not to this view: it may already be
                // running (started from a listing), and it carries on if the reader goes away.
                try await downloads.join(book, in: context)
                isDownloading = false
            } catch let error as LibrarySource.SourceError {
                isDownloading = false
                // Cancelled from here or from a listing: nothing to resolve, just stop.
                if case .cancelled = error { didStopFetch = true; return }
                presentResolve(error)
                return
            } catch is CancellationError {
                isDownloading = false
                didStopFetch = true
                return
            } catch {
                isDownloading = false
                presentResolve(.copyFailed)
                return
            }
        }
        // The reader may have been dismissed while the bytes were coming in. The download
        // outlives it; this open must not.
        guard !Task.isCancelled else { return }
        await openStore()
    }

    /// Try this comic again after the source was sorted out, or after a cancelled download.
    /// Its own task: whatever raised this (the resolve dialog, a button) is not the `.task`
    /// that owns the open.
    private func retryFetch() {
        resolveRequest = nil
        didStopFetch = false
        Task { await ensureLocalThenOpen() }
    }

    /// Throws away a folder comic's local copy that won't open and fetches a fresh one. `store` goes
    /// back to nil first, or the unreadable copy's screen would stay up over the download's ring.
    private func downloadAgain() {
        Importer.evictDownload(book, from: context)
        store = nil
        retryFetch()
    }

    /// Opens the (now-local) archive and settles the reader on it. The open runs OFF the main
    /// actor (`PageImageStore.open`); everything that needs a real page count waits for it.
    private func openStore() async {
        let opened = await PageImageStore.open(bookID: book.id, url: book.archiveURL,
                                               paperEnabled: paper.isEnabled, paperParams: paper.params)
        store = opened
        currentPage = clampedStart(opened.pageCount)
        progressGate.opened(at: currentPage)
        // First reveal auto-hides after the idle too, same as a tap-triggered reveal, but only
        // once there are pages to read (a failed open keeps the Close button up).
        if opened.pageCount > 0 { armAutoHide() }

        // Auto-mark read when opening already on the last page — `.onChange(of: currentPage)`
        // only fires on a change, so a 1-page comic (or resuming on the final page) would
        // otherwise never be marked read despite reaching the end. Guard on pageCount so a
        // comic whose archive failed to open (pageCount 0) isn't marked read. Not for a comic
        // opened on a page of its own, though (see `markRead`).
        if opened.pageCount > 0, currentPage >= opened.pageCount - 1 { markRead() }
        // Count the open once per presentation, riding the save below. openStore() is written to
        // be re-runnable (re-setting a date is idempotent) — incrementing a counter is not,
        // and a double count would be silent and permanent. Guarded on pageCount like
        // markRead above, so a comic whose archive won't open can't gain popularity.
        if opened.pageCount > 0, !didCountOpen {
            didCountOpen = true
            book.openCount += 1
        }
        book.dateOpened = .now
        try? context.save()
        RecentComicSync.refresh(in: context)
    }

    // MARK: Resolve a missing source

    /// Take the failure over from the download manager: whoever is in front explains it, and the
    /// library behind must not raise a second dialog about the same comic.
    private func presentResolve(_ error: LibrarySource.SourceError) {
        downloads.clearFailure(for: book.id)
        resolveRequest = ComicResolveRequest(book: book, error: error)
    }

    private func clampedStart(_ count: Int) -> Int {
        let base = initialPage ?? book.lastReadPage
        return min(max(base, 0), max(count - 1, 0))
    }

    /// Writes the resume page at durable checkpoints (close, backgrounding, a page-grid
    /// jump) rather than on every page turn: a per-turn `save()` republishes the library
    /// @Query (which re-sorts in its body), and reading progress only needs to survive
    /// leaving the reader. Not before the reader has moved, when the comic was opened on a page of
    /// its own (see `ReadingProgressGate`).
    private func persistProgress() {
        guard progressGate.countsAsProgress(peek: initialPage != nil),
              book.lastReadPage != currentPage else { return }
        book.lastReadPage = currentPage
        try? context.save()
        RecentComicSync.refresh(in: context)
    }

    /// Mark the comic read once the last page is reached. Never un-marks automatically —
    /// that stays a manual choice in the cover menu. Bookmarks are untouched. A bookmark on the
    /// last page only counts once the reader has moved, like the resume page.
    private func markRead() {
        guard !book.isRead, progressGate.countsAsProgress(peek: initialPage != nil) else { return }
        book.isRead = true
        try? context.save()
        RecentComicSync.refresh(in: context)
    }

    private func reloadPaper() {
        store?.setPaper(enabled: paper.isEnabled, params: paper.params)
        paperVersion += 1
    }

    private func toggleBookmark() {
        if let existing = book.bookmarks.first(where: { $0.pageIndex == currentPage }) {
            try? Storage.fm.removeItem(at: existing.thumbURL)
            context.delete(existing)
            try? context.save()
            bookmarkTick += 1
        } else {
            addBookmark()
        }
    }

    /// "Assign to Story…" from the bookmark button's menu. A page that isn't bookmarked yet is
    /// bookmarked first: a story belongs to a bookmark, and asking for one says the page matters.
    private func assignStoryToCurrentPage() {
        if let existing = book.bookmarks.first(where: { $0.pageIndex == currentPage }) {
            storyBookmark = existing
        } else {
            addBookmark { storyBookmark = $0 }
        }
    }

    /// The bookmark button's long-press menu opened or closed: hold the auto-hide while it is up,
    /// restart the clock once it is gone (unless it opened the picker, which holds it in turn).
    private func bookmarkMenuPresented(_ isOpen: Bool) {
        bookmarkMenuOpen = isOpen
        if isOpen { cancelAutoHide() } else if chromeVisible { armAutoHide() }
    }

    /// Bookmarks the current page, then hands the new bookmark to `completion` once it is saved.
    private func addBookmark(then completion: ((Bookmark) -> Void)? = nil) {
        let page = currentPage
        // Adding is async (a thumbnail decode) and isBookmarked stays false until it
        // commits, so a second tap in that window would insert a duplicate bookmark for
        // the same page. Guard the page until this add resolves.
        guard !bookmarkingPages.contains(page) else { return }
        bookmarkingPages.insert(page)
        // Bookmark cards render at the same full-width size as covers, so match
        // the cover resolution rather than a small thumbnail.
        Task { @MainActor in
            defer { bookmarkingPages.remove(page) }
            guard let image = await store?.thumbnail(at: page, maxPixel: ImageDownsampler.libraryCardPixel) else { return }
            let name = "\(UUID().uuidString).jpg"
            // Encode and write off the main actor: a full-size JPEG encode is a dropped frame
            // or two right as the bookmark button animates.
            let url = Storage.bookmarkThumbURL(name)
            let written = await Task.detached(priority: .userInitiated) {
                ImageDownsampler.writeJPEG(image, to: url)
            }.value
            guard written else { return }
            // The page's shape, free: the carousel needs it to size an uncropped card, and
            // the decoded image is right here. Older bookmarks get it backfilled from the
            // thumbnail's header instead.
            let aspect: Double? = image.size.height > 0
                ? Double(image.size.width / image.size.height) : nil
            let mark = Bookmark(pageIndex: page, thumbName: name,
                                pageAspect: aspect, book: book)
            context.insert(mark)
            try? context.save()
            bookmarkTick += 1
            completion?(mark)
        }
    }
}

/// The bottom bar's bookmark button: a tap toggles the bookmark, a long press offers "Assign to
/// Story…". UIKit rather than a SwiftUI Button because the reader has to know while that menu is
/// up, so the chrome's auto-hide can wait for it, and neither a SwiftUI `Menu` nor `.contextMenu`
/// reports opening or closing. A UIButton with a menu that isn't its primary action keeps the tap
/// on touch-up exactly as before and opens the menu only on a long press. It sits in the chrome,
/// above the page view, so the reader's own edge taps never see these touches.
private struct BookmarkBarButton: UIViewRepresentable {
    let isBookmarked: Bool
    let hasStory: Bool
    let onTap: () -> Void
    let onAssignStory: () -> Void
    let onMenuPresented: (Bool) -> Void

    final class Coordinator {
        var parent: BookmarkBarButton
        init(_ parent: BookmarkBarButton) { self.parent = parent }
    }

    /// Tells its owner when the long-press menu appears and goes. UIControl is the delegate of
    /// the button's own context menu interaction, so these overrides see exactly that menu.
    final class MenuButton: UIButton {
        var onMenuPresented: ((Bool) -> Void)?

        override func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                             willDisplayMenuFor configuration: UIContextMenuConfiguration,
                                             animator: (any UIContextMenuInteractionAnimating)?) {
            super.contextMenuInteraction(interaction, willDisplayMenuFor: configuration, animator: animator)
            onMenuPresented?(true)
        }

        override func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                             willEndFor configuration: UIContextMenuConfiguration,
                                             animator: (any UIContextMenuInteractionAnimating)?) {
            super.contextMenuInteraction(interaction, willEndFor: configuration, animator: animator)
            onMenuPresented?(false)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> MenuButton {
        let button = MenuButton(type: .system)
        let coordinator = context.coordinator
        button.addAction(UIAction { _ in coordinator.parent.onTap() }, for: .primaryActionTriggered)
        button.showsMenuAsPrimaryAction = false
        button.onMenuPresented = { coordinator.parent.onMenuPresented($0) }
        return button
    }

    func updateUIView(_ button: MenuButton, context: Context) {
        context.coordinator.parent = self
        // The same symbol, size and colours the SwiftUI bar buttons beside it use.
        let symbol = UIImage.SymbolConfiguration(textStyle: .title3)
        button.setImage(UIImage(systemName: isBookmarked ? "bookmark.fill" : "bookmark",
                                withConfiguration: symbol), for: .normal)
        button.tintColor = isBookmarked ? UIColor(Color.accentColor) : .label
        button.accessibilityLabel = isBookmarked ? String(localized: "Remove bookmark")
                                                 : String(localized: "Add bookmark")

        let title = hasStory ? String(localized: "Change Story…") : String(localized: "Assign to Story…")
        // Rebuilt only when the wording changes, never under an open menu for no reason.
        if button.menu?.children.first?.title != title {
            let coordinator = context.coordinator
            button.menu = UIMenu(children: [
                UIAction(title: title, image: UIImage(systemName: "text.book.closed")) { _ in
                    coordinator.parent.onAssignStory()
                }
            ])
            // VoiceOver can't long-press its way to the menu, so the same choice is an action.
            button.accessibilityCustomActions = [
                UIAccessibilityCustomAction(name: title) { _ in
                    coordinator.parent.onAssignStory()
                    return true
                }
            ]
        }
    }
}

/// The top bar's settings button: a tap opens the Paper Effect / Double Page menu. UIKit for the
/// same reason as `BookmarkBarButton`: a SwiftUI `Menu` doesn't report opening or closing, and the
/// reader must hold the chrome's auto-hide while it is up.
private struct SettingsMenuButton: UIViewRepresentable {
    let isPaperOn: Bool
    let isDoublePage: Bool
    let onPaper: () -> Void
    let onDoublePage: () -> Void
    let onMenuPresented: (Bool) -> Void

    final class Coordinator {
        var parent: SettingsMenuButton
        init(_ parent: SettingsMenuButton) { self.parent = parent }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> BookmarkBarButton.MenuButton {
        let button = BookmarkBarButton.MenuButton(type: .system)
        let coordinator = context.coordinator
        button.showsMenuAsPrimaryAction = true
        button.onMenuPresented = { coordinator.parent.onMenuPresented($0) }
        button.setImage(UIImage(systemName: "slider.horizontal.3",
                                withConfiguration: UIImage.SymbolConfiguration(textStyle: .headline)),
                        for: .normal)
        button.tintColor = .label
        button.accessibilityLabel = String(localized: "Reader settings")
        // Built on every open, so the checkmarks always show the current state.
        button.menu = UIMenu(children: [UIDeferredMenuElement.uncached { completion in
            let parent = coordinator.parent
            completion([
                UIAction(title: String(localized: "Paper Effect"), image: UIImage(systemName: "doc.plaintext"),
                         state: parent.isPaperOn ? .on : .off) { _ in coordinator.parent.onPaper() },
                UIAction(title: String(localized: "Double Page"), image: UIImage(systemName: "book.pages"),
                         state: parent.isDoublePage ? .on : .off) { _ in coordinator.parent.onDoublePage() },
            ])
        }])
        return button
    }

    func updateUIView(_ button: BookmarkBarButton.MenuButton, context: Context) {
        context.coordinator.parent = self
    }
}

/// Shown when a comic's archive can't be opened — moved, deleted, or corrupted after import.
/// Reachable via the reader's Close button in the chrome above.
private struct ReaderUnavailableView: View {
    /// Set for a comic from the library folder, whose local copy can be replaced from there.
    var onDownloadAgain: (() -> Void)?

    var body: some View {
        ContentUnavailableView {
            Label("Couldn't open this comic", systemImage: "exclamationmark.triangle")
        } description: {
            Text("The file may have been moved, or is no longer a readable CBZ archive.")
        } actions: {
            if let onDownloadAgain {
                Button("Download Again", action: onDownloadAgain).buttonStyle(.borderedProminent)
            }
        }
    }
}

/// Shown while a folder-backed comic's archive is being fetched from the library folder: the
/// same ring the library shows, at a size worth tapping, with the stop mark in the middle.
///
/// A leaf that looks the download up itself, so the megabyte-by-megabyte progress re-renders
/// this and nothing else.
private struct ReaderDownloadingView: View {
    let book: ComicBook
    let onCancel: () -> Void

    @Environment(DownloadManager.self) private var downloads

    var body: some View {
        VStack(spacing: 14) {
            Button(action: onCancel) {
                // Grey rather than accent: it sits alone on the letterbox mat, where the accent
                // would shout, and the rest of the loading state is grey too. One ring for the
                // whole fetch — it turns while the copy is still working out how big this is,
                // then fills (see `DownloadRing`).
                DownloadRing(progress: downloads.ticket(for: book.id)?.progress ?? 0,
                             size: 56, glyph: "stop.fill", tint: .secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Stop downloading")

            Text("Downloading from your library…")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }
}

/// Sits behind the resolve dialog when a folder-backed comic won't fetch, and remains if the
/// user dismisses the dialog without choosing. It carries the way back in, since a dialog
/// dismissed by tapping outside would otherwise leave the Close button as the only move.
private struct ReaderNotDownloadedView: View {
    let onRetry: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("Not downloaded", systemImage: "icloud.slash")
        } description: {
            Text("This comic isn’t on your device yet.")
        } actions: {
            Button("Download", action: onRetry).buttonStyle(.borderedProminent)
        }
    }
}
