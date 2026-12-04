import SwiftUI
import IndexCore
import Combine

@MainActor
final class AppModel: ObservableObject {
    @Published var query = ""
    @Published var results: [FileRecord] = []
    @Published var total = 0
    @Published var sortKey: QueryEngine.SortKey = .name
    @Published var ascending = true
    @Published var matchPath = false
    @Published var caseSensitive = false
    @Published var wholeWord = false
    @Published var resultLimit = 5000
    @Published var rules: ExcludeRules = .defaults
    @Published var applyingRules = false
    @Published var rulesApplyMessage: String?
    @Published var opening = true
    @Published var scanning = false
    @Published var rebuilding = false
    @Published var searching = false
    @Published var hasMore = false
    @Published var inaccessible = 0
    @Published var unavailableFolders: [UnavailableFolder] = []
    @Published var loadingUnavailable = false
    @Published var unavailableError: String?
    @Published var retryingIndex = false
    @Published var errorMessage: String?
    @Published var selectedID: UInt64?
    @Published var focusSearchSignal = 0

    var selected: FileRecord? { selectedID.flatMap { id in results.first { $0.id == id } } }
    let index = IndexActor()
    private var task: Task<Void, Never>?
    private var searchSeq = 0
    private let pageSize = 100
    // Sorting FTS matches costs disk reads. Keep a bounded lookahead so each
    // scroll step can reveal another UI page without repeating the SQL sort.
    private var bufferedRows = ArraySlice<FileRecord>()
    private var moreOnDisk = false

    private var fetchSize: Int {
        // Path ordering and full-path matching can visit the entire index.
        // Amortize that work across scrolls, including for the default 5,000 limit.
        if sortKey == .path || (matchPath && !query.isEmpty) { return 5_000 }
        return query.isEmpty ? pageSize : pageSize * 5
    }
    private var started = false
    private var revision: UInt64?
    private var pendingRefresh = false
    private var searchInFlight = false

    func bootstrap() {
        guard !started else { return }
        started = true
        loadPrefs()
        opening = true
        Task {
            do {
                try await index.startUp(onStatus: { [weak self] status in
                    Task { @MainActor in self?.updateStatus(status) }
                }, onError: { [weak self] message in
                    Task { @MainActor in self?.errorMessage = message }
                })
                rules = await index.currentRules()
            } catch {
                opening = false
                scanning = false
                rebuilding = false
                errorMessage = error.localizedDescription
                started = false
            }
        }
    }

    private func updateStatus(_ status: IndexStatus) {
        if opening { opening = false }
        if total != status.total { total = status.total }
        if scanning != (status.pending > 0) { scanning = status.pending > 0 }
        if rebuilding != status.rebuilding { rebuilding = status.rebuilding }
        if inaccessible != status.inaccessible { inaccessible = status.inaccessible }
        if let error = status.error { errorMessage = error }
        if revision != status.revision {
            let firstSearch = revision == nil
            revision = status.revision
            // Do not cancel a user's active search for background metadata churn.
            if searchInFlight { pendingRefresh = true } else { scheduleSearch(background: !firstSearch) }
        }
    }

    func queryChanged() { savePrefs(); scheduleSearch() }
    func searchOptionsChanged() { savePrefs(); scheduleSearch() }
    func setSort(_ key: QueryEngine.SortKey, ascending asc: Bool) {
        sortKey = key; ascending = asc; savePrefs(); scheduleSearch()
    }

    private func scheduleSearch(background: Bool = false) {
        guard revision != nil else { return }
        searchSeq &+= 1
        task?.cancel()
        searchInFlight = true
        searching = !background
        task = Task {
            guard !Task.isCancelled else { return }
            await index.cancelSearch()
            try? await Task.sleep(for: .milliseconds(background ? 500 : 40))
            guard !Task.isCancelled else { return }
            await runSearch(background: background)
        }
    }

    private func runSearch(background: Bool) async {
        searchSeq &+= 1
        let sequence = searchSeq
        searchInFlight = true
        searching = !background
        pendingRefresh = false
        let visible = min(resultLimit, background ? max(pageSize, results.count) : pageSize)
        do {
            let page = try await index.search(query, matchPath: matchPath, caseInsensitive: !caseSensitive,
                                              wholeWord: wholeWord, sort: sortKey, ascending: ascending,
                                              limit: min(resultLimit, max(visible, fetchSize)), background: background)
            guard sequence == searchSeq, !Task.isCancelled else { return }
            let firstRows = Array(page.rows.prefix(visible))
            bufferedRows = page.rows.count > visible ? page.rows.dropFirst(visible) : []
            moreOnDisk = page.hasMore
            hasMore = moreOnDisk || !bufferedRows.isEmpty
            if results != firstRows { results = firstRows }
            searchInFlight = false
            searching = false
            if pendingRefresh { pendingRefresh = false; scheduleSearch(background: true) }
        } catch {
            guard sequence == searchSeq, !Task.isCancelled else { return }
            searchInFlight = false
            searching = false
            errorMessage = error.localizedDescription
        }
    }

