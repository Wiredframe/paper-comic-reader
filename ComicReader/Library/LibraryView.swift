//
//  LibraryView.swift
//  Comic Reader
//
//  The "Library" tab: every imported comic in one cover grid (or list), with
//  import, a gallery/list toggle, cover zoom and a random picker. The grid spans
//  the full width — no card wrapper — so the covers get as much room as possible.
//

import SwiftUI
import SwiftData

/// How the library grid is ordered. Persisted as a raw string in @AppStorage.
enum LibrarySort: String, CaseIterable {
    case dateAdded, title
    /// Times opened. One field, both readings: descending = most-opened ("popular"),
    /// ascending = least-opened ("gathering dust") — the existing order toggle covers both.
    case opened
    /// Series, then issue number — "Topolino 2" before "Topolino 10". The order a run of a
    /// series is actually collected in, which no file-name sort can reproduce. Only useful
    /// once comics carry metadata, so the menu hides it until some do.
    case series
}

/// Which layout the Library tab shows. Raw string in @AppStorage, like `LibrarySort`.
enum LibraryViewMode: String, CaseIterable, Identifiable {
    case gallery, list, discover

    var id: String { rawValue }
    static let storageKey = "library.viewMode"
    /// The default for anyone who hasn't chosen: the carousel simply shows the collection off
    /// better than a grid of thumbnails does. Falls back here for an unreadable raw value too.
    static let defaultMode = discover
    static func from(_ raw: String) -> LibraryViewMode { LibraryViewMode(rawValue: raw) ?? defaultMode }

    /// One-shot migration off the old `library.listMode` Bool, so someone sitting in List
    /// mode isn't silently reset to Gallery by the upgrade. Self-deleting; safe to call on
    /// every launch. (Gallery users are unaffected either way — the old key defaulted false.)
    static func migrateIfNeeded() {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: storageKey) == nil,
              let wasList = defaults.object(forKey: "library.listMode") as? Bool else { return }
        defaults.set((wasList ? list : gallery).rawValue, forKey: storageKey)
        defaults.removeObject(forKey: "library.listMode")
    }
}

struct LibraryView: View {
    @Environment(\.modelContext) private var context
    @Environment(FileOpenCoordinator.self) private var fileOpener
    /// Deleting a comic stops its download first, so the bytes can't land after the entry is gone.
    @Environment(DownloadManager.self) private var downloads
    /// Drives how many trailing toolbar buttons we ask for; see `toolbar`.
    ///
    /// On iPhone the tab bar sits at the bottom, so the navigation bar owns the whole top row.
    /// iPadOS 26 puts the tab bar in that SAME row: in portrait, four tabs plus the search field
    /// leave no room for two buttons, so SwiftUI folds them into a system "..." overflow and the
    /// menu ends up a level deeper than it should be (and Shuffle vanishes from the bar entirely).
    /// Asking for one item there instead of two keeps the menu a single tap.
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @Query private var books: [ComicBook]

    /// Cache backing the sorted/filtered list and the library-shape flags (see `derived`). A
    /// reference type so mutating it mid-render doesn't count as a `@State` change.
    @State private var derivedCache = LibraryDerived()

    @AppStorage("library.columns") private var columns = 2
    @AppStorage(LibraryViewMode.storageKey) private var viewModeRaw = LibraryViewMode.defaultMode.rawValue
    @AppStorage("library.sortField") private var sortField = LibrarySort.dateAdded.rawValue
    @AppStorage("library.sortAscending") private var sortAscending = false
    /// "Only Downloaded" — hides folder-backed comics whose bytes aren't local. Off by default.
    @AppStorage("library.onlyDownloaded") private var onlyDownloaded = false
    /// "Only Favorites" — narrows to the comics marked with a heart. Off by default. Composes with
    /// the filter above rather than replacing it, so "downloaded favourites" is expressible.
    @AppStorage("library.onlyFavorites") private var onlyFavorites = false
    /// "Group by Series" stacks the comics of a series in the gallery and the list. Off by default.
    @AppStorage("library.groupBySeries") private var groupBySeries = false
    /// The key of the series page that is open, if any (see `SeriesStack.key`).
    @State private var openSeries: [String] = []

    /// Live search query, bound to the `.searchable` field. Narrows every layout through
    /// `displayedBooks`, matching on title / story title / issue number (see `ComicBook.matches`).
    @State private var searchText = ""

