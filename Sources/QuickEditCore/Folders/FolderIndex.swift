import Foundation
import Synchronization

/// Every file under a folder, as relative paths for Quick Open and Find in Folder. Skips `.git`, and unless asked, hidden items
/// (names starting with a dot) and `.gitignore`d ones, without descending into skipped folders. Symbolic links to
/// files are listed; links to folders aren't followed. Build it off the main thread; `cancel()` (or cancelling the
/// surrounding task) stops it.
public final class FolderIndex: Sendable {
    public static let defaultLimit = 200_000

    public let root: URL
    public let includeHidden: Bool
    public let includeIgnored: Bool
    /// The most paths `build()` returns; a result of exactly `limit` paths may be truncated.
    public let limit: Int
    private let rules: IgnoreRules?
    private let cancelled = Atomic<Bool>(false)

    /// `rules` lets the index share the tree's cached `.gitignore` files; one is created when needed and nil.
    public init(
        root: URL, includeHidden: Bool = false, includeIgnored: Bool = false, limit: Int = FolderIndex.defaultLimit,
        rules: IgnoreRules? = nil
    ) {
        self.root = root.standardizedFileURL
        self.includeHidden = includeHidden
        self.includeIgnored = includeIgnored
        self.limit = max(0, limit)
        self.rules = includeIgnored ? nil : (rules ?? IgnoreRules(root: root))
    }

    public func cancel() {
        cancelled.store(true, ordering: .relaxed)
    }

    /// Relative paths (`/`-separated) of the files under `root`, in `walk` order. Throws `CancellationError` when
    /// cancelled.
    public func build() throws -> [String] {
        var results: [String] = []
        try walk { path in
            results.append(path)
            return results.count < limit
        }
        return results
    }

    /// Visits the files under `root` depth first, in path order: each folder's entries sorted by name (bytes of
    /// their UTF-8), a folder's contents right where its name sorts. `skipFolder` gets folders' relative paths and
    /// prunes them; `visit` returns false to stop. Unlike `build()`, there's no `limit`. Throws `CancellationError`.
    ///
    /// Folders are read (`readdir`, `.gitignore`, sorting) by `threads` worker threads, earliest in walk order first
    /// so they stay just ahead of the in-order visit on the calling thread: on huge trees the walk is bound by system calls, and
    /// one thread spent most of its time waiting on them.
    public func walk(
        threads: Int = min(8, max(2, ProcessInfo.processInfo.activeProcessorCount)),
        skipFolder: @escaping @Sendable (String) -> Bool = { _ in false }, _ visit: (String) throws -> Bool
    ) throws {
        if isCancelled { throw CancellationError() }
        let walker = ParallelWalker(index: self, skipFolder: skipFolder)
        defer { walker.stop() }
        walker.start(threads: threads)
        var stack: [(relative: String, entries: [ParallelWalker.Entry], next: Int)] = []
        guard let root = walker.listing("") else { throw CancellationError() }
        stack.append(("", root, 0))
        while !stack.isEmpty {
            let top = stack.count - 1
            guard stack[top].next < stack[top].entries.count else {
                stack.removeLast()
                continue
            }
            let entry = stack[top].entries[stack[top].next]
            stack[top].next += 1
            let relative = Self.join(stack[top].relative, entry.name)
            if entry.isFolder {
                if isCancelled { throw CancellationError() }
                guard let entries = walker.listing(relative) else { throw CancellationError() }
                stack.append((relative, entries, 0))
            } else if try !visit(relative) {
                return
            }
        }
    }

    /// Where `path` is, or would be inserted, in a list of relative paths in `walk` order (components compared by
    /// their UTF-8 bytes, a folder's contents right after its name), for updating an index without listing again.
    public static func position(of path: String, inWalkOrder paths: [String]) -> Int {
        func key(_ string: String) -> LazyMapSequence<String.UTF8View, UInt8> {
            string.utf8.lazy.map { $0 == UInt8(ascii: "/") ? 0 : $0 }
        }
        var low = 0, high = paths.count
        while low < high {
            let middle = (low + high) / 2
            if key(paths[middle]).lexicographicallyPrecedes(key(path)) { low = middle + 1 } else { high = middle }
        }
        return low
    }

