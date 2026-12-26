//
//  PeekCarouselView.swift
//  Comic Reader
//
//  The cover carousel: one large, uncropped cover centred with its neighbours peeking in
//  either side, swiped left/right, with the centred comic's details pinned below, and one
//  page further down its bookmarks and what its ComicInfo.xml says. Used by the Library's
//  "Discover" mode (which adds the filter segments) and by Recents.
//
//  That second page shows `ComicMetadataSection` — the same view the grid and the list reach
//  through `ComicDetailView`'s sheet. Here it's inline, because the deck above it is already
//  the header a sheet would have to draw.
//
//  Ordering is NOT decided here — the caller hands the books in already, so Discover follows
//  the Library's sort menu and Recents its most-recent-first query. The segments only pick
//  WHICH comics are in the deck.
//
//  SMOOTHNESS — why this is split into three views. The deck lives inside a vertical PAGING
//  ScrollView (the "swipe down for details" page). The carousel writes the centred comic's id
//  as you swipe; if the container that owns that id also draws the ScrollView, then every swipe
//  frame re-describes the ScrollView and nudges the settling card. So the centred id lives in a
//  tiny `@Observable` (`DeckCenter`), and only the two subviews that actually show the centred
//  comic — the pinned panel and the detail page — read it. The container never does, so a swipe
//  never re-describes the scroll. (The Bookmarks deck needs none of this: it's a plain VStack
//  with no scroll around it, which is exactly why it was already smooth.)
//

import SwiftUI
import SwiftData

/// Which comics the Library's Discover mode puts in the deck. Order comes from the sort menu;
/// this only filters. Raw string in @AppStorage, like `LibrarySort` / `LibraryViewMode`.
enum DiscoveryFilter: String, CaseIterable, Identifiable {
    case discover, popular, dust

    var id: String { rawValue }

    var label: String {
        switch self {
        case .discover: return String(localized: "Discover")
        case .popular:  return String(localized: "Popular")
        case .dust:     return String(localized: "Gathering Dust")
        }
    }

    /// Popularity is "you came back to it" (opened more than once); dust is "you never opened
    /// it at all". A comic opened exactly once is neither — it only shows under Discover.
    func matches(_ book: ComicBook) -> Bool {
        switch self {
        case .discover: return true
        case .popular:  return book.openCount >= 2
        case .dust:     return book.openCount == 0
        }
    }

    var emptyTitle: String {
        switch self {
        case .discover: return String(localized: "No comics")
        case .popular:  return String(localized: "Nothing's popular yet")
        case .dust:     return String(localized: "Nothing's gathering dust")
        }
    }

    var emptyMessage: String {
        switch self {
        case .discover: return String(localized: "Import a CBZ to get started.")
        case .popular:  return String(localized: "Comics you open more than once show up here.")
        case .dust:     return String(localized: "You've opened every comic in your library.")
        }
    }

    var emptyIcon: String {
        switch self {
        case .discover: return "books.vertical"
        case .popular:  return "flame"
        case .dust:     return "wind"
        }
    }

    static func from(_ raw: String) -> DiscoveryFilter { DiscoveryFilter(rawValue: raw) ?? .discover }
}

/// The carousel's centred comic, as a reference type so it can change without re-rendering the
/// view that owns it — only the subviews that read it. `id` tracks the deck live as you swipe;
/// `settledID` trails it by a beat (the debounce) so the heavy detail page and the panel's
/// bookmark hint update once the swipe stops, not for every card the deck flies past.
@Observable final class DeckCenter {
    var id: UUID?
    var settledID: UUID?
    /// Whether the deck is moving: dragged, decelerating, or gliding into its snap. Written by the
    /// deck's scroll phase and read only on the settle paths, never in a body, so observation
    /// ignores it — flipping it re-renders nothing.
    @ObservationIgnored var isScrolling = false

