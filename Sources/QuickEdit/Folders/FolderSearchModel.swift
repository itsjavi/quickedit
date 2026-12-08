import AppKit
import QuickEditCore

extension Notification.Name {
    /// Posted by a `FolderSearchModel` when its results, status or query changed; `userInfo[change]` says how.
    static let folderSearchDidChange = Notification.Name("QuickEditFolderSearchDidChange")
    /// Posted by a `FolderModel` when its sidebar switches between Files and Search.
    static let folderSidebarModeDidChange = Notification.Name("QuickEditFolderSidebarModeDidChange")
}

/// What the folder sidebar shows; shared by every tab of the folder.
enum FolderSidebarMode: String {
    case files, search
}

/// One file's results in Find in Folder.
struct FolderSearchFile {
    let path: String
    var matches: [SearchMatch]
    let fromOpenDocument: Bool
    let stamp: FileStamp?
    let isExact: Bool
    var isCollapsed = false

    var name: String { (path as NSString).lastPathComponent }
    var folder: String { (path as NSString).deletingLastPathComponent }
}

/// Find in Folder's state for one folder (decision-9): the query and its options, the results streaming in, the
/// selected result and the status line. Every tab of the folder shows it; the search runs off the main thread.
final class FolderSearchModel {
    enum Change {
        /// Files were appended to `files` from this index.
        case appended(Int)
        /// `files` changed in another way (new search, dismissed, replaced, collapsed).
        case reset
        /// Only the status line (counts, searching, error).
        case status
        /// The query fields changed (in another tab, or from a hook).
        case query
        /// The selected result changed.
        case selection
    }

    static let changeKey = "change"

    enum Status: Equatable {
        case idle
        case searching
        case finished
        case invalid(String)
    }

    unowned let folder: FolderModel

    // Query
    var pattern = ""
    var isRegex = false
    var matchCase = false
    var wholeWord = false
    var include = ""
    var exclude = ""
    var replacement = ""
    var showsReplace = false
    var showsFilters = false

    // Results
    private(set) var files: [FolderSearchFile] = []
    private(set) var status = Status.idle
    private(set) var progress = FolderSearch.Progress()
    /// The query the results are for.
    private(set) var resultsQuery: CompiledQuery?
    /// The selected result: a file, or a match in it.
    var selection: (file: Int, match: Int?)?

    /// What the last replace wrote, for Undo Replace (until the next search).
    var lastReplace: [ReplaceRecord]?
    /// The last replace's outcome, shown in the status line until the next search.
    var replaceSummary: String?

    private var search: FolderSearch?
    private var generation = 0
    private var debounce: DispatchWorkItem?

    init(folder: FolderModel) {
        self.folder = folder
    }

    var matchCount: Int { files.reduce(0) { $0 + $1.matches.count } }

    var query: SearchQuery {
        SearchQuery(pattern, isRegex: isRegex, matchCase: matchCase, wholeWord: wholeWord, include: include, exclude: exclude)
    }

    private func post(_ change: Change) {
        NotificationCenter.default.post(name: .folderSearchDidChange, object: self, userInfo: [Self.changeKey: change])
    }

    func postReset() { post(.reset) }
    func postStatus() { post(.status) }

    /// Removes matches (by file and match index) from the results, and files left without any.
    func removeMatches(_ removed: [Int: Set<Int>]) {
        guard !removed.isEmpty else { return }
        for (file, matches) in removed.sorted(by: { $0.key > $1.key }) {
            files[file].matches = files[file].matches.enumerated().filter { !matches.contains($0.offset) }.map(\.element)
            if files[file].matches.isEmpty { files.remove(at: file) }
        }
        selection = nil
    }

    /// The query fields changed in one sidebar: the others show them.
    func queryDidChange(from source: AnyObject?) {
        NotificationCenter.default.post(name: .folderSearchDidChange, object: self, userInfo: [Self.changeKey: Change.query, "source": source as Any])
    }