    var isCancelled: Bool { cancelled.load(ordering: .relaxed) || Task.isCancelled }

    /// One folder's visible entries, sorted, with the `.gitignore` chain its subfolders inherit.
    func list(_ absolute: String, _ relative: String, parentChain: [GitIgnore], isRoot: Bool, skipFolder: (String) -> Bool)
        -> (entries: [ParallelWalker.Entry], chain: [GitIgnore])
    {
        let rootRelative = rules?.rootRelative ?? ""
        let raw = Self.readFolder(absolute).sorted { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }
        var chain = parentChain
        if let rules {
            let topRelative = Self.join(rootRelative, relative)
            if isRoot {
                chain = rules.chain(forFolder: topRelative)
            } else if let own = rules.gitIgnore(inFolder: topRelative, exists: raw.contains { $0.name == ".gitignore" }) {
                chain.insert(own, at: 0)
            }
        }
        var entries: [ParallelWalker.Entry] = []
        entries.reserveCapacity(raw.count)
        for entry in raw {
            if entry.name == ".git" { continue }
            if !includeHidden, entry.name.hasPrefix(".") { continue }
            let path = absolute == "/" ? "/" + entry.name : absolute + "/" + entry.name
            var kind = entry.kind
            if kind == .unknown || kind == .link { kind = Self.kind(of: path, followLinks: kind == .link) }
            let child = Self.join(relative, entry.name)
            if let rules {
                let isDirectory = entry.kind == .directory || (entry.kind == .unknown && kind == .directory)
                if rules.evaluate(Self.join(rootRelative, child), isDirectory: isDirectory, chain: chain) { continue }
            }
            switch kind {
            case .directory where entry.kind != .link:
                if !skipFolder(child) { entries.append(.init(name: entry.name, isFolder: true)) }
            case .file:
                entries.append(.init(name: entry.name, isFolder: false))
            default:
                break
            }
        }
        return (entries, chain)
    }

    // MARK: - Reading folders

    enum Kind { case file, directory, link, other, unknown }

    static func join(_ folder: String, _ name: String) -> String {
        folder.isEmpty ? name : name.isEmpty ? folder : folder + "/" + name
    }

    /// Names and types from `readdir`, without a `stat` per entry (unreadable folders read as empty).
    static func readFolder(_ path: String) -> [(name: String, kind: Kind)] {
        guard let directory = opendir(path) else { return [] }
        defer { closedir(directory) }
        var entries: [(name: String, kind: Kind)] = []
        while let entry = readdir(directory) {
            let length = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: &entry.pointee.d_name) { raw in
                String(decoding: UnsafeRawBufferPointer(rebasing: raw[0..<length]), as: UTF8.self)
            }
            if name == "." || name == ".." { continue }
            let kind: Kind = switch Int32(entry.pointee.d_type) {
            case DT_DIR: .directory
            case DT_REG: .file
            case DT_LNK: .link
            case DT_UNKNOWN: .unknown
            default: .other
            }
            entries.append((name, kind))
        }
        return entries
    }

    /// `stat` (following links) or `lstat` for entries whose type `readdir` didn't give.
    static func kind(of path: String, followLinks: Bool) -> Kind {
        var info = stat()
        let status = followLinks ? stat(path, &info) : lstat(path, &info)
        guard status == 0 else { return .other }
        switch info.st_mode & S_IFMT {
        case S_IFDIR: return .directory
        case S_IFREG: return .file
        case S_IFLNK: return .link
        default: return .other
        }
    }
}

/// Reads a tree's folders on several threads for `FolderIndex.walk`, which consumes the listings in order.
final class ParallelWalker: @unchecked Sendable {
    struct Entry: Sendable {
        let name: String
        let isFolder: Bool
    }