    @State private var showImporter = false
    @State private var importError: String?
    @State private var importProgress: ImportProgress?
    /// A comic opened from outside the app is shown in the carousel, not the reader — this asks
    /// the carousel to centre it. One-shot; the carousel clears it once it's moved.
    @State private var focusBookID: UUID?
    /// Note shown when a comic opened from outside was already in the library (so nothing new
    /// was imported). Nil when there's nothing to say.
    @State private var alreadyImportedNote: String?
    /// The comic being read, and optionally the page to land on — the carousel's bookmark
    /// cards open straight to their page, everything else resumes where it left off.
    @State private var target: ReaderTarget?
    /// The comic whose details are showing, if any. Owned here rather than by the cell, so the
    /// grid presents one sheet instead of one per cover.
    @State private var detailBook: ComicBook?
    /// The comic a single-cover delete is confirming, if any. Owned here for the same reason as
    /// `detailBook` — one confirmation dialog per screen instead of one per cover cell.
    @State private var bookPendingDelete: ComicBook?
    /// Set by the detail sheet's "Read" and consumed once the sheet has fully dismissed —
    /// raising the reader before then would collide with the sheet still on screen.
    @State private var pendingReadFromDetail: ComicBook?
    @State private var didAutoOpen = false

    // Multi-select (standard iOS "Select" mode): tap toggles a cover instead of opening it,
    // and a batch of comics can be marked read/unread or deleted at once.
    @State private var selectionMode = false
    @State private var selection = Set<UUID>()
    @State private var confirmingBatchDelete = false
    /// Bumped by the shuffle button in Discover mode — the carousel glides to a random comic
    /// rather than opening one.
    @State private var randomTick = 0
    /// Shuffle "focus" for the grid / list: the comic to highlight, a tick to (re)trigger the
    /// scroll even when the same comic is drawn again, and the pending un-highlight.
    @State private var focusedComicID: UUID?
    @State private var focusScrollTick = 0
    @State private var focusClearTask: Task<Void, Never>?
    /// Ties the carousel's cover to the reader it opens, so the cover grows into the reader
    /// instead of the reader sliding up over it — and the reader gets the system's drag-down
    /// dismiss along with it.
    @Namespace private var readerZoom

    /// Live state of a running batch import, driving the progress overlay.
    struct ImportProgress: Equatable { var done: Int; var total: Int }

    private var viewMode: LibraryViewMode { .from(viewModeRaw) }

    /// Measured against what's on screen, not the whole library: with a search or filter on,
    /// "all" means the comics the reader can actually see.
    private var allSelected: Bool {
        !displayedBooks.isEmpty && displayedBooks.allSatisfy { selection.contains($0.id) }
    }

    private var navTitle: String {
        guard selectionMode else { return String(localized: "Library") }
        return selection.isEmpty ? String(localized: "Select Comics") : String(localized: "\(selection.count) Selected")
    }

    private var deleteConfirmTitle: String {
        let n = selection.count
        return String(localized: "Delete \(n) comics?")
    }

    /// Whether any comic carries a series — gates the Series sort, which would otherwise be a
    /// menu entry that does nothing until the library is tagged. Read from the memoized
    /// derivation so it isn't a fresh O(n) scan on every render.
    private var hasSeries: Bool { derived.hasSeries }

    /// Whether any comic comes from a library folder — gates the "Only Downloaded" filter, which
    /// otherwise would be a control that hides nothing (owned copies are always downloaded).
    private var hasFolderComics: Bool { derived.hasFolderComics }