    func loadMore(near id: UInt64) {
        guard hasMore, !searchInFlight, results.count < resultLimit,
              results.suffix(12).contains(where: { $0.id == id }) else { return }
        if !bufferedRows.isEmpty {
            appendBufferedPage()
            return
        }
        let sequence = searchSeq
        let offset = results.count
        searchInFlight = true
        task = Task {
            do {
                let page = try await index.search(query, matchPath: matchPath, caseInsensitive: !caseSensitive,
                                                  wholeWord: wholeWord, sort: sortKey, ascending: ascending,
                                                  limit: min(fetchSize, resultLimit - offset), offset: offset)
                guard sequence == searchSeq, !Task.isCancelled else { return }
                searchInFlight = false
                let existing = Set(results.map(\.id))
                if pendingRefresh || page.rows.contains(where: { existing.contains($0.id) }) {
                    scheduleSearch(background: true)
                    return
                }
                bufferedRows = page.rows[...]
                moreOnDisk = page.hasMore
                appendBufferedPage()
            } catch {
                guard sequence == searchSeq, !Task.isCancelled else { return }
                searchInFlight = false
                errorMessage = error.localizedDescription
            }
        }
    }

    private func appendBufferedPage() {
        let next = bufferedRows.prefix(pageSize)
        results.append(contentsOf: next)
        bufferedRows = bufferedRows.dropFirst(next.count)
        if bufferedRows.isEmpty { bufferedRows = [] }
        hasMore = moreOnDisk || !bufferedRows.isEmpty
    }

    func exportResults() {
        guard hasMore, results.count < resultLimit else { ResultActions.exportResults(results); return }
        if !searchInFlight && (!moreOnDisk || results.count + bufferedRows.count == resultLimit) {
            ResultActions.exportResults(results + bufferedRows)
            return
        }
        Task {
            do {
                let page = try await index.search(query, matchPath: matchPath, caseInsensitive: !caseSensitive,
                                                  wholeWord: wholeWord, sort: sortKey, ascending: ascending,
                                                  limit: resultLimit)
                ResultActions.exportResults(page.rows)
            } catch { errorMessage = error.localizedDescription }
        }
    }

    func didRename(_ renamed: FileRecord) {
        if let row = results.firstIndex(where: { $0.id == renamed.id }) { results[row] = renamed }
        Task {
            do { try await index.reconcileParent(of: renamed.path) }
            catch { errorMessage = error.localizedDescription }
        }
    }

    func focusSearch() { focusSearchSignal &+= 1 }

    // MARK: - Search preference persistence (UserDefaults)

    func loadPrefs() {
        let d = AppPreferences.store
        matchPath = d.bool(forKey: "pref.matchPath")
        caseSensitive = d.bool(forKey: "pref.caseSensitive")
        wholeWord = d.bool(forKey: "pref.wholeWord")
        let lim = d.integer(forKey: "pref.resultLimit")
        resultLimit = lim > 0 ? min(lim, 100_000) : 5000
        if let sk = d.string(forKey: "pref.sortKey") { sortKey = Self.sortKey(from: sk) }
        if d.object(forKey: "pref.ascending") != nil { ascending = d.bool(forKey: "pref.ascending") }
    }

    func savePrefs() {
        let d = AppPreferences.store
        d.set(matchPath, forKey: "pref.matchPath")
        d.set(caseSensitive, forKey: "pref.caseSensitive")
        d.set(wholeWord, forKey: "pref.wholeWord")
        d.set(resultLimit, forKey: "pref.resultLimit")
        d.set(Self.sortKeyName(sortKey), forKey: "pref.sortKey")
        d.set(ascending, forKey: "pref.ascending")
    }

    // Preserve the existing preference keys across the engine migration.
    static func sortKeyName(_ k: QueryEngine.SortKey) -> String {
        switch k {
        case .name:  return "name"
        case .path:  return "path"
        case .size:  return "size"
        case .mtime: return "mtime"
        case .kind:  return "kind"
        }
    }
    static func sortKey(from s: String) -> QueryEngine.SortKey {
        switch s {
        case "path":  return .path
        case "size":  return .size
        case "mtime": return .mtime
        case "kind":  return .kind
        default:      return .name
        }
    }


    func rebuildIndex() {
        guard !scanning else { return }
        errorMessage = nil
        Task {
            do { try await index.rescanAll() }
            catch { errorMessage = error.localizedDescription }
        }
    }

    func applyRules(_ newRules: ExcludeRules) {
        guard !applyingRules else { return }
        applyingRules = true
        rulesApplyMessage = nil
        errorMessage = nil
        Task {
            defer { applyingRules = false }
            do {
                try await index.setRules(newRules)
                rules = await index.currentRules()
                scheduleSearch(background: true)
                rulesApplyMessage = "Exclusions applied."
                await refreshUnavailableFolders()
            } catch { errorMessage = error.localizedDescription }
        }
    }

    func refreshUnavailableFolders() async {
        guard !loadingUnavailable else { return }
        loadingUnavailable = true
        defer { loadingUnavailable = false }
        do {
            let folders = try await index.unavailableFolders()
            guard !Task.isCancelled else { return }
            unavailableFolders = folders
            unavailableError = nil
        } catch {
            if !Task.isCancelled { unavailableError = error.localizedDescription }
        }
    }

    func excludeUnavailableFolder(_ folder: UnavailableFolder) {
        applyRules(rules.addingFolders([folder.path]))
    }

    func retryIndex() {
        guard !retryingIndex else { return }
        errorMessage = nil
        if !started { bootstrap(); return }
        retryingIndex = true
        Task {
            defer { retryingIndex = false }
            do {
                try await index.retry()
                await refreshUnavailableFolders()
            } catch { errorMessage = error.localizedDescription }
        }
    }
}
