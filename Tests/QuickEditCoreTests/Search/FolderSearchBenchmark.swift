import Foundation
import Synchronization
import Testing
@testable import QuickEditCore

/// Opt-in numbers for huge folders (decision-9, TASK-52/55): point `QUICKEDIT_BENCH_FOLDER` at a big tree and run
/// `QUICKEDIT_BENCH_FOLDER=/path swift test -c release --filter FolderSearchBenchmark`. Prints timings; no budgets.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["QUICKEDIT_BENCH_FOLDER"] != nil))
struct FolderSearchBenchmark {
    let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["QUICKEDIT_BENCH_FOLDER"] ?? "/")

    private func measure(_ label: String, _ query: SearchQuery, source: FolderSearch.Source) throws {
        let first = Mutex<Duration?>(nil)
        let final = Mutex(FolderSearch.Progress())
        let reports = Atomic(0)
        let search = FolderSearch(query: try CompiledQuery(query), root: root, source: source)
        let start = ContinuousClock.now
        search.run { progress in
            reports.add(1, ordering: .relaxed)
            if !progress.newFiles.isEmpty { first.withLock { if $0 == nil { $0 = ContinuousClock.now - start } } }
            final.withLock { $0 = progress }
        }
        let total = ContinuousClock.now - start
        let progress = final.withLock { $0 }
        let firstResult = first.withLock { $0 }.map { "\($0)" } ?? "-"
        print("""
            [bench] \(label): total \(total), first result \(firstResult), searched \(progress.searchedFiles) files, \
            \(progress.matchCount) matches in \(progress.fileCount) files\(progress.isTruncated ? " (truncated)" : ""), \
            binary \(progress.skippedBinaryFiles), large \(progress.skippedLargeFiles), \(reports.load(ordering: .relaxed)) reports
            """)
    }

    @Test func folderIndexAndQuickOpen() throws {
        var start = ContinuousClock.now
        let paths = try FolderIndex(root: root, limit: .max).build()
        print("[bench] FolderIndex.build: \(ContinuousClock.now - start), \(paths.count) files")
        for query in ["fsv", "folderindex", "pkg3/Sources/QuickEdit/Folders/QuickOpen", "x"] {
            start = ContinuousClock.now
            let matches = FuzzyMatcher.match(query, in: paths, limit: 60)
            print("[bench] FuzzyMatcher \"\(query)\" over \(paths.count): \(ContinuousClock.now - start), best \(matches.first?.path ?? "-")")
        }
    }

    @Test func searches() throws {
        let walk = { FolderSearch.Source.walk(FolderIndex(root: root)) }
        try measure("walk literal, no match", SearchQuery("zqxjv_never_there"), source: walk())
        try measure("walk literal, no match (warm)", SearchQuery("zqxjv_never_there"), source: walk())
        try measure("walk literal rare", SearchQuery("withFileIndex"), source: walk())
        try measure("walk literal common (cap)", SearchQuery("func"), source: walk())
        try measure("walk case-sensitive", SearchQuery("FolderSearch", matchCase: true), source: walk())
        try measure("walk whole word", SearchQuery("index", wholeWord: true), source: walk())
        try measure("walk regex with literal", SearchQuery("withFile\\w+\\(", isRegex: true), source: walk())
        try measure("walk regex without literal", SearchQuery("\\bz[aeiou]{3}\\b", isRegex: true), source: walk())
        try measure("walk include *.md", SearchQuery("folder", include: "*.md"), source: walk())
        let paths = try FolderIndex(root: root, limit: .max).build()
        try measure("indexed literal, no match", SearchQuery("zqxjv_never_there"), source: .paths(paths))
        try measure("indexed literal rare", SearchQuery("withFileIndex"), source: .paths(paths))
    }
}