    private var trimmedQuery: String { searchText.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The single ordered + filtered list every layout renders (grid, list and carousel alike),
    /// so all three follow the same sort menu, "Only Downloaded" filter and search. Read from the
    /// memoized derivation — the expensive locale sort only reruns when `sortSignature` changes,
    /// not on the frequent @Query republishes a reading session triggers.
    private var displayedBooks: [ComicBook] { derived.displayed }

    /// Books ordered by the current sort choice, then narrowed by the filter and the search
    /// query. Sorted in memory so the field/order can change live without a new @Query.
    /// "Downloaded" includes owned copies (their archive is always local); only not-yet-fetched
    /// folder comics drop out. Search matches title / story title / issue number (see
    /// `ComicBook.matches`). Called only from `derived`, behind the signature cache.
    private func computeDisplayedBooks() -> [ComicBook] {
        let ascending: [ComicBook]
        switch LibrarySort(rawValue: sortField) ?? .dateAdded {
        case .dateAdded:
            ascending = books.sorted { $0.dateAdded < $1.dateAdded }
        case .title:
            // By what the cards actually say — "Topolino 1900", not the file name behind it.
            // Tie-break on dateAdded so equal titles keep a stable order across re-queries
            // (sorted(by:) isn't stable), the same way .opened does below.
            ascending = books.sorted {
                let order = $0.displayTitle.localizedStandardCompare($1.displayTitle)
                return order == .orderedSame ? $0.dateAdded < $1.dateAdded
                                             : order == .orderedAscending
            }
        case .opened:
            // Tie-break on dateAdded: a fresh library is all-zero openCount and sorted(by:)
            // isn't guaranteed stable, so ties would otherwise churn between recomputations.
            ascending = books.sorted { ($0.openCount, $0.dateAdded) < ($1.openCount, $1.dateAdded) }
        case .series:
            // Same stability tie-break: sortsBefore is a strict weak ordering, but a tie
            // (same series + issue) would otherwise churn between recomputations.
            ascending = books.sorted {
                if $0.sortsBefore($1) { return true }
                if $1.sortsBefore($0) { return false }
                return $0.dateAdded < $1.dateAdded
            }
        }
        var result = sortAscending ? ascending : ascending.reversed()
        if onlyDownloaded { result = result.filter { $0.hasLocalArchive } }
        if onlyFavorites { result = result.filter { $0.isFavorite } }
        if !trimmedQuery.isEmpty { result = result.filter { $0.matches(searchQuery: trimmedQuery) } }
        return result
    }

    /// Whether the grid shows series stacks right now. A search always lists single comics: it is
    /// looking for one, and a stack would hide the hit.
    private var isGrouping: Bool { groupBySeries && viewMode != .discover && trimmedQuery.isEmpty }

    // MARK: Derived-list memoization
    //
    // `body` re-evaluates on every @Query republish — and every page-progress checkpoint,
    // mark-read and metadata save republishes it, including while a comic is open and the
    // Library sits behind the reader. Recomputing the locale sort (O(n log n) with per-compare
    // `localizedStandardCompare` + `displayTitle` building) over the whole library each time is
    // wasted work that scales with its size. So the sorted/filtered list and the two shape flags
    // are cached and only rebuilt when a cheap signature of their real inputs changes.

    /// A hash of everything that can change the ordered/filtered output. Deliberately EXCLUDES the
    /// fields a reading session churns — `lastReadPage`, `isRead`, `dateOpened` — so a page-turn
    /// save doesn't invalidate the cache; and includes `openCount` (drives the .opened sort) and
    /// the collation inputs (`series` / `issueNumber` / `title`). O(n) scalar hashing, far cheaper
    /// than the sort it gates.
    private var sortSignature: Int {
        var hasher = Hasher()
        hasher.combine(sortField)
        hasher.combine(sortAscending)
        hasher.combine(onlyDownloaded)
        hasher.combine(onlyFavorites)
        hasher.combine(trimmedQuery)
        let grouping = isGrouping
        hasher.combine(grouping)
        hasher.combine(books.count)
        let searching = !trimmedQuery.isEmpty
        for book in books {
            hasher.combine(book.id)             // add / delete / reorder of the set
            hasher.combine(book.openCount)      // .opened sort
            hasher.combine(book.dateAdded)      // .dateAdded sort + every tie-break
            hasher.combine(book.series)         // .title / .series collation
            hasher.combine(book.issueNumber)    // .title / .series collation
            hasher.combine(book.title)          // collation fallback + search
            hasher.combine(book.hasLocalArchive) // "Only Downloaded" filter
            hasher.combine(book.isFavorite)      // "Only Favorites" filter. Here — unlike `isRead`,
                                                // which is deliberately left out above — because
                                                // this one FILTERS: the cached list itself changes
                                                // when it flips, not just a badge inside a cell.
            if grouping { hasher.combine(book.sourceRelativePath) }   // the subfolder can name the series
            if searching {                      // matches() also reads these
                hasher.combine(book.issueTitle)
                hasher.combine(book.characters)
                hasher.combine(book.stories.count)
            }
        }
        return hasher.finalize()
    }

    /// Resolves — and caches — the sorted list and the shape flags for the current inputs.
    /// Recomputes only when `sortSignature` changes. Mutating the cache (a plain, non-observable
    /// reference held in `@State`) during a render doesn't reassign the `@State` value, so it
    /// neither trips "state modified during update" nor loops; and it's synchronous, so there's
    /// no empty-grid frame that a `.task`/`.onChange` refresh would introduce.
    private var derived: LibraryDerived {
        let signature = sortSignature
        let cache = derivedCache
        if cache.signature != signature {
            cache.signature = signature
            cache.displayed = computeDisplayedBooks()
            (cache.items, cache.stacks) = isGrouping ? SeriesGrouping.group(cache.displayed)
                                                     : (cache.displayed.map(LibraryItem.comic), [:])
            cache.hasSeries = books.contains { $0.series?.nonEmpty != nil }
            cache.hasFolderComics = books.contains { $0.isFolderBacked }
        }
        return cache
    }

    var body: some View {
        NavigationStack(path: $openSeries) {
            Group {
                if books.isEmpty {
                    ScrollView { emptyState.padding(.top, 80) }
                } else if displayedBooks.isEmpty {
                    // Nothing to show once narrowed — a blank grid or a zero-item carousel (which
                    // the deck can't render) would be wrong. A search that found nothing says so;
                    // otherwise it's the "Only Downloaded" filter hiding everything.
                    ScrollView {
                        if !trimmedQuery.isEmpty {
                            ContentUnavailableView.search(text: trimmedQuery).padding(.top, 80)
                        } else {
                            filteredEmptyState.padding(.top, 80)
                        }
                    }
                } else if viewMode == .discover {
                    // No ScrollView here: the carousel brings its own, sized to the container,
                    // because it needs the real available height to size its card. It gets
                    // `displayedBooks`, so Discover follows the same sort + filter as the grid.
                    PeekCarouselView(books: displayedBooks, randomTrigger: randomTick,
                                     transitionNamespace: readerZoom, focusID: $focusBookID) { book, page in
                        target = ReaderTarget(book: book, page: page)
                    }
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LibraryGrid(items: derived.items, columns: columns, listMode: viewMode == .list,
                                        selectionMode: selectionMode, selectedIDs: selection,
                                        focusedID: focusedComicID,
                                        onToggleSelect: toggleSelection,
                                        onOpenSeries: { openSeries = [$0.key] },
                                        onShowDetail: { detailBook = $0 },
                                        onDelete: { bookPendingDelete = $0 }) { target = ReaderTarget(book: $0) }
                                .padding(.horizontal, LibraryGridMetrics.spacing)
                                .padding(.top, 8)
                        }
                        // Scroll the shuffled comic into view. Driven by a tick, not the id, so
                        // re-picking the same comic still re-centres it.
                        .onChange(of: focusScrollTick) { _, _ in
                            guard let id = focusedComicID else { return }
                            withAnimation(.easeInOut(duration: 0.45)) { proxy.scrollTo(id, anchor: .center) }
                        }
                    }
                }
            }
            .navigationTitle(navTitle)
            .navigationBarTitleDisplayMode(.inline)
            // Search belongs to the browse layouts, not Discover — the carousel is for
            // serendipity, and a lookup field there reads as the wrong tool. Dropped in that mode
            // (searchText is cleared on the way in, below, so no stale query keeps filtering).
            .comicSearchable(active: viewMode != .discover, text: $searchText)
            .toolbar { toolbar }
            .navigationDestination(for: String.self, destination: seriesPage)
            .confirmationDialog(deleteConfirmTitle,
                                isPresented: $confirmingBatchDelete, titleVisibility: .visible) {
                Button("Delete", role: .destructive) { deleteSelected() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This removes the selected comics and their bookmarks from your library.")
            }
        }
        // Single-cover delete, hoisted out of the cell (see CoverCell.onDelete) so there's
        // one dialog per screen, and out of the navigation root so a series page can raise
        // it too. Same wording the cover cell used to carry itself.
        .confirmationDialog("Delete “\(bookPendingDelete?.displayTitle ?? "")”?",
                            isPresented: Binding(get: { bookPendingDelete != nil },
                                                 set: { if !$0 { bookPendingDelete = nil } }),
                            titleVisibility: .visible, presenting: bookPendingDelete) { book in
            Button("Delete", role: .destructive) {
                downloads.cancel(book.id)
                Importer.delete(book, from: context)
            }
            Button("Cancel", role: .cancel) {}
        } message: { book in
            Text(book.isFolderBacked
                 ? "This removes the entry and its bookmarks from your library. The file in your comic folder is left untouched."
                 : "This removes the comic and its bookmarks from your library.")
        }
        .fileImporter(isPresented: $showImporter,
                      allowedContentTypes: ComicUTType.all,
                      allowsMultipleSelection: true, onCompletion: handleImport)
        .alert("Import failed", isPresented: Binding(get: { importError != nil },
                                                     set: { if !$0 { importError = nil } })) {
            Button("OK") { importError = nil }
        } message: { Text(importError ?? "") }
        .alert("Already imported", isPresented: Binding(get: { alreadyImportedNote != nil },
                                                        set: { if !$0 { alreadyImportedNote = nil } })) {
            Button("OK") { alreadyImportedNote = nil }
        } message: { Text(alreadyImportedNote ?? "") }
        .fullScreenCover(item: $target) { target in
            ReaderView(book: target.book, initialPage: target.page)
                // Resolves against the carousel's cover. In the grid and list there's no source
                // with this id, and the presentation falls back to the standard slide-up.
                .navigationTransition(.zoom(sourceID: target.book.id, in: readerZoom))
        }
        .sheet(item: $detailBook, onDismiss: {
            // Open the reader only now the sheet is gone — presenting a full-screen cover while
            // it was still dismissing raced the two presentations. See `ComicDetailView.onRead`.
            if let book = pendingReadFromDetail {
                pendingReadFromDetail = nil
                target = ReaderTarget(book: book)
            }
        }) { book in
            ComicDetailView(book: book) { pendingReadFromDetail = book }
        }
        .overlay {
            if let progress = importProgress {
                ImportProgressOverlay(done: progress.done, total: progress.total)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: importProgress)
        // Read ComicInfo.xml for comics imported before metadata existed. Here rather than in
        // the app shell because this is the default tab and the one whose cards, sort menu and
        // detail sheet the metadata feeds — a @Query in RootTabView would republish the whole
        // shell on every progress save just to run this once.
        .task { await Importer.backfillMetadata(for: books, into: context) }
        // Present a comic opened from outside the app (Files / "Open With"). onAppear
        // covers arriving here via a tab switch; onChange covers already being here.
        .onAppear(perform: consumePendingOpen)
        .onChange(of: fileOpener.token) { _, _ in consumePendingOpen() }
        // Selecting is meaningless over a carousel — don't strand the user in "3 Selected". And
        // Discover has no search field, so clear the query too, or it would keep narrowing the
        // deck invisibly with no way to see or cancel it.
        .onChange(of: viewModeRaw) { _, raw in
            if LibraryViewMode.from(raw) == .discover { exitSelection(); searchText = "" }
        }
        // The last comic of an open series was deleted, or a filter dropped it: nothing left to show.
        .onChange(of: openSeries.last.map { derived.stacks[$0] == nil }) { _, isGone in
            if isGone == true { openSeries = [] }
        }
        // A selection only ever covers comics on screen. When a search or filter hides some, they
        // drop out of it, so the count in the title and the delete dialog never includes a comic
        // the reader can't see.
        .onChange(of: displayedBooks.map(\.id)) { _, ids in
            guard selectionMode else { return }
            selection.formIntersection(Set(ids))
        }
        #if DEBUG
        // Screenshot mode: once the seeded comic lands, present what was asked for. onChange
        // covers the seed arriving after this view; onAppear covers it already being there.
        .onChange(of: books.count) { _, _ in autoPresentIfRequested() }
        .onAppear(perform: autoPresentIfRequested)
        #endif
    }

    #if DEBUG
    /// Opens the first comic in the reader (SCREENSHOT_OPEN_PAGE) or its detail sheet
    /// (SCREENSHOT_DETAIL). One-shot, so a later library change can't reopen it.
    private func autoPresentIfRequested() {
        guard !didAutoOpen else { return }
        // Target a named comic (SCREENSHOT_COMIC) when asked — e.g. the anthology whose detail
        // shows a story index — else fall back to the first comic.
        let chosen = ScreenshotSupport.targetComic
            .flatMap { query in books.first { $0.matches(searchQuery: query) } } ?? books.first
        guard let chosen else { return }
        if ScreenshotSupport.shouldOpenReader {
            didAutoOpen = true
            target = ReaderTarget(book: chosen)
        } else if ScreenshotSupport.shouldOpenDetail {
            didAutoOpen = true
            detailBook = chosen
        }
    }
    #endif

    /// One series on its own page, in issue order and in the layout the library is in.
    @ViewBuilder private func seriesPage(_ key: String) -> some View {
        let stack = derived.stacks[key]
        ScrollView {
            LibraryGrid(items: (stack?.books ?? []).map(LibraryItem.comic),
                        columns: columns, listMode: viewMode == .list,
                        onShowDetail: { detailBook = $0 },
                        onDelete: { bookPendingDelete = $0 }) { target = ReaderTarget(book: $0) }
                .padding(.horizontal, LibraryGridMetrics.spacing)
                .padding(.top, 8)
        }
        .navigationTitle(stack?.name ?? "")
        .navigationBarTitleDisplayMode(.inline)
    }

    /// Shuffling means "show me something else", never "open something": the carousel glides to a
    /// random comic, and the grid / list scrolls one into view and highlights it (see focusRandom)
    /// instead of yanking the reader open.
    private func shuffle() {
        if viewMode == .discover { randomTick += 1 }
        else if let book = displayedBooks.randomElement() { focusRandom(book) }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        if selectionMode {
            ToolbarItem(placement: .topBarLeading) {
                Button("Done") { exitSelection() }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button(allSelected ? String(localized: "Deselect All") : String(localized: "Select All")) {
                    if allSelected { selection.removeAll() }
                    else { selection = Set(displayedBooks.map(\.id)) }
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button { markSelected(read: true) } label: { Label("Mark as Read", systemImage: "checkmark.circle") }
                    Button { markSelected(read: false) } label: { Label("Mark as Unread", systemImage: "circle") }
                    Divider()
                    Button(role: .destructive) { confirmingBatchDelete = true } label: { Label("Delete", systemImage: "trash") }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("Actions for selected comics")
                .disabled(selection.isEmpty)
            }
        } else {
            // Its own button only where the top row has the width for it (iPhone). On iPad it
            // rides in the menu below instead, so the bar keeps a single trailing item.
            if horizontalSizeClass == .compact {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { shuffle() } label: {
                        Image(systemName: "shuffle")
                    }
                    .accessibilityLabel("Show a random comic")
                    .disabled(displayedBooks.isEmpty)
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    if horizontalSizeClass != .compact {
                        Button { shuffle() } label: { Label("Show a Random Comic", systemImage: "shuffle") }
                            .disabled(displayedBooks.isEmpty)
                        Divider()
                    }
                    Button { showImporter = true } label: { Label("Import", systemImage: "square.and.arrow.down") }
                        .disabled(importProgress != nil)
                    Button { enterSelection() } label: { Label("Select", systemImage: "checkmark.circle") }
                        // A carousel shows one comic at a time — batch selection has nothing to act on.
                        .disabled(books.isEmpty || viewMode == .discover)
                    Divider()
                    Menu {
                        Picker("Sort By", selection: $sortField) {
                            Label("Date Added", systemImage: "calendar").tag(LibrarySort.dateAdded.rawValue)
                            Label("Title", systemImage: "textformat").tag(LibrarySort.title.rawValue)
                            if hasSeries {
                                Label("Series", systemImage: "books.vertical").tag(LibrarySort.series.rawValue)
                            }
                            Label("Times Opened", systemImage: "flame").tag(LibrarySort.opened.rawValue)
                        }
                        Divider()
                        Picker("Order", selection: $sortAscending) {
                            Label("Ascending", systemImage: "arrow.up").tag(true)
                            Label("Descending", systemImage: "arrow.down").tag(false)
                        }
                    } label: {
                        Label("Sort", systemImage: "arrow.up.arrow.down")
                    }
                    // Only meaningful once some comics live in a library folder; hidden otherwise
                    // so it can't be a toggle that does nothing.
                    if hasFolderComics {
                        Toggle(isOn: $onlyDownloaded) {
                            Label("Only Downloaded", systemImage: "arrow.down.circle")
                        }
                    }
                    // Deliberately NOT gated the way "Only Downloaded" is. That one is hidden
                    // without a library folder because it could then hide nothing at all; this one
                    // is meaningful in every library, and it's also where the feature is
                    // discovered. Gating it on "any favourite exists" would also mean
                    // un-favouriting your last comic removes the toggle while it's still
                    // filtering — the empty state below is the better way out.
                    Toggle(isOn: $onlyFavorites) {
                        Label("Only Favorites", systemImage: "heart")
                    }
                    // A carousel shows single comics, so there is nothing to stack there.
                    if viewMode != .discover {
                        Toggle(isOn: $groupBySeries) {
                            Label("Group by Series", systemImage: "square.stack")
                        }
                    }
                    Divider()
                    Picker("View", selection: $viewModeRaw) {
                        Label("Gallery", systemImage: "square.grid.2x2").tag(LibraryViewMode.gallery.rawValue)
                        Label("List", systemImage: "list.bullet").tag(LibraryViewMode.list.rawValue)
                        Label("Discover", systemImage: "sparkles").tag(LibraryViewMode.discover.rawValue)
                    }
                    // Column zoom only means something in the gallery grid.
                    if viewMode == .gallery {
                        Divider()
                        Button { columns = max(1, columns - 1) } label: { Label("Zoom In", systemImage: "plus.magnifyingglass") }
                        Button { columns = min(4, columns + 1) } label: { Label("Zoom Out", systemImage: "minus.magnifyingglass") }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                }
                .accessibilityLabel("Import and view options")
            }
        }
    }

    /// Same system empty-state treatment as Recents / Bookmarks. Shown for every view mode.
    private var emptyState: some View {
        ContentUnavailableView {
            Label("No comics yet", systemImage: "books.vertical")
        } description: {
            Text("Import a CBZ to get started.")
        } actions: {
            Button { showImporter = true } label: {
                Label("Import", systemImage: "square.and.arrow.down")
            }
            .buttonStyle(.borderedProminent)
            .disabled(importProgress != nil)
        }
    }

    /// Shown when a filter is on but nothing survives it — with the one-tap way back out, so no
    /// filter can strand the user on a blank screen. Both filters can be on at once, so this names
    /// whichever is actually hiding things and clears every one that's set: clearing only one could
    /// still leave nothing on screen, which is the same dead end again.
    private var filteredEmptyState: some View {
        ContentUnavailableView {
            Label(filteredEmptyTitle, systemImage: onlyFavorites ? "heart" : "arrow.down.circle")
        } description: {
            Text(filteredEmptyMessage)
        } actions: {
            Button {
                onlyDownloaded = false
                onlyFavorites = false
            } label: {
                Label("Show All", systemImage: "line.3.horizontal.decrease.circle")
            }
            .buttonStyle(.borderedProminent)
        }
    }

    private var filteredEmptyTitle: String {
        switch (onlyFavorites, onlyDownloaded) {
        case (true, true):  return String(localized: "No downloaded favorites")
        case (true, false): return String(localized: "No favorites yet")
        default:            return String(localized: "No downloaded comics")
        }
    }

    /// The favourites wording says "from a comic's menu" rather than "long press a cover": this
    /// empty state also renders in Discover, where there is no cover to long-press.
    private var filteredEmptyMessage: String {
        switch (onlyFavorites, onlyDownloaded) {
        case (true, true):
            return String(localized: "Only favorites downloaded to this device are shown. Turn the filters off to see everything in your library.")
        case (true, false):
            return String(localized: "No comic is marked as a favorite yet. Add one from a comic's menu, or turn the filter off to see everything in your library.")
        default:
            return String(localized: "Only comics downloaded to this device are shown. Turn the filter off to see everything in your library.")
        }
    }

    // MARK: Selection

    private func enterSelection() {
        selection.removeAll()
        selectionMode = true
    }

    private func exitSelection() {
        selectionMode = false
        selection.removeAll()
    }

    /// One comic, or all of a series stack: a stack that is only partly selected fills up first.
    private func toggleSelection(_ books: [ComicBook]) {
        let ids = Set(books.map(\.id))
        if ids.isSubset(of: selection) { selection.subtract(ids) } else { selection.formUnion(ids) }
    }

    /// Shuffle in the grid / list: highlight a comic and ask the scroll view to centre it, then
    /// clear the highlight after a moment. Never opens the reader (see the shuffle button).
    private func focusRandom(_ book: ComicBook) {
        // Inside a stack it is the stack that lights up; it goes by its first comic's id.
        let slot = derived.items.first { $0.books.contains { $0.id == book.id } }?.id ?? book.id
        focusClearTask?.cancel()
        withAnimation(.easeInOut(duration: 0.3)) { focusedComicID = slot }
        focusScrollTick += 1
        focusClearTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.6))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.4)) { focusedComicID = nil }
        }
    }

    private func markSelected(read: Bool) {
        for book in displayedBooks where selection.contains(book.id) { book.isRead = read }
        try? context.save()
    }

    private func deleteSelected() {
        for book in displayedBooks where selection.contains(book.id) {
            downloads.cancel(book.id)
            Importer.delete(book, from: context)
        }
        exitSelection()
    }

    /// Picks up a comic handed over by the app after being opened from outside, and
    /// imports it on the same non-blocking path as the picker — importing it in
    /// `onOpenURL` instead froze the app until the watchdog killed it.
    ///
    /// One import at a time: a comic opened while a batch is still running stays with the
    /// coordinator until that batch is done (see the end of `runImport`). Two at once would each
    /// check for duplicates against a library missing the other's comics, and the first to finish
    /// would take the progress overlay down from under the second.
    private func consumePendingOpen() {
        guard importProgress == nil else { return }
        let urls = fileOpener.consumeURLs()
        guard !urls.isEmpty else { return }
        openSeries = []   // the comic shows up in the library itself
        runImport(urls, from: .external)
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            importError = error.localizedDescription
        case .success(let urls):
            runImport(urls, from: .picker)
        }
    }

    /// Where an import came from. The two differ in how they finish: comics opened from
    /// outside are shown in the carousel — the first focused, not opened in the reader — and a
    /// duplicate says so if it was already in the library; the picker just counts failures.
    private enum ImportSource { case picker, external }

    /// Imports `urls` without blocking the UI: the slow half (`Importer.prepare` — copy,
    /// decode, cover) runs off the main thread per file, the insert hops back to the main
    /// context, and a progress overlay tracks "X of N". Comics appear in the grid as each
    /// one lands.
    ///
    /// A comic already in the library isn't imported again: the picker silently skips it
    /// (so re-picking a folder only brings in what's new), and an outside "open" of one that
    /// already exists just opens the copy that's there. Matching is by archive content, so a
    /// renamed duplicate is still caught.
    private func runImport(_ urls: [URL], from source: ImportSource) {
        guard !urls.isEmpty else { return }
        importProgress = ImportProgress(done: 0, total: urls.count)
        Task { @MainActor in
            var failures = 0
            var firstBook: ComicBook?
            var firstWasDuplicate = false
            // Counted separately from plain duplicates: nothing was skipped in these, an entry the
            // library already had just gained its download, and saying "already imported" alone
            // would hide the one thing that actually changed.
            var adopted = 0
            var firstWasAdopted = false
            // What's already imported, by archive content. Snapshotted off the SwiftData
            // models (which can't leave the main actor) and grown as each file lands, so a
            // file that duplicates one earlier in the same batch is skipped too.
            var existing = books.map(Importer.ExistingArchive.init(book:))
            for url in urls {
                do {
                    let snapshot = existing
                    if let dupID = await Task.detached(priority: .userInitiated, operation: {
                        Importer.duplicate(of: url, among: snapshot)
                    }).value {
                        // Already here — don't add a second copy. An outside open still wants to
                        // show it, so remember which existing book, and that it wasn't new.
                        if firstBook == nil {
                            firstBook = books.first { $0.id == dupID }
                            firstWasDuplicate = true
                        }
                    } else {
                        // A file from the library folder whose entry was deleted: importing it by
                        // hand brings that entry back rather than adding an unrelated copy.
                        let returning = LibrarySource.excludedPaths.isEmpty ? nil
                            : await Task.detached(priority: .userInitiated) {
                                Importer.removedFolderPath(of: url)
                            }.value
                        let prepared = try await Task.detached(priority: .userInitiated) {
                            try Importer.prepare(from: url)
                        }.value
                        // Now that the archive has been opened, the page count makes one more kind
                        // of duplicate visible: a folder-backed entry the scan listed but never
                        // downloaded, which has no local bytes for the checks above to compare.
                        // Its archive is exactly what was just prepared, so it becomes the download
                        // rather than a second entry.
                        if let entryID = Importer.undownloadedFolderEntry(matching: prepared, among: snapshot),
                           let entry = books.first(where: { $0.id == entryID }) {
                            Importer.adoptAsDownload(prepared, into: entry, from: context)
                            existing = books.map(Importer.ExistingArchive.init(book:))
                            adopted += 1
                            if firstBook == nil {
                                firstBook = entry
                                firstWasDuplicate = true
                                firstWasAdopted = true
                            }
                        } else {
                            let book = returning.map {
                                Importer.commitReturning(prepared, relativePath: $0, into: context)
                            } ?? Importer.commit(prepared, into: context)
                            existing.append(Importer.ExistingArchive(book: book))
                            if firstBook == nil { firstBook = book }
                        }
                    }
                } catch {
                    failures += 1
                }
                Importer.discardInboxCopy(at: url)
                importProgress?.done += 1
            }
            importProgress = nil
            defer { consumePendingOpen() }

            switch source {
            case .external:
                if let book = firstBook {
                    // Show it where the library shows comics — centre it in the carousel — rather
                    // than opening the reader. Focus only takes in Discover mode, where the
                    // carousel is on screen; in the grid the comic is simply present.
                    if viewMode == .discover { focusBookID = book.id }
                    if firstWasAdopted {
                        alreadyImportedNote = String(localized: "“\(book.displayTitle)” was already in your library from your comic folder. It's now downloaded.")
                    } else if firstWasDuplicate {
                        alreadyImportedNote = String(localized: "“\(book.displayTitle)” is already in your library.")
                    }
                } else {
                    let name = urls[0].deletingPathExtension().lastPathComponent
                    importError = String(localized: "Couldn't open “\(name)”. It may not be a valid CBZ.")
                }
            case .picker:
                if failures > 0 {
                    importError = String(localized: "Couldn't import \(failures) files.")
                } else if adopted > 0 {
                    // Worth saying out loud: the picker otherwise skips duplicates in silence, and
                    // a reader who just imported five comics and sees no new covers would assume
                    // it failed rather than that the entries were already there.
                    alreadyImportedNote = String(localized: "\(adopted) of those comics were already in your library from your comic folder. They're now downloaded.")
                }
            }
        }
    }
}

/// Blocking progress card shown while a batch import runs. The dimmed backdrop makes it
/// clear the app is working (the old synchronous import just froze) while the main thread
/// stays free, so the covers animate in behind it as each import completes.
private struct ImportProgressOverlay: View {
    let done: Int
    let total: Int

    var body: some View {
        ZStack {
            Color.black.opacity(0.4).ignoresSafeArea()
            VStack(spacing: 14) {
                ProgressView(value: Double(done), total: Double(max(total, 1)))
                    .progressViewStyle(.linear)
                    .frame(width: 200)
                    .tint(.accentColor)
                Text("Importing \(min(done + 1, total)) of \(total)…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .padding(28)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
    }
}

/// Memoized products of the library `@Query` — the sorted/filtered list and the two shape flags.
/// A plain (non-`@Observable`) class so `LibraryView` can hold it in `@State` and refresh it
/// during a render without that counting as a state change. See `LibraryView.derived`.
private final class LibraryDerived {
    var signature: Int?
    var displayed: [ComicBook] = []
    /// `displayed` as the grid shows it: one item per comic, or stacks when grouped by series.
    var items: [LibraryItem] = []
    var stacks: [String: SeriesStack] = [:]
    var hasSeries = false
    var hasFolderComics = false
}