    /// Publishes the live centre as the settled one. Guarded so landing on the same comic again
    /// (a drag that snaps back) doesn't rebuild the detail page for nothing.
    func settle() {
        if settledID != id { settledID = id }
    }
}

struct PeekCarouselView: View {
    /// Already in the order they should appear — the Library passes its sorted books, Recents
    /// its most-recently-opened-first query.
    let books: [ComicBook]
    /// Library shows the filter segments; Recents doesn't (its deck is simply "what you opened").
    var showsFilters: Bool = true
    /// Bumped by the Library's shuffle button to glide to a random comic in the current deck.
    var randomTrigger: Int = 0
    /// Only Recents supplies this — it puts a "forget this one" button in the panel, which the
    /// cover grid used to offer via its context menu.
    var onRemoveFromRecents: ((ComicBook) -> Void)? = nil
    /// Pair with `.navigationTransition(.zoom(sourceID: book.id, in:))` on the reader the
    /// caller presents: the cover grows into the reader, and the presentation gains the
    /// system's interactive drag-down dismiss.
    var transitionNamespace: Namespace.ID? = nil
    /// Set by the Library to bring one comic to the centre — used when a comic is opened from
    /// outside the app, which focuses it here rather than opening the reader. One-shot: cleared
    /// back to nil once the deck has moved, so returning to this view later doesn't re-snap.
    var focusID: Binding<UUID?>? = nil
    /// The page is nil for "open where you left off", or a bookmark's page for a direct jump.
    let onOpen: (ComicBook, Int?) -> Void

    @Environment(\.modelContext) private var context
    /// Only touched by the delete action, never read in `body`, so it adds nothing to what the
    /// container re-renders on.
    @Environment(DownloadManager.self) private var downloads
    @AppStorage("library.discoveryMode") private var filterRaw = DiscoveryFilter.discover.rawValue

    /// The centred comic. A reference type on purpose — see the file header. `body` never reads
    /// `center.id`, only passes `center` down, so a swipe re-renders the panel and the detail
    /// page but NOT this container (and therefore not the scroll it draws).
    @State private var center = DeckCenter()
    /// The comic the delete menu is confirming, if any. Drives the confirmation dialog below.
    @State private var bookToDelete: ComicBook?
    /// The bookmark whose story assignment is being picked, if any. Owned here for the same reason
    /// as `bookToDelete`: one sheet per screen instead of one per card.
    @State private var bookmarkForStory: Bookmark?
    /// A focus request that had to switch the filter to Discover first (the comic wasn't in the
    /// current segment). Held until the filter change lands, then centred — see `focus(on:)`.
    @State private var pendingFocusAfterFilterChange: UUID?

    private static let deckAnchor = "deck"
    private static let detailAnchor = "detail"

    private var filter: DiscoveryFilter { .from(filterRaw) }

    private var visibleBooks: [ComicBook] {
        guard showsFilters else { return books }
        let filtered = books.filter { filter.matches($0) }
        // Popular is *about* how often a comic was opened, so it orders itself — most-opened
        // first — instead of following the library's sort menu like the other segments do.
        // Tie-break on dateAdded so equal-count comics keep a stable order across recomputes.
        guard filter == .popular else { return filtered }
        return filtered.sorted { ($0.openCount, $0.dateAdded) > ($1.openCount, $1.dateAdded) }
    }

    /// A binding to the centred id for `PeekDeck`'s `.scrollPosition`. Creating it doesn't read
    /// `center.id` (the getter runs later, inside the deck), so this container stays off the
    /// swipe's re-render path.
    private var centerBinding: Binding<UUID?> {
        Binding { center.id } set: { center.id = $0 }
    }