    private struct Work {
        let absolute: String
        let relative: String
        let chain: [GitIgnore]
        /// The relative path's UTF-8 with `/` as 0: byte order is the walk's order (a folder before its contents,
        /// siblings by name).
        let key: [UInt8]

        init(absolute: String, relative: String, chain: [GitIgnore]) {
            self.absolute = absolute
            self.relative = relative
            self.chain = chain
            key = relative.utf8.map { $0 == UInt8(ascii: "/") ? 0 : $0 }
        }
    }

    /// Pending folders, earliest in walk order first: workers read what the in-order visit needs next instead of
    /// wandering into later subtrees while it waits.
    private struct Heap {
        private var items: [Work] = []
        var isEmpty: Bool { items.isEmpty }

        private func less(_ a: Int, _ b: Int) -> Bool { items[a].key.lexicographicallyPrecedes(items[b].key) }

        mutating func push(_ work: Work) {
            items.append(work)
            var child = items.count - 1
            while child > 0 {
                let parent = (child - 1) / 2
                guard less(child, parent) else { break }
                items.swapAt(child, parent)
                child = parent
            }
        }

        mutating func pop() -> Work? {
            guard !items.isEmpty else { return nil }
            items.swapAt(0, items.count - 1)
            let top = items.removeLast()
            var parent = 0
            while true {
                let left = 2 * parent + 1, right = left + 1
                var smallest = parent
                if left < items.count, less(left, smallest) { smallest = left }
                if right < items.count, less(right, smallest) { smallest = right }
                guard smallest != parent else { break }
                items.swapAt(parent, smallest)
                parent = smallest
            }
            return top
        }
    }

    private let index: FolderIndex
    private let skipFolder: @Sendable (String) -> Bool
    // Guarded by `condition`.
    private let condition = NSCondition()
    private var work = Heap()
    private var listings: [String: [Entry]] = [:]
    private var busy = 0
    private var stopped = false
    private var threads = 0

    init(index: FolderIndex, skipFolder: @escaping @Sendable (String) -> Bool) {
        self.index = index
        self.skipFolder = skipFolder
    }

    func start(threads count: Int) {
        let rootPath = IgnoreRules.normalized(index.root.path)
        condition.lock()
        work.push(Work(absolute: rootPath, relative: "", chain: []))
        threads = count
        condition.unlock()
        for _ in 0..<count {
            let thread = Thread { [self] in run() }
            thread.qualityOfService = .userInitiated
            thread.start()
        }
    }

    /// Stops the workers and waits for them to finish (they hold `index`).
    func stop() {
        condition.lock()
        stopped = true
        condition.broadcast()
        while threads > 0 { condition.wait() }
        condition.unlock()
    }

    /// The entries of `relative`, waiting for a worker to read it; nil when stopped or cancelled.
    func listing(_ relative: String) -> [Entry]? {
        condition.lock()
        defer { condition.unlock() }
        while true {
            if let entries = listings.removeValue(forKey: relative) { return entries }
            if stopped || index.isCancelled { return nil }
            condition.wait()
        }
    }

    private func run() {
        condition.lock()
        while true {
            if stopped || index.isCancelled { break }
            guard let item = work.pop() else {
                if busy == 0 { break }  // nothing queued or being read: the tree is done
                condition.wait()
                continue
            }
            busy += 1
            condition.unlock()
            let result = index.list(item.absolute, item.relative, parentChain: item.chain, isRoot: item.relative.isEmpty, skipFolder: skipFolder)
            condition.lock()
            busy -= 1
            listings[item.relative] = result.entries
            for entry in result.entries where entry.isFolder {
                let absolute = item.absolute == "/" ? "/" + entry.name : item.absolute + "/" + entry.name
                work.push(Work(absolute: absolute, relative: FolderIndex.join(item.relative, entry.name), chain: result.chain))
            }
            condition.broadcast()
        }
        threads -= 1
        condition.broadcast()
        condition.unlock()
    }
}
