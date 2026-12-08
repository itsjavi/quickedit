import Foundation
import Synchronization
import Testing
@testable import QuickEditCore

@Suite struct SearchQueryTests {
    private func ranges(_ query: SearchQuery, _ text: String) throws -> [String] {
        try CompiledQuery(query).matches(in: text).map(\.text)
    }

    @Test func literalIsCaseInsensitiveByDefault() throws {
        #expect(try ranges(SearchQuery("foo"), "Foo foo FOO fo") == ["Foo", "foo", "FOO"])
        #expect(try ranges(SearchQuery("foo", matchCase: true), "Foo foo FOO") == ["foo"])
        // Literal: regex characters mean themselves.
        #expect(try ranges(SearchQuery("a.b(c)"), "a.b(c) axb(c)") == ["a.b(c)"])
    }

    @Test func wholeWord() throws {
        let query = SearchQuery("id", wholeWord: true)
        #expect(try ranges(query, "id idx _id id_ (id) id") == ["id", "id", "id"])
        // A match starting or ending with punctuation needs no boundary on that side.
        #expect(try ranges(SearchQuery("-x", wholeWord: true), "a-x a-xy") == ["-x"])
        #expect(try ranges(SearchQuery("café", wholeWord: true), "café cafés") == ["café"])
    }

    @Test func regex() throws {
        #expect(try ranges(SearchQuery("fo+", isRegex: true), "f fo foo") == ["fo", "foo"])
        #expect(try ranges(SearchQuery("^let", isRegex: true), "let a\n  let b\nlet c") == ["let", "let"])
        #expect(try ranges(SearchQuery("x*", isRegex: true), "abc") == [])  // zero-length matches are skipped
        #expect(throws: SearchQueryError.self) { try CompiledQuery(SearchQuery("(a", isRegex: true)) }
        #expect(throws: SearchQueryError.empty) { try CompiledQuery(SearchQuery("")) }
        let groups = try CompiledQuery(SearchQuery("(\\w+)=(\\d+)?", isRegex: true)).matches(in: "a=1 b=").map(\.groups)
        #expect(groups == [["a", "1"], ["b", nil]])
    }

    @Test func linesColumnsAndPreviews() throws {
        let text = "one\r\n  two needle\rthree\nfour needle needle"
        let matches = try CompiledQuery(SearchQuery("needle")).matches(in: text)
        #expect(matches.map(\.line) == [2, 4, 4])
        #expect(matches.map(\.column) == [7, 6, 13])
        #expect(matches[0].preview == "two needle")
        #expect(matches[0].previewRange == NSRange(location: 4, length: 6))
        #expect((text as NSString).substring(with: matches[2].range) == "needle")
        // Emoji before the match: UTF-16 offsets.
        let emoji = try CompiledQuery(SearchQuery("x")).matches(in: "👍x")
        #expect(emoji.first?.range == NSRange(location: 2, length: 1))
    }

    @Test func longLinesAreCutAroundTheMatch() throws {
        let line = String(repeating: "a", count: 10_000) + "needle" + String(repeating: "b", count: 10_000)
        let match = try #require(CompiledQuery(SearchQuery("needle")).matches(in: line).first)
        #expect(match.preview.hasPrefix("…"))
        #expect(match.preview.hasSuffix("…"))
        #expect(match.preview.count < 300)
        #expect((match.preview as NSString).substring(with: match.previewRange) == "needle")
    }

    @Test func prefilterNeverHidesMatches() throws {
        let cases: [(SearchQuery, String)] = [
            (SearchQuery("NEEDLE"), "a needle here"),
            (SearchQuery("Needle", matchCase: true), "xNeedle"),
            (SearchQuery("ñandú"), "el Ñandú"),
            (SearchQuery("日本", matchCase: true), "これは日本語"),
            (SearchQuery("foo\\d+bar", isRegex: true), "foo12bar"),
            (SearchQuery("colou?r", isRegex: true), "color"),
            (SearchQuery("ab*c", isRegex: true), "ac"),
            (SearchQuery("x\\.y", isRegex: true), "x.y"),
            (SearchQuery("[A-Z]oo", isRegex: true), "Zoo"),
            (SearchQuery("a{2}b", isRegex: true), "aab"),
        ]
        for (query, text) in cases {
            let compiled = try CompiledQuery(query)
            let bytes = Array(text.utf8)
            let passes = bytes.withUnsafeBytes { compiled.mayMatch($0) }
            #expect(passes, "prefilter rejected \(query.pattern) in \(text)")
            #expect(!compiled.matches(in: text).isEmpty, "\(query.pattern) in \(text)")
        }
        let rejected = try CompiledQuery(SearchQuery("needle"))
        #expect(!Array("hay stack".utf8).withUnsafeBytes { rejected.mayMatch($0) })
    }