    /// The deck fills exactly one screen; the centred comic's bookmarks and metadata sit on the
    /// next. A comic with neither has content exactly one screen tall, so `.basedOnSize` means
    /// it doesn't scroll or bounce at all — indistinguishable from a plain deck.
    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                VStack(spacing: 0) {
                    // Exactly one container height — which is also `.paging`'s page size, so
                    // the page boundary lands on the section's first pixel by construction
                    // rather than by arithmetic. The tab bar's room is no longer reserved by
                    // hand — the native TabView insets the scroll content.
                    deck(proxy: proxy)
                        .containerRelativeFrame(.vertical)
                        .id(Self.deckAnchor)

                    CarouselDetailPage(books: visibleBooks, center: center, onOpen: onOpen,
                                       bookmarkForStory: $bookmarkForStory)
                        .id(Self.detailAnchor)
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollTargetBehavior(.paging)
            .scrollIndicators(.hidden)
            .confirmationDialog("Delete “\(bookToDelete?.displayTitle ?? "")”?",
                                isPresented: Binding(get: { bookToDelete != nil },
                                                     set: { if !$0 { bookToDelete = nil } }),
                                titleVisibility: .visible, presenting: bookToDelete) { book in
                Button("Delete", role: .destructive) { deleteFromCarousel(book) }
                Button("Cancel", role: .cancel) {}
            } message: { book in
                Text(book.isFolderBacked
                     ? "This removes the entry and its bookmarks from your library. The file in your comic folder is left untouched."
                     : "This removes the comic and its bookmarks from your library.")
            }
            // Reading this here doesn't put the container on a swipe's re-render path: it only
            // changes when the sheet opens or closes, exactly like `bookToDelete` above.
            .sheet(item: $bookmarkForStory) { StoryPickerView(bookmark: $0) }
            .task { await backfillCoverAspects() }
            .onAppear {
                // A focus set before this view existed (a cold-launch open) is handled here,
                // since onChange won't fire for a value that arrived with the view.
                if let id = focusID?.wrappedValue {
                    focus(on: id)
                    focusID?.wrappedValue = nil
                } else if center.id == nil {
                    center.id = visibleBooks.first?.id
                }
            }
            .onChange(of: focusID?.wrappedValue) { _, id in
                guard let id else { return }
                focus(on: id)
                focusID?.wrappedValue = nil   // one-shot
            }
            // Any action that drops the centred comic out of the deck (Remove from Recents,
            // Reset Open Count under Popular, a delete) must move the centre to a neighbour.
            // Otherwise `center.id` no longer resolves, the panel falls back to the FIRST comic
            // while the deck still shows the neighbour, and the next menu action hits the wrong one.
            .onChange(of: visibleBooks.map(\.id)) { old, new in
                recenterIfDropped(old: old, new: new)
            }
            .onChange(of: filterRaw) { _, _ in
                // A focus that needed Discover to become visible lands now that the segment has
                // switched; otherwise a plain segment change just re-centres on the first card.
                if let id = pendingFocusAfterFilterChange {
                    pendingFocusAfterFilterChange = nil
                    withAnimation(.snappy(duration: 0.3)) { center.id = id }
                } else {
                    center.id = visibleBooks.first?.id
                }
            }
            // The toolbar's shuffle is reachable while the bookmarks are on screen, so bring
            // the deck back up to show the comic it just moved to.
            .onChange(of: randomTrigger) { _, _ in
                withAnimation(.snappy(duration: 0.3)) { proxy.scrollTo(Self.deckAnchor, anchor: .top) }
                jumpToRandom()
            }
        }
    }

    // MARK: Deck (filters + carousel + pinned panel)

    private func deck(proxy: ScrollViewProxy) -> some View {
        VStack(spacing: 16) {
            if showsFilters { filterPicker }

            if visibleBooks.isEmpty {
                ContentUnavailableView(filter.emptyTitle,
                                       systemImage: filter.emptyIcon,
                                       description: Text(filter.emptyMessage))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                PeekDeck(items: visibleBooks, centeredID: centerBinding, art: art,
                         onOpen: { onOpen($0, nil) },
                         transitionNamespace: transitionNamespace,
                         onScrollingChange: { [center] scrolling in
                             // The settle waits for the deck to come to rest, so the detail page
                             // and the panel's hint rebuild after the snap, never during it.
                             center.isScrolling = scrolling
                             if !scrolling { center.settle() }
                         })
            }

            // Pinned: it doesn't travel with the cards, only its contents change as you swipe.
            // A subview so a swipe re-renders it alone — not this deck, and not the scroll.
            CarouselInfoPanel(books: visibleBooks, center: center,
                              detailAnchor: Self.detailAnchor, proxy: proxy,
                              onOpen: onOpen, onRemoveFromRecents: onRemoveFromRecents,
                              bookToDelete: $bookToDelete)
        }
        // The tab bar's safe area puts the panel right up against the glass. Safe to add
        // inside: `containerRelativeFrame` pins the deck's total height, so this squeezes the
        // content rather than growing the deck — the paging boundary doesn't move.
        .padding(.bottom, 10)
    }

    // MARK: Filter segments

    private var filterPicker: some View {
        Picker("Show", selection: $filterRaw) {
            ForEach(DiscoveryFilter.allCases) { filter in
                Text(filter.label).tag(filter.rawValue)
            }
        }
        .pickerStyle(.segmented)
        .padding(.horizontal)
    }

    // MARK: Deck adapter

    /// How a comic looks in the deck: its cover, and the shape needed to size a card that
    /// doesn't crop it. `coverAspect` is nil only until `backfillCoverAspects` has run over
    /// comics imported before it existed — 2:3 is the usual comic-book cover.
    private func art(_ book: ComicBook) -> PeekArt {
        PeekArt(url: book.coverURL, aspect: book.coverAspect ?? (2.0 / 3.0), label: book.displayTitle)
    }

    // MARK: Actions on the centred comic

    /// Brings a comic to the centre of the deck. If the current segment hides it (a brand-new
    /// comic isn't "popular"), switch to Discover — which shows everything — and let the filter's
    /// onChange finish the move, so the two don't fight over `center.id` in one update.
    private func focus(on id: UUID) {
        if visibleBooks.contains(where: { $0.id == id }) {
            withAnimation(.snappy(duration: 0.3)) { center.id = id }
        } else {
            pendingFocusAfterFilterChange = id
            filterRaw = DiscoveryFilter.discover.rawValue
        }
    }

    /// Deletes the comic from the library. If it's the centred card, move to a neighbour
    /// first so the deck slides there rather than snapping back to the first card (which is
    /// what `peekCentered`'s fallback would do once the id no longer resolves).
    private func deleteFromCarousel(_ book: ComicBook) {
        if center.id == book.id {
            let ids = visibleBooks.map(\.id)
            if let i = ids.firstIndex(of: book.id) {
                center.id = i + 1 < ids.count ? ids[i + 1] : (i > 0 ? ids[i - 1] : nil)
            }
        }
        downloads.cancel(book.id)
        Importer.delete(book, from: context)
    }

    /// The centred comic just left the deck: centre the card that took its place (the next one),
    /// or the previous one if it was last. Picked from the OLD order among the ids still present,
    /// so a comic that left together with it is skipped.
    private func recenterIfDropped(old: [UUID], new: [UUID]) {
        guard let id = center.id, !new.contains(id) else { return }
        let remaining = Set(new)
        guard let i = old.firstIndex(of: id) else {
            center.id = new.first
            return
        }
        let after = old[(i + 1)...].first(where: remaining.contains)
        let before = old[..<i].last(where: remaining.contains)
        center.id = after ?? before ?? new.first
    }

    /// Glide to a random comic in the current deck — the Library's shuffle button in this mode
    /// moves the carousel rather than opening something. Excludes the current one so it always
    /// visibly goes somewhere.
    private func jumpToRandom() {
        let others = visibleBooks.filter { $0.id != center.id }
        guard let pick = others.randomElement() ?? visibleBooks.first else { return }
        withAnimation(.snappy(duration: 0.45)) { center.id = pick.id }
    }

    // MARK: Backfill

    /// Comics imported before `coverAspect` existed have none, and the cards need it to size
    /// without cropping. Probe the JPEG headers off-main (no bitmap decode), then apply in one
    /// batch with a SINGLE save — a per-book save would republish the @Query N times.
    private func backfillCoverAspects() async {
        let pending: [(UUID, URL)] = books
            .filter { $0.coverAspect == nil }
            .compactMap { book in book.coverURL.map { (book.id, $0) } }
        guard !pending.isEmpty else { return }

        let probed: [UUID: Double] = await Task.detached(priority: .utility) {
            var found: [UUID: Double] = [:]
            for (id, url) in pending {
                if let aspect = ImageDownsampler.pixelAspect(ofImageAt: url) { found[id] = aspect }
            }
            return found
        }.value
        guard !probed.isEmpty else { return }

        for book in books where book.coverAspect == nil {
            if let aspect = probed[book.id] { book.coverAspect = aspect }
        }
        try? context.save()
    }
}

