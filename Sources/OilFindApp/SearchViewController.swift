import AppKit
import Quartz
import Darwin
import OilFindCore

private final class SupplementarySearchBox { var hits: [SupplementaryHit] = [] }
private final class AdditionalSearchBox { var items: [AdditionalSearchItem] = []; var failed = false; var elapsedMs: Double = 0 }

private final class SearchGeneration {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int { lock.lock(); defer { lock.unlock() }; value += 1; return value }
    func current(_ token: Int) -> Bool { lock.lock(); defer { lock.unlock() }; return value == token }
}

final class SearchViewController: NSViewController, NSWindowDelegate, NSMenuDelegate {
    let searchField = SearchField(frame: .zero)
    let filters = FilterBar(frame: .zero)
    let results = ResultsView(frame: .zero)
    let footer = FooterBar(frame: .zero)
    let quickLook = QuickLook()
    private let topLine = SeparatorView(), bottomLine = SeparatorView()
    private let empty = StateView(.empty), indexing = StateView(.indexing)
    let syntax = SyntaxReference(frame: .zero)
    private(set) var syntaxVisible = false
    private var diagnostics: [QueryDiagnostic] = []
    private var snapshotNoAccess = false
    private let snapshot: Bool
    private let preferences: UserDefaults
    private let recentQueries: RecentQueries
    private let queue = DispatchQueue(label: "com.oiloil.find.search", qos: .userInteractive)
    private let generation = SearchGeneration(), cache = SearchCache()
    private var timer: Timer?
    private var stateView: NSView?
    private var languageObserver: NSObjectProtocol?
    private var menuTracking = false, dragging = false
    private var trashing: Set<URL> = []
    private var selectionAnchor: (sourceID: String, store: IndexStore, id: UInt32, path: String)?
    var pasteboard: NSPasteboard = .general
    var openURL: (URL) -> Bool = { NSWorkspace.shared.open($0) }
    var recycleItems: ([URL], @escaping ([URL: URL], Error?) -> Void) -> Void = { urls, completion in
        NSWorkspace.shared.recycle(urls, completionHandler: completion)
    }
    var presentTrashConfirmation: (NSAlert, NSWindow, @escaping (NSApplication.ModalResponse) -> Void) -> Void = {
        $0.beginSheetModal(for: $1, completionHandler: $2)
    }
    private var additionalSearchFailed = false
    private var additionalPending = false
    private var pendingNewSearch: Bool?
    private(set) var browsingResults = false
    var previewWithSpace: Bool { preferences.object(forKey: "previewWithSpace") as? Bool ?? true }
    private func setBrowsing(_ browsing: Bool) {
        if browsing,
           let editor = searchField.input.currentEditor(),
           editor.selectedRange.length > 0 {
            editor.selectedRange = NSRange(location: (editor.string as NSString).length, length: 0)
        }
        browsingResults = browsing
        footer.spacePreview = browsing && previewWithSpace
    }
    var manager: IndexManager?
    var supplementaryProvider: SupplementarySearchProvider?
    var additionalSearchProvider: AdditionalSearchProvider? {
        didSet {
            oldValue?.onChange = nil; oldValue?.onStatusChange = nil; oldValue?.visibilityChanged(false)
            additionalSearchProvider?.onChange = { [weak self] in self?.additionalChanged() }
            additionalSearchProvider?.onStatusChange = { [weak self] in self?.additionalStatusChanged() }
            if isViewLoaded { additionalChanged() }
        }
    }
    private func refreshAdditionalFilter() {
        guard isViewLoaded else { return }
        filters.additionalTitle = additionalSearchProvider?.isEnabled == true ? additionalSearchProvider?.title : nil
        searchField.placeholder = filters.additionalSelected ? additionalSearchProvider?.placeholder : nil
    }
    private func additionalStatusChanged() {
        guard isViewLoaded else { return }
        if additionalSearchFailed, view.window?.isVisible == true, filters.additionalSelected || filters.options.kind == nil {
            startSearch(preserveSelection: true)
            return
        }
        guard filters.additionalSelected, let result = results.result else { return }
        updateFooter(result)
    }
    private func additionalChanged() {
        let wasAdditionalSelected = filters.additionalSelected
        refreshAdditionalFilter()
        let pruned: SearchPresentation?
        if let provider = additionalSearchProvider, let result = results.result,
           let filtered = result.removingUnavailableAdditionalItems(using: provider, options: filters.options) {
            pruned = filtered
        } else { pruned = nil }
        if !wasAdditionalSelected && !filters.additionalSelected && filters.options.kind != nil && pruned == nil {
            if additionalSearchProvider?.isEnabled != true { additionalPending = false; refreshProgress() }
            return
        }
        _ = generation.next(); results.cancelPendingRefresh(); results.cancelPress()
        additionalPending = false
        if let pruned {
            results.refresh(pruned, applyingAvailabilityImmediately: true)
            resultDidChange(pruned)
        }
        if view.window?.isVisible == true { startSearch(preserveSelection: true) }
        else { refreshProgress() }
    }
    func panelDidHide() { recordCurrentQuery(); additionalSearchProvider?.visibilityChanged(false) }
    private let additionalQueue = DispatchQueue(label: "com.oiloil.find.additional", qos: .userInitiated)
    private let supplementQueue = DispatchQueue(label: "com.oiloil.find.supplement", qos: .userInteractive)
    var additionalSources: (() -> [SearchSource])?
    private var sourceCaches: [String: SearchCache] = [:]
    private var sourceCacheStores: [String: ObjectIdentifier] = [:]
    private var searchSources: [SearchSource] {
        let primary = manager?.store.map { SearchSource(id: "startup", displayName: "", isOnline: true, store: $0) }
        return primary.map { [$0] + (additionalSources?() ?? []) } ?? (additionalSources?() ?? [])
    }
    func sourcesChanged() {
        refreshAdditionalFilter()
        refreshProgress()
        supplementaryProvider?.sourcesDidChange(searchSources)
        _ = generation.next(); results.cancelPendingRefresh(); results.cancelPress()
        if supplementaryProvider?.isEnabled != true, let result = results.result, result.hasSupplements {
            let base = result.withoutSupplements()
            let row = results.selectedItem.flatMap { base.index(sourceID: $0.source.id, store: $0.source.store, id: $0.id, path: $0.path) } ?? 0
            present(base, selection: row, resetScroll: false)
        }
        // Invalidate displayed actions immediately, including while the panel is hidden.
        if results.selectedItem?.source.isOnline != true { quickLook.close() }
        if let presented = results.result, let multi = presented.multiple {
            let current = Set(searchSources.map(\.id))
            if multi.sources.contains(where: { !current.contains($0.id) }) && current.isEmpty {
                results.clear(preservingViewport: true); setState(.empty)
                footer.text = L10n.text("footer.results", Presentation.countText(0), Presentation.elapsedText(0))
            }
        }
        results.localize()
        startSearch(preserveSelection: true)
    }
    var hidePanel: (() -> Void)?
    var onSettings: (() -> Void)?
    init(snapshot: Bool, preferences: UserDefaults = .standard) {
        self.snapshot = snapshot
        self.preferences = preferences
        self.recentQueries = RecentQueries(defaults: preferences)
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func loadView() { view = PanelSurface(snapshot: snapshot) }
    override func viewDidLoad() {
        super.viewDidLoad()
        [searchField, topLine, filters, results, empty, indexing, bottomLine, footer, syntax].forEach(view.addSubview)
        syntax.isHidden = true
        syntax.onExample = { [weak self] example in
            guard let self else { return }; self.setBrowsing(false); self.searchField.text = example; self.toggleSyntax(false); self.searchField.focus(); self.startSearch()
        }
        searchField.editor.onMouseDown = { [weak self] in self?.setBrowsing(false) }
        searchField.onSelectionChange = { [weak self] in self?.refreshDiagnostics() }
        searchField.onChange = { [weak self] in self?.setBrowsing(false); self?.startSearch() }
        searchField.onClear = { [weak self] in self?.recordCurrentQuery() }
        searchField.onKey = { [weak self] event in self?.handleKey(event) ?? false }
        searchField.onRecent = { [weak self] in self?.showRecentQueries() }
        searchField.hasRecentQueries = !snapshot && !recentQueries.entries.isEmpty
        filters.onChange = { [weak self] in self?.refreshAdditionalFilter(); self?.searchField.focus(); self?.startSearch() }
        filters.onSortChange = { [weak self] in
            guard let self, !self.snapshot else { return }
            UserDefaults.standard.set(FilterBar.sortName(self.filters.options.sort), forKey: "sortKey")
            UserDefaults.standard.set(self.filters.options.ascending, forKey: "sortAscending")
        }
        filters.onMenuTracking = { [weak self] tracking in
            self?.menuTracking = tracking
            if !tracking { self?.hideIfInactive() }
        }
        if !snapshot { results.currentSource = { [weak self] id in self?.searchSources.first { $0.id == id } } }
        results.onPointerSelection = { [weak self] in self?.setBrowsing(true) }
        results.onOpen = { [weak self] in self?.openSelected() }
        results.onSelection = { [weak self] in
            guard let self else { return }
            self.quickLook.refresh()
            self.footer.fileActions = !self.results.selectedItems.isEmpty || self.results.selectedAdditional == nil
            if let item = self.results.selectedItem {
                self.selectionAnchor = (item.source.id, item.source.store, item.id, item.path)
            }
            if let result = self.results.result, self.diagnostics.isEmpty, !self.additionalSearchFailed {
                self.updateFooter(result)
            }
        }
        results.onContextMenu = { [weak self] _ in self?.contextMenu() }
        results.onRefreshApplied = { [weak self] result in self?.resultDidChange(result) }
        results.onDragging = { [weak self] active in
            self?.dragging = active
            if !active { self?.hideIfInactive() }
        }
        quickLook.selectedURL = { [weak self] in
            guard let self, self.results.selectedItem?.source.isOnline == true else { return nil }
            return self.selectedURL
        }
        quickLook.selectedURLs = { [weak self] in
            guard let self, self.stateView == nil else { return [] }
            return self.results.selectedItems.filter { self.isItemOnline($0) }.map { URL(fileURLWithPath: $0.path) }
        }
        quickLook.onKey = { [weak self] event in self?.handleKey(event) ?? false }
        footer.onSettings = { [weak self] in self?.onSettings?() }
        languageObserver = NotificationCenter.default.addObserver(forName: L10n.changed, object: nil, queue: .main) { [weak self] _ in self?.localize() }
        setState(.indexing)
        if !snapshot {
            filters.options = SettingsPreferences.searchOptions()
            timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in self?.refreshProgress() }
        }
        localize()
        refreshAdditionalFilter()
    }
    deinit {
        timer?.invalidate()
        if let languageObserver { NotificationCenter.default.removeObserver(languageObserver) }
    }
    private func localize() {
        footer.spacePreview = browsingResults && previewWithSpace
        filters.localize(); footer.localize(); empty.localize(); indexing.localize(); syntax.localize(); results.localize()
        searchField.localize()
        refreshAdditionalFilter()
        if let result = results.result { updateFooter(result) }
        else if stateView === indexing { footer.text = L10n.text("footer.indexing", Presentation.countText(indexing.count)) }
        refreshProgress()
        view.needsLayout = true
    }
    override func viewDidLayout() {
        super.viewDidLayout()
        let w = view.bounds.width, h = view.bounds.height, px = Theme.pixel(view)
        searchField.frame = NSRect(x: 0, y: 0, width: w, height: 64)
        topLine.frame = NSRect(x: 0, y: 64, width: w, height: px)
        filters.frame = NSRect(x: 0, y: 64 + px, width: w, height: 40)
        let top: CGFloat = 104 + px
        let region = NSRect(x: 0, y: top, width: w, height: max(0, h - top - 34 - px))
        [results, empty, indexing, syntax].forEach { $0.frame = region }
        bottomLine.frame = NSRect(x: 0, y: h - 34 - px, width: w, height: px)
        footer.frame = NSRect(x: 0, y: h - 34, width: w, height: 34)
    }
    func setState(_ state: StateView.State?) {
        _ = view
        let previous: NSView = stateView ?? (results as NSView)
        stateView = state == .empty ? empty : state == .indexing ? indexing : nil
        let target: NSView = stateView ?? (results as NSView)
        footer.actionable = !syntaxVisible && stateView == nil && (results.result?.total ?? 0) > 0
        guard previous !== target else { return }
        let animate = !snapshot && view.window?.isVisible == true && previous !== target
        for item in [results, empty, indexing] as [NSView] {
            let visible = item === target
            if visible { item.isHidden = false }
            Theme.Motion.opacity(item, to: visible ? 1 : 0, using: animate ? Theme.Motion.basic(Theme.Motion.crossfade) : nil)
            if !visible {
                if animate {
                    DispatchQueue.main.asyncAfter(deadline: .now() + Theme.Motion.crossfade) { [weak self, weak item] in
                        guard let self, let item else { return }
                        let current: NSView = self.stateView ?? (self.results as NSView)
                        if item !== current { item.isHidden = true }
                    }
                } else { item.isHidden = true }
            }
        }
    }
    func panelWillShow() {
        additionalSearchProvider?.visibilityChanged(true)
        setBrowsing(false)
        supplementaryProvider?.userActivity(visible: true, typing: false)
        let currentQuery = Query.parse(searchField.text, store: manager?.store)
        let sources = searchSources
        if additionalSearchProvider?.isEnabled != true { additionalPending = false }
        if additionalSearchProvider?.isEnabled != true, let result = results.result, result.isCurrent(sources),
           (result.single != nil || result.multiple != nil || sources.isEmpty),
           result.query.raw == currentQuery.raw, !currentQuery.isTimeDependent,
           Date().timeIntervalSince(result.createdAt) <= 600 { return }
        startSearch(preserveSelection: true)
    }
    func indexChanged() {
        refreshProgress()
        supplementaryProvider?.sourcesDidChange(searchSources)
        if view.window?.isVisible == true { refreshSearch() }
    }
    func managerStateChanged(_ state: IndexManager.State) {
        refreshProgress()
        if manager?.store == nil && !filters.additionalSelected && results.result?.hasAdditional != true { setState(.indexing) }
    }
    private func refreshProgress() {
        if let result = results.result, result.query.isEmpty { updateFooter(result) }
        searchField.indexing = additionalPending
        guard let manager else { return }
        supplementaryProvider?.backgroundIndexingChanged(manager.state == .loading || manager.state == .scanning || manager.isRescanning)
        additionalSearchProvider?.backgroundIndexingChanged(manager.state == .loading || manager.state == .scanning || manager.isRescanning)
        searchField.indexing = additionalPending || !filters.additionalSelected && (manager.state == .scanning || manager.isRescanning)
        if manager.store == nil && !filters.additionalSelected {
            let count = manager.scannedCount
            indexing.updateCount(count); footer.text = L10n.text("footer.indexing", Presentation.countText(count))
        }
    }
    func startSearch(preserveSelection: Bool = false) {
        pendingNewSearch = preserveSelection
        results.cancelPendingRefresh()
        search(refresh: false, preserveSelection: preserveSelection)
    }
    private func refreshSearch() {
        // Index notifications must not turn an uncommitted user query into a refresh.
        if let preserveSelection = pendingNewSearch {
            search(refresh: false, preserveSelection: preserveSelection)
        } else if results.result == nil {
            startSearch()
        } else {
            search(refresh: true, preserveSelection: false)
        }
    }
    private func search(refresh: Bool, preserveSelection: Bool) {
        supplementaryProvider?.userActivity(visible: view.window?.isVisible == true, typing: !refresh && !preserveSelection)
        let token = generation.next()
        let additionalOnly = filters.additionalSelected
        let sources = additionalOnly ? [] : searchSources
        let store = sources.first?.store
        var options = filters.options
        if !snapshot { options.pinyin = UserDefaults.standard.bool(forKey: "pinyinEnabled") }
        let query = editingQuery(store: store), previous = results.result
        // Retrying the displayed query is passive, even if an earlier request is still pending.
        let sameSearch = previous?.matchesSearch(query: query, options: options, additionalOnly: additionalOnly) == true
        let preserveViewport = refresh || preserveSelection || sameSearch
        let passive = (refresh || preserveSelection) && sameSearch
        let cancelled = { [generation] in !generation.current(token) }
        let initialVersions = Dictionary(uniqueKeysWithValues: sources.map { source in (source.id, source.store.read { source.store.version }) })
        let supplementary = additionalOnly ? nil : supplementaryProvider?.prepareSearch(query, options: options, sources: sources, isCancelled: cancelled)
        let additional = additionalSearchProvider.flatMap { provider in
            provider.isEnabled && (additionalOnly || options.kind == nil) ? provider.prepareSearch(query, isCancelled: cancelled) : nil
        }
        additionalSearchFailed = false
        additionalPending = additional != nil && !passive
        if sources.isEmpty && additional == nil {
            pendingNewSearch = nil
            results.clear(preservingViewport: true)
            setState(manager != nil && manager?.store == nil ? .indexing : .empty)
            footer.text = L10n.text("footer.results", Presentation.countText(0), Presentation.elapsedText(0))
            refreshProgress(); return
        }
        refreshProgress()
        let additionalBox = AdditionalSearchBox()
        let group = DispatchGroup()
        let box = SupplementarySearchBox()
        if let supplementary {
            group.enter()
            supplementQueue.async { box.hits = supplementary(); group.leave() }
        }
        if let additional {
            group.enter()
            additionalQueue.async {
                let began = CFAbsoluteTimeGetCurrent()
                do { additionalBox.items = try additional() } catch { additionalBox.failed = true }
                additionalBox.elapsedMs = (CFAbsoluteTimeGetCurrent() - began) * 1000
                group.leave()
            }
        }
        let anchor = refresh || preserveSelection ? selectionAnchor : nil
        queue.async { [weak self] in
            guard let self, self.generation.current(token) else { return }
            let found: SearchPresentation
            if sources.isEmpty { found = SearchPresentation(query: query, options: options, additionalOnly: additionalOnly) }
            else if sources.count == 1 && sources[0].id == "startup", let store {
                if !self.sourceCaches.isEmpty { self.sourceCaches.removeAll(); self.sourceCacheStores.removeAll() }
                if previous?.single?.store !== store { self.cache.removeAll() }
                guard let result = self.cache.lookup(query: query, options: options, store: store)
                    ?? Searcher.search(query, options: options, in: store, previous: previous?.single, isCancelled: { !self.generation.current(token) }), self.generation.current(token) else { return }
                self.cache.insert(result); found = SearchPresentation(result)
            } else {
                if previous?.single != nil { self.cache.removeAll() }
                self.sourceCaches = self.sourceCaches.filter { key, _ in sources.contains { $0.id == key } }
                self.sourceCacheStores = self.sourceCacheStores.filter { key, _ in sources.contains { $0.id == key } }
                for source in sources {
                    let identity = ObjectIdentifier(source.store)
                    if self.sourceCacheStores[source.id] != identity {
                        self.sourceCaches[source.id] = SearchCache(); self.sourceCacheStores[source.id] = identity
                    }
                }
                guard let result = MultiSearcher.search(query, options: options, in: sources, previous: previous?.multiple, caches: self.sourceCaches, isCancelled: { !self.generation.current(token) }), self.generation.current(token) else { return }
                found = SearchPresentation(result)
            }
            let anchoredRow = anchor.flatMap { found.index(sourceID: $0.sourceID, store: $0.store, id: $0.id, path: $0.path) }
            let row = anchoredRow ?? 0
            let deferNames = sources.isEmpty && additional != nil
                || previous?.query.raw == query.raw && (
                    preserveViewport && (
                        (previous?.hasAdditional == true && additional != nil)
                        || (previous?.hasSupplements == true && supplementary != nil)
                    )
                    || anchor != nil && anchoredRow == nil && supplementary != nil
                )
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation.current(token) else { return }
                self.diagnostics = query.diagnostics
                if deferNames { return }
                if refresh {
                    self.results.refresh(found)
                } else {
                    self.pendingNewSearch = nil
                    if preserveViewport, self.results.result != nil { self.results.refresh(found) }
                    else { self.present(found, selection: row, resetScroll: !preserveViewport) }
                }
            }
            if supplementary != nil || additional != nil {
                group.notify(queue: self.queue) { [weak self] in
                    guard let self, self.generation.current(token) else { return }
                    if let supplementary, !found.matchesVersions(initialVersions) {
                        box.hits = supplementary()
                        guard self.generation.current(token) else { return }
                    }
                    if additional == nil && box.hits.isEmpty && !deferNames { return }
                    let files = box.hits.isEmpty ? found : found.supplement(box.hits, options: options)
                    let combined = files.including(additionalBox.items, options: options, elapsedMs: additionalBox.elapsedMs)
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.generation.current(token) else { return }
                        self.additionalPending = false
                        guard combined.isCurrent(self.searchSources) else {
                            self.refreshProgress()
                            return
                        }
                        self.pendingNewSearch = nil; self.additionalSearchFailed = additionalBox.failed
                        if additionalBox.failed, previous?.query.raw == query.raw, previous?.hasAdditional == true {
                            self.refreshProgress()
                            self.footer.warning = true; self.footer.text = self.additionalSearchProvider?.status ?? L10n.text("search.failed")
                            return
                        }
                        if sources.isEmpty && !preserveViewport { self.present(combined) }
                        else { self.results.refresh(combined) }
                        if additionalBox.failed { self.footer.warning = true; self.footer.text = L10n.text("search.failed") }
                    }
                }
            }
        }
    }
    func present(_ result: SearchResult, selection: Int = 0, resetScroll: Bool = true) { present(SearchPresentation(result), selection: selection, resetScroll: resetScroll) }
    func present(_ result: SearchPresentation, selection: Int = 0, resetScroll: Bool = true) {
        results.show(result, selection: selection, resetScroll: resetScroll)
        resultDidChange(result)
    }
    private func editingQuery(store: IndexStore?) -> Query {
        Query.parse(searchField.text, store: store, editingRange: searchField.input.currentEditor() == nil ? nil : searchField.editor.selectedRange(), isComposing: searchField.editor.hasMarkedText(), pathExists: { [self] path in
            if searchSources.contains(where: { source in source.store.read { source.store.containsPath(path) } }) { return true }
            var info = stat(); return path.withCString { stat($0, &info) == 0 }
        })
    }
    private func refreshDiagnostics() {
        let query = editingQuery(store: manager?.store ?? results.result?.store)
        guard let result = results.result, result.query.raw == query.raw else { return }
        diagnostics = query.diagnostics
        configureEmpty(result); updateFooter(result)
    }
    private func configureEmpty(_ result: SearchPresentation) {
        empty.configure(diagnostic: diagnostics.first, hasNoAccess: snapshotNoAccess || result.sources.contains { source in source.store.read { source.store.coverage[.noAccess].count > 0 } })
    }
    func toggleSyntax(_ show: Bool? = nil) {
        let visible = show ?? !syntaxVisible
        syntaxVisible = visible
        footer.actionable = !visible && stateView == nil && (results.result?.total ?? 0) > 0
        syntax.isHidden = false
        Theme.Motion.opacity(syntax, to: visible ? 1 : 0, using: snapshot ? nil : Theme.Motion.chip)
        if let layer = syntax.layer { Theme.Motion.animate(layer, "transform.translation.y", to: visible ? 0 : 8, using: snapshot ? nil : Theme.Motion.chip) }
        if !visible {
            if snapshot { syntax.isHidden = true }
            else { DispatchQueue.main.asyncAfter(deadline: .now() + Theme.Motion.chip.settlingDuration) { [weak self] in if self?.syntaxVisible == false { self?.syntax.isHidden = true } } }
        }
    }
    private func resultDidChange(_ result: SearchPresentation) {
        configureEmpty(result)
        setState(result.total == 0 ? .empty : nil)
        updateFooter(result)
        refreshProgress()
    }
    private func updateFooter(_ result: SearchPresentation) {
        footer.warning = !diagnostics.isEmpty
        if let diagnostic = diagnostics.first { footer.text = L10n.diagnostic(diagnostic); return }
        if additionalSearchFailed { footer.warning = true; footer.text = L10n.text("search.failed"); return }
        let summary: String
        if filters.additionalSelected {
            summary = additionalSearchProvider?.status ?? L10n.text("footer.results", Presentation.countText(result.total), Presentation.elapsedText(result.elapsedMs))
        } else if result.query.isEmpty {
            let count = Presentation.countText(result.sources.reduce(0) { count, source in count + source.store.read { source.store.liveCount } })
            summary = L10n.text("footer.recent", count)
        } else {
            summary = L10n.text(result.sortedCount < result.total ? "footer.partial" : "footer.results", Presentation.countText(result.total), Presentation.elapsedText(result.elapsedMs))
        }
        if stateView == nil && results.selectedCount > 1 {
            footer.text = L10n.text("footer.selected", Presentation.countText(results.selectedCount), summary)
        } else {
            footer.text = summary
        }
    }
    func prepareSnapshot(state: String, query: String, options: SearchOptions, store: IndexStore?, selection: Int, additionalSources: [SearchSource] = [], additionalOnly: Bool = false) throws {
        _ = view
        searchField.text = state == "recent" ? "" : query; filters.options = options
        if state == "indexing" {
            setState(.indexing); indexing.updateCount(1_234_567); searchField.indexing = true
            footer.text = L10n.text("footer.indexing", Presentation.countText(1_234_567)); return
        }
        if additionalOnly || additionalSearchProvider?.isEnabled == true {
            if additionalOnly { filters.select(FilterBar.names.count, notify: false); refreshAdditionalFilter() }
            _ = generation.next(); pendingNewSearch = nil
            let query = Query.parse(searchField.text, store: store)
            let sources = additionalOnly ? [] : store.map { [SearchSource(id: "startup", displayName: "", isOnline: true, store: $0)] + additionalSources } ?? additionalSources
            let files: SearchPresentation
            if sources.isEmpty { files = SearchPresentation(query: query, options: options, additionalOnly: additionalOnly) }
            else if let found = MultiSearcher.search(query, options: options, in: sources) {
                let hits = supplementaryProvider?.prepareSearch(query, options: options, sources: sources, isCancelled: { false })() ?? []
                files = hits.isEmpty ? SearchPresentation(found) : SearchPresentation(found).supplement(hits, options: options)
            } else { throw SnapshotError.failed("Cannot search snapshot index") }
            let began = CFAbsoluteTimeGetCurrent()
            let items = additionalOnly || options.kind == nil ? try additionalSearchProvider?.prepareSearch(query, isCancelled: { false })() ?? [] : []
            diagnostics = query.diagnostics; present(files.including(items, options: options, elapsedMs: (CFAbsoluteTimeGetCurrent() - began) * 1000), selection: selection); return
        }
        if let store, let supplementaryProvider {
            let sources = [SearchSource(id: "startup", displayName: "", isOnline: true, store: store)] + additionalSources
            let query = Query.parse(searchField.text, store: store)
            let hits = supplementaryProvider.prepareSearch(query, options: options, sources: sources, isCancelled: { false })()
            guard let found = MultiSearcher.search(query, options: options, in: sources) else { throw SnapshotError.failed("Cannot search snapshot index") }
            diagnostics = query.diagnostics; present(SearchPresentation(found).supplement(hits, options: options), selection: selection); return
        }
        if let store, !additionalSources.isEmpty, let found = MultiSearcher.search(Query.parse(searchField.text, store: store), options: options, in: [SearchSource(id: "startup", displayName: "", isOnline: true, store: store)] + additionalSources) {
            diagnostics = found.query.diagnostics; present(SearchPresentation(found), selection: selection); return
        }
        guard let store, let found = Searcher.search(Query.parse(searchField.text, store: store), options: options, in: store) else { throw SnapshotError.failed("Cannot search snapshot index") }
        diagnostics = Query.parse(searchField.text, store: store).diagnostics
        snapshotNoAccess = state == "no-access"
        present(found, selection: selection)
        if state == "syntax" { toggleSyntax(true) }
        if state == "toast", let item = results.selectedItem { footer.showToast(.copiedPath, value: item.path, snapshot: true) }
        if state == "empty" {
            setState(.empty)
            footer.text = L10n.text("footer.results", Presentation.countText(0), Presentation.elapsedText(found.elapsedMs))
        }
    }
    private var selectedURL: URL? {
        guard stateView == nil else { return nil }
        return results.selectedItem.map { URL(fileURLWithPath: $0.path) }
    }
    private func isItemOnline(_ item: ResultItem) -> Bool {
        let current = searchSources.first { $0.id == item.source.id }
        guard item.source.isOnline && (snapshot || current?.isOnline == true) else { return false }
        return snapshot || current?.store === item.source.store
    }
    private func onlineSelectedItems() -> [ResultItem] {
        let items = results.selectedItems
        guard !items.isEmpty else { return [] }
        let online = items.filter(isItemOnline)
        if online.isEmpty, let offline = items.first(where: { !isItemOnline($0) }) {
            let current = searchSources.first { $0.id == offline.source.id }
            if !offline.source.isOnline || (!snapshot && current?.isOnline != true) {
                footer.warning = true; footer.actionable = false
                footer.text = L10n.text("source.unavailable", offline.source.displayName)
            }
        }
        return online
    }
    func handleKey(_ event: NSEvent) -> Bool {
        if (view.window as? SearchPanel)?.hiding == true { return true }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let modifiers = flags.intersection([.command, .control, .option, .shift])
        let command = flags.contains(.command), shift = flags.contains(.shift)
        if searchField.editor.hasMarkedText() { return false }
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        // A nonactivating panel has no Edit menu to dispatch text shortcuts.
        if key == "z", modifiers == .command || modifiers == [.command, .shift],
           let editor = searchField.input.currentEditor() {
            if shift { editor.undoManager?.redo() } else { editor.undoManager?.undo() }
            return true
        }
        if event.keyCode == 51, modifiers == .command {
            let editor = searchField.input.currentEditor()
            if !browsingResults || (editor?.selectedRange.length ?? 0) > 0 {
                setBrowsing(false)
                if let editor = editor as? NSTextView {
                    editor.breakUndoCoalescing()
                    if editor.selectedRange().length > 0 { editor.deleteBackward(nil) }
                    else { editor.deleteToBeginningOfLine(nil) }
                    editor.breakUndoCoalescing()
                }
            } else if !syntaxVisible && !event.isARepeat {
                trashSelected(fromShortcut: true)
            }
            return true
        }
        if event.keyCode == 123 || event.keyCode == 124 { setBrowsing(false) }
        if modifiers == .command, let editor = searchField.input.currentEditor() {
            switch key {
            case "a": editor.selectAll(nil); setBrowsing(false); return true
            case "c" where editor.selectedRange.length > 0: editor.copy(nil); return true
            case "x": editor.cut(nil); return true
            case "v": editor.paste(nil); return true
            default: break
            }
        }
        if command && event.keyCode == 44 { toggleSyntax(); return true }
        if syntaxVisible && event.keyCode == 53 { toggleSyntax(false); return true }
        if syntaxVisible { return false }
        if [126, 125, 116, 121, 115, 119].contains(event.keyCode) { setBrowsing(true) }
        if event.keyCode == 49 && modifiers.isEmpty && browsingResults && previewWithSpace {
            previewSelected(); return true
        }
        switch event.keyCode {
        case 115: results.select(0, extendingSelection: shift, repeatKey: event.isARepeat); return true
        case 119: results.select((results.result?.count ?? 1) - 1, extendingSelection: shift, repeatKey: event.isARepeat); return true
        case 126:
            if command { results.select(0, extendingSelection: shift, repeatKey: event.isARepeat) }
            else { results.move(-1, extendingSelection: shift, repeatKey: event.isARepeat) }
            return true
        case 125:
            if command { results.select((results.result?.count ?? 1) - 1, extendingSelection: shift, repeatKey: event.isARepeat) }
            else { results.move(1, extendingSelection: shift, repeatKey: event.isARepeat) }
            return true
        case 116: results.page(-1, extendingSelection: shift, repeatKey: event.isARepeat); return true
        case 121: results.page(1, extendingSelection: shift, repeatKey: event.isARepeat); return true
        case 36, 76: if command { revealSelected() } else { openSelected() }; return true
        case 48: filters.cycle(shift ? -1 : 1); return true
        case 53: if quickLook.isVisible { quickLook.close() } else { hidePanel?() }; return true
        default: break
        }
        guard command else { return false }
        switch key {
        case "y": previewSelected(); return true
        case "k" where flags.intersection([.control, .option, .shift]).isEmpty:
            searchField.clearText(); return true
        case "c":
            if modifiers == [.command, .option] { copyPaths(); return true }
            if modifiers == [.command, .shift] { copyNames(); return true }
            if modifiers == .command {
                if searchField.input.currentEditor()?.selectedRange.length ?? 0 > 0 { return false }
                copyFiles(); return true
            }
            return false
        case "w": hidePanel?(); return true
        case ",": onSettings?(); return true
        case "1"..."9": filters.select((Int(key) ?? 1) - 1); return true
        default: return false
        }
    }
    private func openSelected() {
        if results.selectedCount <= 1, let item = results.selectedAdditional { performAdditional(item, kind: .open); return }
        guard stateView == nil, (view.window as? SearchPanel)?.hiding != true else { return }
        let online = onlineSelectedItems()
        guard !online.isEmpty else { return }
        let urls = online.map { URL(fileURLWithPath: $0.path) }.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !urls.isEmpty else { NSSound.beep(); return }
        results.pressOpen { [weak self] in
            guard let self else { return }
            let stillOnline = self.onlineSelectedItems().map { URL(fileURLWithPath: $0.path) }.filter { FileManager.default.fileExists(atPath: $0.path) }
            guard !stillOnline.isEmpty else { return }
            var opened = false
            for url in stillOnline where self.openURL(url) { opened = true }
            if opened { self.hidePanel?() } else { NSSound.beep() }
        }
    }
    private func revealSelected() {
        guard stateView == nil else { return }
        let online = onlineSelectedItems()
        guard !online.isEmpty else { return }
        let urls = online.map { URL(fileURLWithPath: $0.path) }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
        hidePanel?()
    }
    private func previewSelected() {
        guard stateView == nil, !onlineSelectedItems().isEmpty else { return }
        recordCurrentQuery(); quickLook.toggle()
    }
    private func copyFiles() {
        if results.selectedCount <= 1, let item = results.selectedAdditional { performAdditional(item, kind: .copy); return }
        guard stateView == nil else { return }
        let online = onlineSelectedItems()
        guard !online.isEmpty else { return }
        let urls = online.map { URL(fileURLWithPath: $0.path) }.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !urls.isEmpty else { NSSound.beep(); return }
        pasteboard.clearContents()
        guard pasteboard.writeObjects(urls as [NSURL]) else { NSSound.beep(); return }
        recordCurrentQuery()
        if urls.count == 1, let first = online.first(where: { $0.path == urls[0].path }) {
            footer.showToast(.copiedFile, value: first.name)
        } else {
            footer.showToast(.copiedFiles, value: Presentation.countText(urls.count))
        }
    }
    private func copyPaths() {
        if results.selectedCount <= 1, let item = results.selectedAdditional { performAdditional(item, kind: .copyName); return }
        guard stateView == nil else { return }
        let items = results.selectedItems
        guard !items.isEmpty else { return }
        pasteboard.clearContents()
        pasteboard.setString(items.map(\.path).joined(separator: "\n"), forType: .string)
        recordCurrentQuery()
        if items.count == 1 {
            footer.showToast(.copiedPath, value: items[0].path)
        } else {
            footer.showToast(.copiedPaths, value: Presentation.countText(items.count))
        }
    }
    private func copyNames() {
        if results.selectedCount <= 1, let item = results.selectedAdditional { performAdditional(item, kind: .copyName); return }
        guard stateView == nil else { return }
        let items = results.selectedItems
        guard !items.isEmpty else { return }
        pasteboard.clearContents()
        pasteboard.setString(items.map(\.name).joined(separator: "\n"), forType: .string)
        recordCurrentQuery()
        if items.count == 1 {
            footer.showToast(.copiedName, value: items[0].name)
        } else {
            footer.showToast(.copiedNames, value: Presentation.countText(items.count))
        }
    }
    private static func canonicalParentPath(_ url: URL) -> String {
        url.deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(url.lastPathComponent).standardizedFileURL.path
    }
    private func trashSelected(fromShortcut: Bool = false) {
        guard stateView == nil, let window = view.window, window.attachedSheet == nil else { return }
        let online = onlineSelectedItems()
        guard !online.isEmpty else { return }
        var targets: [(item: ResultItem, url: URL)] = []
        for item in online {
            let url = URL(fileURLWithPath: item.path)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            if trashing.insert(url).inserted { targets.append((item, url)) }
        }
        guard !targets.isEmpty else { NSSound.beep(); return }
        if fromShortcut && !preferences.bool(forKey: "skipTrashShortcutConfirmation") {
            let alert = NSAlert()
            alert.messageText = targets.count == 1
                ? L10n.text("trash.confirmSingle", targets[0].item.name)
                : L10n.text("trash.confirmMany", Presentation.countText(targets.count))
            alert.addButton(withTitle: L10n.text("action.cancel")).keyEquivalent = "\r"
            alert.addButton(withTitle: L10n.text("ctx.trash")).hasDestructiveAction = true
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = L10n.text("trash.suppress")
            presentTrashConfirmation(alert, window) { [weak self] response in
                guard let self else { return }
                guard response == .alertSecondButtonReturn else {
                    for target in targets { self.trashing.remove(target.url) }
                    return
                }
                if alert.suppressionButton?.state == .on {
                    self.preferences.set(true, forKey: "skipTrashShortcutConfirmation")
                }
                self.recycle(targets)
            }
            return
        }
        recycle(targets)
    }
    private func recycle(_ targets: [(item: ResultItem, url: URL)]) {
        let urls = targets.map(\.url)
        recycleItems(urls) { [weak self] recycledURLs, error in
            let finish = { [weak self] in
                guard let self else { return }
                for url in urls { self.trashing.remove(url) }
                let succeeded: [(item: ResultItem, url: URL)]
                if error == nil {
                    succeeded = targets
                } else {
                    let recycledPaths = Set(recycledURLs.keys.map(Self.canonicalParentPath))
                    succeeded = targets.filter { target in
                        recycledURLs[target.url] != nil
                            || recycledPaths.contains(Self.canonicalParentPath(target.url))
                    }
                }
                let failedCount = targets.count - succeeded.count
                if !succeeded.isEmpty {
                    self.cache.removeAll()
                    self.sourceCaches.values.forEach { $0.removeAll() }
                    if let current = self.results.result,
                       let pruned = current.removingFiles(matching: succeeded.map { ($0.item.source.id, $0.item.source.store, $0.item.id) }) {
                        self.results.refresh(pruned, applyingAvailabilityImmediately: true)
                    }
                    self.quickLook.refresh()
                    if self.selectedURL == nil { self.quickLook.close() }
                }
                if failedCount == 0 {
                    if succeeded.count == 1 {
                        self.footer.showToast(.trashed, value: succeeded[0].item.name)
                    } else {
                        self.footer.showToast(.trashedItems, value: Presentation.countText(succeeded.count))
                    }
                } else {
                    NSSound.beep()
                    self.footer.warning = true
                    if succeeded.isEmpty {
                        self.footer.text = targets.count == 1
                            ? L10n.text("trash.failedSingle", targets[0].item.name)
                            : L10n.text("trash.failed", Presentation.countText(failedCount))
                    } else {
                        self.footer.text = L10n.text("trash.partialFailed", Presentation.countText(succeeded.count), Presentation.countText(failedCount))
                    }
                }
            }
            if Thread.isMainThread { finish() } else { DispatchQueue.main.async(execute: finish) }
        }
    }
    private func performAdditional(_ item: AdditionalSearchItem, kind: AdditionalSearchAction.Kind) {
        guard pendingNewSearch == nil, stateView == nil, results.result?.query.raw == searchField.text, additionalSearchProvider?.isEnabled == true,
              let action = item.actions.first(where: { $0.kind == kind }) else { return }
        let perform = { [weak self] in
            guard let self, self.results.selectedAdditional?.id == item.id, self.additionalSearchProvider?.isEnabled == true else { return }
            self.runAdditional(action)
        }
        if kind == .open { results.pressOpen(perform) } else { perform() }
    }
    private func runAdditional(_ action: AdditionalSearchAction) {
        guard additionalSearchProvider?.isEnabled == true, pendingNewSearch == nil else { return }
        action.perform { [weak self] success in
            guard let self else { return }
            if success { if action.kind == .open { self.hidePanel?() } }
            else { self.footer.warning = true; self.footer.text = L10n.text("search.actionFailed") }
        }
    }
    @objc private func additionalContextAction(_ sender: NSMenuItem) {
        guard let action = sender.representedObject as? AdditionalSearchAction else { return }; runAdditional(action)
    }
    private func contextMenu() -> NSMenu {
        let menu = NSMenu(); menu.delegate = self; menu.autoenablesItems = false
        if results.selectedCount <= 1, let selected = results.selectedAdditional {
            for action in selected.actions {
                let item = NSMenuItem(title: action.title, action: #selector(additionalContextAction(_:)), keyEquivalent: "")
                item.target = self; item.representedObject = action; menu.addItem(item)
            }
            return menu
        }
        let items = results.selectedItems
        let count = items.count
        let anyOnline = items.contains(where: { $0.source.isOnline })
        let countText = Presentation.countText(count)
        let definitions: [(tag: Int, title: String, key: String, modifiers: NSEvent.ModifierFlags, enabled: Bool)] = [
            (0, count > 1 ? L10n.text("ctx.openItems", countText) : L10n.text("ctx.open"), "", [], anyOnline),
            (1, L10n.text("ctx.reveal"), "", [], anyOnline),
            (2, L10n.text("ctx.preview"), "", [], anyOnline),
            (-1, "-", "", [], false),
            (3, count > 1 ? L10n.text("ctx.copyFiles", countText) : L10n.text("ctx.copyFile"), "c", .command, anyOnline),
            (4, count > 1 ? L10n.text("ctx.copyPaths", countText) : L10n.text("ctx.copyPath"), "c", [.command, .option], count > 0),
            (5, count > 1 ? L10n.text("ctx.copyNames", countText) : L10n.text("ctx.copyName"), "c", [.command, .shift], count > 0),
            (-1, "-", "", [], false),
            (7, count > 1 ? L10n.text("ctx.trashItems", countText) : L10n.text("ctx.trash"), "", [], anyOnline)
        ]
        for def in definitions {
            if def.tag < 0 { menu.addItem(.separator()); continue }
            let item = NSMenuItem(title: def.title, action: #selector(contextAction(_:)), keyEquivalent: def.key)
            item.keyEquivalentModifierMask = def.modifiers
            item.target = self; item.tag = def.tag; item.isEnabled = def.enabled
            menu.addItem(item)
        }
        if count == 1, let folder = items.first, folder.kind == 1 {
            let item = NSMenuItem(title: L10n.text("ctx.searchInFolder"), action: #selector(searchInFolderAction(_:)), keyEquivalent: "")
            item.target = self; item.isEnabled = folder.source.isOnline && !folder.path.contains("\"")
            menu.insertItem(item, at: 2)
        }
        return menu
    }
    @objc private func searchInFolderAction(_ sender: NSMenuItem) { searchInSelectedFolder() }
    private func searchInSelectedFolder() {
        guard stateView == nil, let item = results.selectedItem, item.kind == 1,
              !item.path.contains("\""), !onlineSelectedItems().isEmpty else { return }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: item.path, isDirectory: &isDirectory), isDirectory.boolValue else { NSSound.beep(); return }
        recordCurrentQuery()
        searchField.text = "path:\"\(item.path)/\""
        setBrowsing(false); searchField.focus(selectAll: true); startSearch()
    }
    private func recordCurrentQuery() {
        guard !snapshot else { return }
        recentQueries.add(searchField.text)
        searchField.hasRecentQueries = !recentQueries.entries.isEmpty
    }
    private func showRecentQueries() {
        guard !recentQueries.entries.isEmpty else { return }
        recentMenu().popUp(positioning: nil, at: NSPoint(x: searchField.bounds.width - 72, y: searchField.bounds.maxY), in: searchField)
    }
    func recentMenu() -> NSMenu {
        let menu = NSMenu(); menu.delegate = self
        for query in recentQueries.entries {
            let item = NSMenuItem(title: query, action: #selector(reuseRecentQuery(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = query; menu.addItem(item)
        }
        menu.addItem(.separator())
        let clear = NSMenuItem(title: L10n.text("search.clearRecentQueries"), action: #selector(clearRecentQueries(_:)), keyEquivalent: "")
        clear.target = self; menu.addItem(clear)
        return menu
    }
    @objc private func reuseRecentQuery(_ item: NSMenuItem) {
        guard let query = item.representedObject as? String else { return }
        recentQueries.add(query)
        searchField.text = query; setBrowsing(false); searchField.focus(selectAll: true); startSearch()
    }
    @objc private func clearRecentQueries(_ item: NSMenuItem) {
        recentQueries.clear(); searchField.hasRecentQueries = false
    }
    @objc private func contextAction(_ item: NSMenuItem) {
        switch item.tag {
        case 0: openSelected(); case 1: revealSelected(); case 2: previewSelected()
        case 3: copyFiles(); case 4: copyPaths(); case 5: copyNames()
        case 7: trashSelected(); default: break
        }
    }
    func menuWillOpen(_ menu: NSMenu) { menuTracking = true }
    func menuDidClose(_ menu: NSMenu) { menuTracking = false; hideIfInactive() }
    private func hideIfInactive() {
        if view.window?.isKeyWindow == false && view.window?.attachedSheet == nil && !quickLook.isVisible && !menuTracking && !dragging { hidePanel?() }
    }
    func windowDidResignKey(_ notification: Notification) {
        // Quick Look visibility settles after the key-window transition.
        DispatchQueue.main.async { [weak self] in self?.hideIfInactive() }
    }
    func windowWillReturnFieldEditor(_ sender: NSWindow, to client: Any?) -> Any? {
        (client as? NSTextField) === searchField.input ? searchField.editor : nil
    }
    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { !(quickLook.selectedURLs?().isEmpty ?? (selectedURL == nil)) }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) { quickLook.begin(panel) }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) { quickLook.end(panel) }
}