    @Test func requiredLiteralOfRegex() {
        #expect(CompiledQuery.requiredLiteral(ofRegex: "foo\\(.*\\)") == "foo(")
        #expect(CompiledQuery.requiredLiteral(ofRegex: "colou?r") == "colo")
        #expect(CompiledQuery.requiredLiteral(ofRegex: "a|b") == nil)
        #expect(CompiledQuery.requiredLiteral(ofRegex: "(?i)abc") == nil)
        #expect(CompiledQuery.requiredLiteral(ofRegex: "\\x41bc") == nil)
        #expect(CompiledQuery.requiredLiteral(ofRegex: "[abc]+defg") == "defg")
        #expect(CompiledQuery.requiredLiteral(ofRegex: "\\d+") == nil)
    }

    @Test func bytePatternFindsAnchorsEverywhere() {
        for caseFold in [false, true] {
            let pattern = BytePattern(Array("qux".utf8), caseFold: caseFold)
            for text in ["qux", "aqux", "quxa", "xxxxqux", "QUX qux"] {
                #expect(Array(text.utf8).withUnsafeBytes { pattern.occurs(in: $0) })
            }
            #expect(!Array("qu xqu".utf8).withUnsafeBytes { pattern.occurs(in: $0) })
            #expect(caseFold == Array("QuX".utf8).withUnsafeBytes { pattern.occurs(in: $0) })
        }
    }

    @Test func globs() throws {
        let query = try CompiledQuery(SearchQuery("x", include: "*.ts, src/**/*.{swift,m}", exclude: "node_modules, ./dist/"))
        #expect(query.searches("a/b/c.ts"))
        #expect(query.searches("src/deep/x.swift"))
        #expect(query.searches("src/x.m"))
        #expect(!query.searches("lib/x.swift"))
        #expect(!query.searches("a/node_modules/b.ts"))
        #expect(!query.searches("dist/a.ts"))
        #expect(query.searches("src/dist/a.ts"))
        #expect(query.skipsFolder("pkg/node_modules"))
        #expect(!query.skipsFolder("src"))
        let folderInclude = try CompiledQuery(SearchQuery("x", include: "Sources"))
        #expect(folderInclude.searches("Sources/App/main.swift"))
        #expect(!folderInclude.searches("Tests/main.swift"))
        #expect(try CompiledQuery(SearchQuery("x", include: "*.TS")).searches("a.ts"))
    }
}

@Suite struct ReplacementTests {
    @Test func templates() {
        #expect(SearchReplacement.expand("$1-$0 $$1 \\n\\t\\\\", match: "a=b", groups: ["a"], isRegex: true) == "a-a=b $1 \n\t\\")
        #expect(SearchReplacement.expand("$2", match: "x", groups: ["a"], isRegex: true) == "")
        #expect(SearchReplacement.expand("$12", match: "x", groups: ["a"], isRegex: true) == "a2")
        // Literal searches insert the replacement as typed.
        #expect(SearchReplacement.expand("$1\\n", match: "x", groups: [], isRegex: false) == "$1\\n")
    }

    @Test func editsRefuseStaleRanges() throws {
        let query = try CompiledQuery(SearchQuery("(\\w+)@", isRegex: true))
        let text = "a@ bb@ c@"
        let all = try #require(SearchReplacement.edits(for: query, in: text, replacing: nil, with: "<$1>"))
        #expect(SearchReplacement.apply(all, to: text) == "<a> <bb> <c>")
        let some = try #require(SearchReplacement.edits(for: query, in: text, replacing: [NSRange(location: 3, length: 3)], with: "X"))
        #expect(SearchReplacement.apply(some, to: text) == "a@ X c@")
        // The text moved: the range no longer holds a match.
        #expect(SearchReplacement.edits(for: query, in: "zz" + text, replacing: [NSRange(location: 3, length: 3)], with: "X") == nil)
    }
}

@Suite struct FolderSearchTests {
    private func run(_ search: FolderSearch) -> (files: [FolderSearch.FileResult], last: FolderSearch.Progress, reports: Int) {
        let collected = Mutex<([FolderSearch.FileResult], FolderSearch.Progress, Int)>(([], FolderSearch.Progress(), 0))
        search.run { progress in
            collected.withLock {
                $0.0.append(contentsOf: progress.newFiles)
                $0.1 = progress
                $0.2 += 1
            }
        }
        return collected.withLock { ($0.0, $0.1, $0.2) }
    }