// MARK: - Pinned info panel

/// The panel below the deck, pinned so it doesn't travel with the cards. Its own view so a swipe
/// (which changes `center.id`) re-renders just this — not the deck around it, and not the scroll.
/// Title and status track the LIVE centre (cheap stored values, no lag); the "more below" hint
/// reads the SETTLED comic, so swiping past a comic never faults + sorts its bookmarks and the
/// button always matches the page it scrolls to.
private struct CarouselInfoPanel: View {
    let books: [ComicBook]
    let center: DeckCenter
    let detailAnchor: String
    let proxy: ScrollViewProxy
    let onOpen: (ComicBook, Int?) -> Void
    var onRemoveFromRecents: ((ComicBook) -> Void)?
    @Binding var bookToDelete: ComicBook?

    @Environment(\.modelContext) private var context

    /// Fixed, so swiping between comics with different title lengths can't resize the panel and
    /// make the covers jump. The lead-story line is reserved whether or not a comic has one, for
    /// the same reason the height is fixed at all.
    private let panelHeight: CGFloat = 150
    private let buttonLabelHeight: CGFloat = 24

    var body: some View {
        if let book = peekCentered(in: books, id: center.id) {
            panel(book)
                .frame(height: panelHeight)
                .padding(.horizontal)
        }
    }

