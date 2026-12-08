import AppKit
import QuickEditCore

/// Replace in Folder (decision-9, decision-3): open documents are edited in their windows as one undoable change;
/// closed files are rewritten in their own encoding (BOM, line endings and every byte outside the matches kept) with
/// their permissions, but only when they're unchanged since the search. Undo Replace puts back what was written while
/// nothing has changed it since.
extension FolderSearchModel {
    struct ReplaceRecord {
        let path: String
        /// Closed files: the bytes before and after.
        var original: Data?
        var written: Data?
        /// Open documents: the text before and after.
        weak var document: TextDocument?
        var textBefore: String?
        var textAfter: String?
    }

    struct ReplaceOutcome {
        var replaced = 0
        var files = 0
        var stale: [String] = []
        var failed: [String] = []
        var records: [ReplaceRecord] = []
    }

    /// Replace All: asks first (the Test build's hooks pass `confirmed`), then replaces every listed match.
    func replaceAll(window: NSWindow?, confirmed: Bool = false) {
        guard resultsQuery != nil, status != .searching, !files.isEmpty else { return }
        let count = matchCount, fileCount = files.count
        if !confirmed {
            let alert = NSAlert()
            let shown = replacement.isEmpty ? "nothing (deleting them)" : "“\(replacement)”"
            alert.messageText = "Replace \(count) \(count == 1 ? "occurrence" : "occurrences") in \(fileCount) \(fileCount == 1 ? "file" : "files") with \(shown)?"
            alert.informativeText = "Open files change in their windows, where Undo works. The others are saved now; Undo Replace in the search results puts them back."
            alert.addButton(withTitle: "Replace")
            alert.addButton(withTitle: "Cancel")
            Dialogs.show(alert, for: window) { [weak self] response in
                guard response == .alertFirstButtonReturn, let self else { return }
                performReplace(files.indices.map { ($0, nil) })
            }
            return
        }
        performReplace(files.indices.map { ($0, nil) })
    }

    /// Replaces one match, or one file's matches (`match == nil`), from the context menu; no confirmation, like
    /// VS Code's inline replace buttons.
    func replace(file: Int, match: Int?, window: NSWindow?) {
        guard resultsQuery != nil, files.indices.contains(file) else { return }
        performReplace([(file, match.map { [$0] })])
    }

    /// `targets`: file indices with the match indices to replace (nil: all of the file's).
    private func performReplace(_ targets: [(file: Int, matches: [Int]?)]) {
        guard let query = resultsQuery else { return }
        cancel()
        var outcome = ReplaceOutcome()
        var replacedMatches: [Int: Set<Int>] = [:]
        for (index, matchIndices) in targets {
            let file = files[index]
            let chosen = matchIndices ?? Array(file.matches.indices)
            let ranges = Set(chosen.map { file.matches[$0].range })
            if replaceIn(file, ranges: ranges, query: query, outcome: &outcome) {
                replacedMatches[index] = Set(chosen)
                outcome.replaced += chosen.count
                outcome.files += 1
            }
        }
        // Replaced matches leave the list; files with none left go too.
        removeMatches(replacedMatches)
        if !outcome.records.isEmpty { lastReplace = outcome.records }
        replaceSummary = summary(of: outcome)
        postReset()
    }

    /// Replaces `ranges` in one file. False when it was skipped (recorded in `outcome`).
    private func replaceIn(_ file: FolderSearchFile, ranges: Set<NSRange>, query: CompiledQuery, outcome: inout ReplaceOutcome) -> Bool {
        let url = folder.root.appendingPathComponent(file.path)
        if let document = NSDocumentController.shared.document(for: url) as? TextDocument {
            guard document.state.readOnlyReason == nil, let editor = document.editor else {
                outcome.failed.append(file.path)
                return false
            }
            let before = String(document.textStorage.string)
            guard let edits = SearchReplacement.edits(for: query, in: before, replacing: ranges, with: replacement) else {
                outcome.stale.append(file.path)
                return false
            }
            editor.applyReplacements(edits, actionName: "Replace in Folder")
            outcome.records.append(ReplaceRecord(path: file.path, document: document, textBefore: before, textAfter: String(document.textStorage.string)))
            return true
        }
        // A closed file: only when it's exactly what was searched.
        guard !file.fromOpenDocument, file.isExact, let stamp = file.stamp, FileStamp.of(url.path) == stamp else {
            outcome.stale.append(file.path)
            return false
        }
        do {
            let data = try Data(contentsOf: url)
            let decoded = try TextCodec.decode(data)
            guard decoded.isExact else { throw CocoaError(.fileReadInapplicableStringEncoding) }
            guard let edits = SearchReplacement.edits(for: query, in: decoded.text, replacing: ranges, with: replacement) else {
                outcome.stale.append(file.path)
                return false
            }
            let written = try TextCodec.encode(SearchReplacement.apply(edits, to: decoded.text), as: decoded.encoding)
            try Self.write(written, to: url)
            outcome.records.append(ReplaceRecord(path: file.path, original: data, written: written))
            return true
        } catch {
            outcome.failed.append(file.path)
            return false
        }
    }

    /// Writes through a temporary file and `replaceItemAt`, which keeps the original's permissions and creation
    /// date; links are followed, so the file they point to changes, not the link.
    static func write(_ data: Data, to url: URL) throws {
        let target = url.resolvingSymlinksInPath()
        let temporary = target.deletingLastPathComponent().appendingPathComponent(".\(target.lastPathComponent).quickedit-\(UUID().uuidString.prefix(8))")
        try data.write(to: temporary)
        do {
            _ = try FileManager.default.replaceItemAt(target, withItemAt: temporary)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }

    private func summary(of outcome: ReplaceOutcome) -> String {
        var parts: [String] = []
        if outcome.replaced > 0 {
            parts.append("Replaced \(outcome.replaced) \(outcome.replaced == 1 ? "occurrence" : "occurrences") in \(outcome.files) \(outcome.files == 1 ? "file" : "files").")
        }
        if !outcome.stale.isEmpty {
            parts.append("\(outcome.stale.count) changed since the search and \(outcome.stale.count == 1 ? "was" : "were") left alone: search again.")
        }
        if !outcome.failed.isEmpty {
            parts.append("\(outcome.failed.count) couldn't be changed (read-only, or not in an exact encoding).")
        }
        return parts.joined(separator: " ")
    }

    /// Undo Replace: puts back each file the last replace wrote, unless something changed it since.
    func undoReplace() {
        guard let records = lastReplace else { return }
        var restored = 0, skipped = 0
        for record in records {
            if let document = record.document, let before = record.textBefore {
                guard String(document.textStorage.string) == record.textAfter, let editor = document.editor else { skipped += 1; continue }
                editor.applyReplacements([SearchReplacement.Edit(range: NSRange(location: 0, length: document.textStorage.length), replacement: before)], actionName: "Undo Replace in Folder")
                restored += 1
            } else if let original = record.original {
                let url = folder.root.appendingPathComponent(record.path)
                guard (try? Data(contentsOf: url)) == record.written, (try? Self.write(original, to: url)) != nil else { skipped += 1; continue }
                restored += 1
            }
        }
        lastReplace = nil
        searchNow()
        replaceSummary = "Put back \(restored) \(restored == 1 ? "file" : "files")." + (skipped > 0 ? " \(skipped) changed since and \(skipped == 1 ? "was" : "were") left alone." : "")
        postStatus()
    }
}