    private func makeTree() throws -> TempTree {
        let tree = try TempTree()
        try tree.file(".gitignore", "build/\n")
        try tree.file("a.txt", "needle one\n")
        try tree.file("b/c.swift", "let needle = 1\nneedle()\n")
        try tree.file("b/d.swift", "nothing\n")
        try tree.file("build/out.txt", "needle ignored\n")
        try tree.file(".hidden/x.txt", "needle hidden\n")
        try Data([0x00, 0x01, 0x02] + Array("needle".utf8)).write(to: tree.url("bin.dat"))
        // UTF-16 LE with BOM, and Latin-1 (ñ is 0xF1).
        try (Data([0xFF, 0xFE]) + "x needle".data(using: .utf16LittleEndian)!).write(to: tree.url("utf16.txt"))
        try Data([0x6E, 0x65, 0x65, 0x64, 0x6C, 0x65, 0x20, 0xF1]).write(to: tree.url("latin1.txt"))
        try tree.file("z.txt", "needle last")
        return tree
    }

    @Test func searchesLikeQuickOpenInPathOrder() throws {
        let tree = try makeTree()
        defer { tree.remove() }
        let index = FolderIndex(root: tree.root)
        let search = FolderSearch(query: try CompiledQuery(SearchQuery("NEEDLE")), root: tree.root, source: .walk(index))
        let result = run(search)
        #expect(result.files.map(\.path) == ["a.txt", "b/c.swift", "latin1.txt", "utf16.txt", "z.txt"])
        #expect(result.files[1].matches.map(\.line) == [1, 2])
        #expect(result.last.isFinished)
        #expect(result.last.matchCount == 6)
        #expect(result.last.fileCount == 5)
        #expect(result.last.skippedBinaryFiles == 1)
        #expect(result.files.allSatisfy { $0.stamp != nil && $0.isExact })
        // The same from a list of paths (Quick Open's index).
        let listed = run(FolderSearch(query: try CompiledQuery(SearchQuery("needle")), root: tree.root, source: .paths(try index.build())))
        #expect(listed.files.map(\.path) == result.files.map(\.path))
    }

    @Test func openDocumentTextWins() throws {
        let tree = try makeTree()
        defer { tree.remove() }
        let search = FolderSearch(
            query: try CompiledQuery(SearchQuery("needle")), root: tree.root, source: .walk(FolderIndex(root: tree.root)),
            texts: ["b/d.swift": "unsaved needle", "a.txt": "gone"])
        let files = run(search).files
        #expect(files.map(\.path) == ["b/c.swift", "b/d.swift", "latin1.txt", "utf16.txt", "z.txt"])
        #expect(files[1].fromOpenDocument)
    }

    @Test func stopsAtTheMatchLimitInOrder() throws {
        let tree = try TempTree()
        defer { tree.remove() }
        for index in 0..<200 { try tree.file(String(format: "f%03d.txt", index), String(repeating: "hit\n", count: 10)) }
        var limits = FolderSearch.Limits()
        limits.maxMatches = 95
        let result = run(FolderSearch(query: try CompiledQuery(SearchQuery("hit")), root: tree.root, source: .walk(FolderIndex(root: tree.root)), limits: limits))
        #expect(result.last.isTruncated)
        #expect(result.last.matchCount == 95)
        #expect(result.files.map(\.path) == (0..<10).map { String(format: "f%03d.txt", $0) })
        #expect(result.files.last?.matches.count == 5)
    }

    @Test func cancelling() throws {
        let tree = try makeTree()
        defer { tree.remove() }
        let search = FolderSearch(query: try CompiledQuery(SearchQuery("needle")), root: tree.root, source: .walk(FolderIndex(root: tree.root)))
        search.cancel()
        let result = run(search)
        #expect(result.last.isFinished)
        #expect(result.files.isEmpty)
    }

    @Test func skipsLargeFilesAndExcludedFolders() throws {
        let tree = try makeTree()
        defer { tree.remove() }
        var limits = FolderSearch.Limits()
        limits.maxFileSize = 12
        let query = try CompiledQuery(SearchQuery("needle", exclude: "b"))
        let result = run(FolderSearch(query: query, root: tree.root, source: .walk(FolderIndex(root: tree.root)), limits: limits))
        #expect(result.files.map(\.path) == ["a.txt", "latin1.txt", "z.txt"])
        #expect(result.last.skippedLargeFiles == 1)
    }
}

@Suite struct WalkOrderTests {
    @Test func positionsMatchTheWalk() throws {
        let tree = try TempTree()
        defer { tree.remove() }
        for path in ["a-b.txt", "a/x.txt", "a/b/c.txt", "B.txt", "a.txt", "z/z.txt"] { try tree.file(path, "") }
        let full = try FolderIndex(root: tree.root).build()
        #expect(full == ["B.txt", "a/b/c.txt", "a/x.txt", "a-b.txt", "a.txt", "z/z.txt"])
        for (index, path) in full.enumerated() {
            var without = full
            without.remove(at: index)
            #expect(FolderIndex.position(of: path, inWalkOrder: without) == index, "\(path)")
        }
    }
}