    private func panel(_ book: ComicBook) -> some View {
        // The "more below" hint reads the SETTLED comic, so it faults at most once per landing —
        // not for every card flown past — and stays in sync with the debounced detail page.
        let settled = peekCentered(in: books, id: center.settledID)
        let markCount = settled?.bookmarks.count ?? 0
        let hasDetailBelow = markCount > 0 || (settled?.hasMetadata ?? false)

        return VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(book.displayTitle)
                    .font(.headline)
                    .lineLimit(1)
                // Rendered even when there's nothing to say, so the rows below don't shift up
                // as you swipe from a tagged comic to an untagged one.
                Text(book.displaySubtitle ?? " ")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            HStack(spacing: 5) {
                if book.isFavorite { FavoriteHeart(size: 12) }
                // Just the cloud here, never the ring: the button below is this panel's download,
                // and two rings for one download in a 150pt panel is one too many.
                if book.isRemote { AvailabilityBadge(size: 12) }
                if let date = book.year.map(String.init) {
                    Text(date)
                    Text("·")
                }
                Text(book.pageCountLabel)
                Text("·")
                Text(book.openCountLabel)
                if book.progress > 0 { ProgressPie(progress: book.progress, size: 12) }
                if book.isRead { ReadCheck(size: 12) }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)

            // Read keeps its label; everything that isn't reading or the bookmarks hint goes
            // in the overflow. With four buttons abreast "Read" was truncated down to nothing.
            HStack(spacing: 10) {
                ReadOrDownloadButton(book: book, fillsWidth: true,
                                     minHeight: buttonLabelHeight) { onOpen(book, nil) }

                // Doubles as the "there's more below" hint: the bookmarks and the metadata live
                // a page down, so their existence is announced up here. Absent when there's
                // neither — which is exactly what keeps the deck a plain deck for an untagged
                // comic you've never bookmarked.
                if hasDetailBelow {
                    Button {
                        withAnimation(.snappy(duration: 0.35)) {
                            proxy.scrollTo(detailAnchor, anchor: .top)
                        }
                    } label: {
                        if markCount == 0 {
                            Image(systemName: "info.circle")
                                .frame(width: 28, height: buttonLabelHeight)
                        } else {
                            Label("\(markCount)", systemImage: "bookmark.fill")
                                .frame(minHeight: buttonLabelHeight)
                        }
                    }
                    .buttonStyle(.bordered)
                    .accessibilityLabel(moreBelowLabel(bookmarks: markCount))
                }

                Menu {
                    // Discover has no cover to long-press — the deck's card opens the comic on a
                    // tap — so this menu is where favouriting lives in this mode.
                    Button { toggleFavorite(book) } label: {
                        Label(book.isFavorite ? String(localized: "Remove from Favorites") : String(localized: "Add to Favorites"),
                              systemImage: book.isFavorite ? "heart.slash" : "heart")
                    }
                    Button { toggleRead(book) } label: {
                        Label(book.isRead ? String(localized: "Mark as Unread") : String(localized: "Mark as Read"),
                              systemImage: book.isRead ? "circle" : "checkmark.circle")
                    }
                    // Discover is where the open count is actually visible (the info panel's
                    // "Opened 7 times"), so clearing it belongs here most of all.
                    if book.openCount > 0 {
                        Button { resetOpenCount(book) } label: {
                            Label("Reset Open Count", systemImage: "arrow.counterclockwise")
                        }
                    }
                    // Same folder-backed availability actions the cover grid and list offer.
                    DownloadMenuItems(book: book)
                    if let onRemoveFromRecents {
                        Button { onRemoveFromRecents(book) } label: {
                            Label("Remove from Recents", systemImage: "clock.badge.xmark")
                        }
                    }
                    Divider()
                    // Same library delete the cover grid offers — with the same confirmation.
                    // For a folder-backed comic this drops only the entry; the server file stays.
                    Button(role: .destructive) { bookToDelete = book } label: {
                        Label(book.isFolderBacked ? String(localized: "Delete Entry") : String(localized: "Delete"), systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .frame(width: 28, height: buttonLabelHeight)
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("More actions for this comic")
            }
            .controlSize(.large)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    /// What the "more below" button announces. It scrolls to one page holding both, so it says
    /// whichever is actually there.
    private func moreBelowLabel(bookmarks: Int) -> String {
        guard bookmarks > 0 else { return String(localized: "Show this comic's details below") }
        return String(localized: "\(bookmarks) bookmarks, show below")
    }

    private func toggleRead(_ book: ComicBook) {
        book.isRead.toggle()
        try? context.save()
    }

    private func toggleFavorite(_ book: ComicBook) {
        book.isFavorite.toggle()
        try? context.save()
    }

    private func resetOpenCount(_ book: ComicBook) {
        book.resetOpenCount()
        try? context.save()
    }
}

// MARK: - Detail page (one page below the deck)

/// The bookmarks + metadata page a scroll below the deck. Its own view, and it OWNS the debounce:
/// it watches the live centre and, once a swipe has held still for a beat, publishes `settledID`
/// and rebuilds. So flinging through the deck rebuilds neither the bookmark thumbnails nor the
/// metadata section for every card in passing — and the container above never sees the settle.
private struct CarouselDetailPage: View {
    let books: [ComicBook]
    let center: DeckCenter
    let onOpen: (ComicBook, Int?) -> Void
    /// Routed up to the container, which owns the picker sheet — see `PeekCarouselView`.
    @Binding var bookmarkForStory: Bookmark?

    @Environment(\.modelContext) private var context

    /// The bookmarked pages, sized to the width: two up on a phone, and as many as fit on an iPad
    /// (roughly four upright, six in landscape). `.adaptive` picks the count itself, so it tracks
    /// orientation with no size-class branch.
    private static let bookmarkColumns = [GridItem(.adaptive(minimum: 170),
                                                   spacing: LibraryGridMetrics.spacing)]

    var body: some View {
        Group {
            // Nothing at all for a comic with neither bookmarks nor metadata — which is what
            // keeps the deck a plain deck. Each input is read ONCE per settle: the bookmarks
            // fault a relationship, and `hasMetadata` can decode the whole story index.
            if let book = peekCentered(in: books, id: center.settledID) {
                let marks = bookmarks(of: book)
                let hasMetadata = book.hasMetadata
                if !marks.isEmpty || hasMetadata {
                    content(book, marks: marks, hasMetadata: hasMetadata)
                }
            }
        }
        // Show the detail immediately on open rather than after the first debounce.
        .onAppear { if center.settledID == nil { center.settledID = center.id } }
        // Fallback settle for centre changes the deck's scroll phase doesn't report (a filter
        // switch, a delete). A swipe is settled by the deck itself when it comes to rest — see
        // `onScrollingChange` — so while it moves this stands down. The cancellation check
        // matters: `try?` swallows the CancellationError a superseded sleep throws, and without
        // the guard every card flown past would settle at once, rebuilding this page per card.
        .task(id: center.id) {
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled, !center.isScrolling else { return }
            center.settle()
        }
    }

    /// Bookmarks first, then what the comic's ComicInfo.xml says. That order because the
    /// bookmarks are yours — pages you chose — while the metadata is reference: you scroll
    /// past your own marks to reach the facts, not the other way round.
    private func content(_ book: ComicBook, marks: [Bookmark], hasMetadata: Bool) -> some View {
        VStack(alignment: .leading, spacing: 32) {
            if !marks.isEmpty { bookmarkBlock(book, marks: marks) }
            if hasMetadata { ComicMetadataSection(book: book) }
        }
        .padding(.horizontal)
        .padding(.top, 24)
        .padding(.bottom, 40)
    }

    private func bookmarkBlock(_ book: ComicBook, marks: [Bookmark]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            // The panel is a screen up by the time this is on show, so the block has to say
            // whose bookmarks these are itself.
            VStack(alignment: .leading, spacing: 2) {
                Text("Bookmarks")
                    .font(.title3.weight(.semibold))
                Text(book.displayTitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            LazyVGrid(columns: Self.bookmarkColumns, spacing: LibraryGridMetrics.spacing) {
                ForEach(marks) { mark in
                    // Computing the reserve flag inline is fine here: `content(_:)` only rebuilds
                    // when the debounced `settledID` lands, not on every swipe frame.
                    BookmarkCard(bookmark: mark, showsTitle: false,
                                 maxPixel: LibraryGridMetrics.coverMaxPixel(columns: 2),
                                 reservesStoryLine: marks.contains { $0.hasStory }) {
                        onOpen(book, mark.pageIndex)
                    } onDelete: {
                        delete(mark)
                    } onAssignStory: {
                        bookmarkForStory = mark
                    }
                }
            }
        }
    }

    /// The relationship is a set, not a sequence — for a per-comic section, reading order is
    /// the only order that makes sense.
    private func bookmarks(of book: ComicBook) -> [Bookmark] {
        book.bookmarks.sorted { $0.pageIndex < $1.pageIndex }
    }

    private func delete(_ bookmark: Bookmark) {
        try? Storage.fm.removeItem(at: bookmark.thumbURL)
        context.delete(bookmark)
        try? context.save()
    }
}