    // MARK: Searching

    /// Searches after a short pause in typing (VS Code searches as you type, too).
    func scheduleSearch() {
        debounce?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.searchNow() }
        debounce = item
        DispatchQueue.main.asyncAfter(deadline: .now() + (pattern.count < 3 ? 0.35 : 0.2), execute: item)
    }

    func searchNow() {
        debounce?.cancel()
        debounce = nil
        cancel()
        generation += 1
        lastReplace = nil
        replaceSummary = nil
        files = []
        selection = nil
        progress = FolderSearch.Progress()
        resultsQuery = nil
        guard !pattern.isEmpty else {
            status = .idle
            post(.reset)
            return
        }
        let compiled: CompiledQuery
        do {
            compiled = try CompiledQuery(query)
        } catch {
            status = .invalid(error.localizedDescription)
            post(.reset)
            return
        }
        resultsQuery = compiled
        status = .searching
        post(.reset)

        let source: FolderSearch.Source
        if let index = folder.cachedFileIndex {
            source = .paths(index)
        } else {
            let shows = folder.showsHiddenAndIgnored
            source = .walk(FolderIndex(root: folder.root, includeHidden: shows, includeIgnored: shows, rules: folder.rules))
        }
        let search = FolderSearch(query: compiled, root: folder.root, source: source, texts: openDocumentTexts())
        self.search = search
        let generation = generation
        Thread.detachNewThread {
            search.run { progress in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { [weak self] in self?.apply(progress, generation: generation) }
                }
            }
        }
    }

    /// Unsaved text of the folder's open documents, searched instead of the files.
    private func openDocumentTexts() -> [String: String] {
        var texts: [String: String] = [:]
        for case let document as TextDocument in NSDocumentController.shared.documents where document.isDocumentEdited {
            guard let url = document.fileURL, folder.contains(url) else { continue }
            texts[folder.relativePath(of: url)] = String(document.textStorage.string)
        }
        return texts
    }

    private func apply(_ update: FolderSearch.Progress, generation: Int) {
        guard generation == self.generation else { return }
        let start = files.count
        for file in update.newFiles {
            files.append(FolderSearchFile(path: file.path, matches: file.matches, fromOpenDocument: file.fromOpenDocument, stamp: file.stamp, isExact: file.isExact))
        }
        progress = update
        if update.isFinished {
            status = .finished
            search = nil
        }
        if files.count > start {
            post(.appended(start))
        } else {
            post(.status)
        }
    }

    func cancel() {
        search?.cancel()
        search = nil
        if status == .searching { status = .finished }
    }

    /// Clears the query and the results.
    func clear() {
        pattern = ""
        replacement = ""
        searchNow()
        queryDidChange(from: nil)
    }

    // MARK: Results

    func setCollapsed(_ collapsed: Bool, file: Int) {
        guard files.indices.contains(file), files[file].isCollapsed != collapsed else { return }
        files[file].isCollapsed = collapsed
        if collapsed, let selection, selection.file == file, selection.match != nil { self.selection = (file, nil) }
        post(.reset)
    }

    func setAllCollapsed(_ collapsed: Bool) {
        for index in files.indices { files[index].isCollapsed = collapsed }
        if collapsed, let selection { self.selection = (selection.file, nil) }
        post(.reset)
    }

    var allCollapsed: Bool { !files.isEmpty && files.allSatisfy(\.isCollapsed) }

    /// Removes a match, or a whole file, from the results (Delete, or Dismiss in the context menu).
    func dismiss(file: Int, match: Int?) {
        guard files.indices.contains(file) else { return }
        if let match, files[file].matches.indices.contains(match), files[file].matches.count > 1 {
            files[file].matches.remove(at: match)
            selection = (file, min(match, files[file].matches.count - 1))
        } else {
            files.remove(at: file)
            selection = files.isEmpty ? nil : (min(file, files.count - 1), nil)
        }
        post(.reset)
    }

    func select(file: Int, match: Int?) {
        selection = (file, match)
        post(.selection)
    }

    // MARK: Opening results

    /// Opens a result's file as a tab of the folder with the match selected and flashed. `focusEditor: false` keeps
    /// the keyboard in the results (stepping through them).
    func open(file index: Int, match: Int?, focusEditor: Bool = true) {
        guard files.indices.contains(index) else { return }
        let file = files[index]
        let found = match.flatMap { file.matches.indices.contains($0) ? file.matches[$0] : nil }
        selection = (index, match)
        post(.selection)
        let url = folder.root.appendingPathComponent(file.path)
        let window = NSApp.keyWindow
        let firstResponder = window?.firstResponder
        FolderOpener.open(url, in: folder) { document in
            guard let editor = (document as? TextDocument)?.editor else { return }
            if let found { editor.revealSearchMatch(found) }
            if focusEditor {
                editor.view.window?.makeFirstResponder(editor.textView)
            } else if let responder = firstResponder as? NSView, responder.window === editor.view.window {
                editor.view.window?.makeFirstResponder(responder)
            }
        }
    }

    /// The next (or previous) match after the selection, wrapping around (F4 / ⇧F4, like VS Code).
    func step(by offset: Int) {
        let flat = files.indices.flatMap { file in files[file].matches.indices.map { (file, $0) } }
        guard !flat.isEmpty else { return }
        var position: Int
        if let selection, let current = flat.firstIndex(where: { $0.0 == selection.file && $0.1 == (selection.match ?? -1) }) {
            position = current + offset
        } else if let selection {
            // A file is selected: its first match (forward) or the last match before it (backward).
            position = offset > 0
                ? (flat.firstIndex { $0.0 >= selection.file } ?? 0)
                : ((flat.lastIndex { $0.0 < selection.file }) ?? flat.count - 1)
        } else {
            position = offset > 0 ? 0 : flat.count - 1
        }
        position = (position % flat.count + flat.count) % flat.count
        let (file, match) = flat[position]
        if files[file].isCollapsed { setCollapsed(false, file: file) }
        open(file: file, match: match, focusEditor: false)
    }

    // MARK: Status

    /// The line under the fields: progress, totals, or why there's nothing.
    var statusText: String {
        let results = resultsText
        guard let replaceSummary else { return results }
        return results.isEmpty || files.isEmpty ? replaceSummary : replaceSummary + " " + results
    }

    private var resultsText: String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        func number(_ value: Int) -> String { formatter.string(from: NSNumber(value: value)) ?? "\(value)" }
        switch status {
        case .idle:
            return ""
        case .invalid(let message):
            return message
        case .searching:
            let found = matchCount
            let searched = "Searching \(number(progress.searchedFiles)) files…"
            return found == 0 ? searched : "\(number(found)) \(found == 1 ? "result" : "results") in \(number(files.count)) \(files.count == 1 ? "file" : "files") · \(searched)"
        case .finished:
            let found = matchCount
            if files.isEmpty {
                return folder.showsHiddenAndIgnored ? "No results." : "No results. Hidden and ignored files aren't searched."
            }
            var text = "\(number(found)) \(found == 1 ? "result" : "results") in \(number(files.count)) \(files.count == 1 ? "file" : "files")"
            if progress.isTruncated { text += ". Showing the first \(number(found)): refine the search to see more." }
            return text
        }
    }

    /// Files the search left out, for the status line's tooltip.
    var skippedText: String? {
        var parts: [String] = []
        if progress.skippedLargeFiles > 0 { parts.append("\(progress.skippedLargeFiles) files over 16 MB") }
        if progress.skippedBinaryFiles > 0 { parts.append("\(progress.skippedBinaryFiles) binary files") }
        return parts.isEmpty ? nil : "Skipped " + parts.joined(separator: " and ") + "."
    }
}
