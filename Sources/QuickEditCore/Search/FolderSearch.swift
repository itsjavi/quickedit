import Foundation
import Synchronization

/// Find in Folder's engine (decision-9). One thread lists the files (walking the folder, or from Quick Open's index)
/// while worker threads search them; results come back in path order, appended in batches, so a list showing them
/// never jumps. Files are read with plain `read(2)` into a buffer per worker and ruled out from their bytes before
/// any decoding; the rest are decoded like the editor decodes them (`TextCodec`). Binary files and files over
/// `Limits.maxFileSize` are skipped and counted. `run` blocks: call it off the main thread.
public final class FolderSearch: Sendable {
    public struct Limits: Sendable {
        public var maxMatches = 20_000
        public var maxFileSize = 16 << 20
        public var workers = min(max(2, ProcessInfo.processInfo.activeProcessorCount), 12)

        public init() {}
    }

    public enum Source: Sendable {
        /// Relative paths, in the order to report them (Quick Open's index).
        case paths([String])
        /// Walk the folder as it's searched.
        case walk(FolderIndex)
    }

    public struct FileResult: Sendable {
        public let path: String
        public let matches: [SearchMatch]
        /// The text searched was an open document's (`texts`), not the file on disk.
        public let fromOpenDocument: Bool
        /// The file as searched (nil for open documents).
        public let stamp: FileStamp?
        /// Whether its text was decoded exactly (replacing in it is only safe then).
        public let isExact: Bool

        public init(path: String, matches: [SearchMatch], fromOpenDocument: Bool, stamp: FileStamp?, isExact: Bool) {
            self.path = path
            self.matches = matches
            self.fromOpenDocument = fromOpenDocument
            self.stamp = stamp
            self.isExact = isExact
        }
    }

    public struct Progress: Sendable {
        /// Files with matches found since the last report, in path order.
        public var newFiles: [FileResult] = []
        public var searchedFiles = 0
        public var matchCount = 0
        public var fileCount = 0
        public var skippedLargeFiles = 0
        public var skippedBinaryFiles = 0
        public var isFinished = false
        /// The search stopped at `Limits.maxMatches`.
        public var isTruncated = false
        public var elapsed: Duration = .zero

        public init() {}
    }

    public let query: CompiledQuery
    public let root: URL
    let source: Source
    let texts: [String: String]
    public let limits: Limits
    private let stopped = Atomic<Bool>(false)

    /// `texts`: relative path → text of open documents with unsaved changes, searched instead of the file.
    public init(query: CompiledQuery, root: URL, source: Source, texts: [String: String] = [:], limits: Limits = Limits()) {
        self.query = query
        self.root = root.standardizedFileURL
        self.source = source
        self.texts = texts
        self.limits = limits
    }

    public func cancel() {
        stopped.store(true, ordering: .relaxed)
        if case .walk(let index) = source { index.cancel() }
    }

    public var isCancelled: Bool { stopped.load(ordering: .relaxed) }

    /// Searches, calling `report` in order (from a worker or the calling thread) with new results at most every
    /// 30 ms, and a last time with `isFinished`, also after `cancel()`.
    public func run(_ report: @escaping @Sendable (Progress) -> Void) {
        let start = ContinuousClock.now
        let queue = ChunkQueue(workers: limits.workers)
        let emitter = Emitter(limit: limits.maxMatches, start: start, report: report) { [weak self] in self?.cancel() }
        let group = DispatchGroup()
        for _ in 0..<limits.workers {
            group.enter()
            let thread = Thread { [self] in
                defer { group.leave() }
                let reader = FileReader()
                while let chunk = queue.pop() {
                    let result = isCancelled ? ChunkResult(sequence: chunk.sequence) : search(chunk, reader: reader)
                    emitter.complete(result)
                }
            }
            thread.stackSize = 4 << 20
            thread.qualityOfService = .userInitiated
            thread.start()
        }

        var sequence = 0
        var batch: [String] = []
        func flush() {
            guard !batch.isEmpty else { return }
            queue.push(Chunk(sequence: sequence, paths: batch))
            sequence += 1
            batch = []
        }
        // Small chunks first, so the first results show up quickly.
        func add(_ path: String) {
            guard query.searches(path) else { return }
            batch.append(path)
            if batch.count >= (sequence < 8 ? 8 : 64) { flush() }
        }
        switch source {
        case .paths(let paths):
            for path in paths {
                if isCancelled { break }
                add(path)
            }
        case .walk(let index):
            try? index.walk(skipFolder: { [query] in query.skipsFolder($0) }) { path in
                add(path)
                return !isCancelled
            }
        }
        flush()
        queue.finish()
        group.wait()
        emitter.finish()
    }

    // MARK: Searching files

    private func search(_ chunk: Chunk, reader: FileReader) -> ChunkResult {
        var result = ChunkResult(sequence: chunk.sequence)
        let rootPath = root.path
        for path in chunk.paths {
            if isCancelled { break }
            result.searched += 1
            if let text = texts[path] {
                let matches = query.matches(in: text, limit: limits.maxMatches)
                if !matches.isEmpty {
                    result.files.append(FileResult(path: path, matches: matches, fromOpenDocument: true, stamp: nil, isExact: true))
                }
                continue
            }
            switch reader.read(rootPath + "/" + path, maxSize: limits.maxFileSize) {
            case .tooLarge: result.skippedLarge += 1
            case .unreadable: break
            case .read(let bytes, let stamp):
                switch searchBytes(bytes) {
                case .binary: result.skippedBinary += 1
                case .none: break
                case .matches(let matches, let isExact):
                    result.files.append(FileResult(path: path, matches: matches, fromOpenDocument: false, stamp: stamp, isExact: isExact))
                }
            }
        }
        return result
    }

    enum BytesResult { case none, binary, matches([SearchMatch], isExact: Bool) }

    func searchBytes(_ bytes: UnsafeRawBufferPointer) -> BytesResult {
        guard bytes.count > 0 else { return .none }
        let raw = bytes.bindMemory(to: UInt8.self)
        // UTF-16/32 text (with a BOM, or ASCII-heavy without one, which is full of NUL bytes) can't be prefiltered by
        // bytes; NUL bytes otherwise mean binary.
        var asciiCompatible = !Self.hasUTF16Or32BOM(raw)
        if asciiCompatible, memchr(bytes.baseAddress!, 0, min(bytes.count, 512)) != nil {
            let sample = Data(bytes: bytes.baseAddress!, count: min(bytes.count, TextCodec.sampleSize))
            guard TextCodec.guessBOMlessUnicode(sample, isComplete: bytes.count <= TextCodec.sampleSize) != nil else { return .binary }
            asciiCompatible = false
        }
        if asciiCompatible, !query.mayMatch(bytes) { return .none }
        guard let decoded = try? TextCodec.decode(Data(bytes: bytes.baseAddress!, count: bytes.count)) else { return .binary }
        let matches = query.matches(in: decoded.text, limit: limits.maxMatches)
        return matches.isEmpty ? .none : .matches(matches, isExact: decoded.isExact)
    }

    static func hasUTF16Or32BOM(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        guard bytes.count >= 2 else { return false }
        if (bytes[0] == 0xFF && bytes[1] == 0xFE) || (bytes[0] == 0xFE && bytes[1] == 0xFF) { return true }
        return bytes.count >= 4 && bytes[0] == 0 && bytes[1] == 0 && bytes[2] == 0xFE && bytes[3] == 0xFF
    }
}

// MARK: - Plumbing

struct Chunk: Sendable {
    let sequence: Int
    let paths: [String]
}

struct ChunkResult: Sendable {
    let sequence: Int
    var files: [FolderSearch.FileResult] = []
    var searched = 0
    var skippedLarge = 0
    var skippedBinary = 0
}

/// Chunks of paths from the lister to the workers. A semaphore counts chunks plus one "finished" token per worker.
final class ChunkQueue: Sendable {
    private struct State {
        var chunks: [Chunk] = []
        var head = 0
    }

    private let state = Mutex(State())
    private let available = DispatchSemaphore(value: 0)
    private let workers: Int

    init(workers: Int) {
        self.workers = workers
    }

    func push(_ chunk: Chunk) {
        state.withLock { $0.chunks.append(chunk) }
        available.signal()
    }

    func finish() {
        for _ in 0..<workers { available.signal() }
    }

    /// The next chunk, or nil once the queue is finished and empty.
    func pop() -> Chunk? {
        available.wait()
        return state.withLock { state in
            guard state.head < state.chunks.count else { return nil }
            let chunk = state.chunks[state.head]
            state.head += 1
            // Drop consumed chunks now and then.
            if state.head > 256 {
                state.chunks.removeFirst(state.head)
                state.head = 0
            }
            return chunk
        }
    }
}

/// Puts chunk results back in order and reports them in batches.
final class Emitter: Sendable {
    private struct State {
        var pending: [Int: ChunkResult] = [:]
        var next = 0
        var progress = FolderSearch.Progress()
        var lastReport: ContinuousClock.Instant
        var stopped = false
    }

    private let state: Mutex<State>
    private let limit: Int
    private let start: ContinuousClock.Instant
    private let report: @Sendable (FolderSearch.Progress) -> Void
    private let stop: @Sendable () -> Void

    init(limit: Int, start: ContinuousClock.Instant, report: @escaping @Sendable (FolderSearch.Progress) -> Void, stop: @escaping @Sendable () -> Void) {
        self.limit = limit
        self.start = start
        self.report = report
        self.stop = stop
        state = Mutex(State(lastReport: start))
    }

    func complete(_ result: ChunkResult) {
        var shouldStop = false
        state.withLock { state in
            state.pending[result.sequence] = result
            while let ready = state.pending.removeValue(forKey: state.next) {
                state.next += 1
                guard !state.stopped else { continue }
                state.progress.searchedFiles += ready.searched
                state.progress.skippedLargeFiles += ready.skippedLarge
                state.progress.skippedBinaryFiles += ready.skippedBinary
                for file in ready.files {
                    let room = limit - state.progress.matchCount
                    var file = file
                    if file.matches.count >= room {
                        if file.matches.count > room {
                            file = FolderSearch.FileResult(
                                path: file.path, matches: Array(file.matches.prefix(room)), fromOpenDocument: file.fromOpenDocument,
                                stamp: file.stamp, isExact: file.isExact)
                        }
                        state.progress.isTruncated = true
                        state.stopped = true
                        shouldStop = true
                    }
                    if !file.matches.isEmpty {
                        state.progress.newFiles.append(file)
                        state.progress.matchCount += file.matches.count
                        state.progress.fileCount += 1
                    }
                    if state.stopped { break }
                }
            }
            let now = ContinuousClock.now
            let interval: Duration = state.progress.newFiles.isEmpty ? .milliseconds(100) : .milliseconds(30)
            if now - state.lastReport >= interval {
                state.lastReport = now
                state.progress.elapsed = now - start
                report(state.progress)
                state.progress.newFiles = []
            }
        }
        if shouldStop { stop() }
    }

    func finish() {
        state.withLock { state in
            state.progress.isFinished = true
            state.progress.elapsed = ContinuousClock.now - start
            report(state.progress)
            state.progress.newFiles = []
        }
    }
}

/// Reads whole files into a buffer reused for every file a worker reads.
final class FileReader {
    enum Result {
        case read(UnsafeRawBufferPointer, FileStamp)
        case tooLarge
        case unreadable
    }

    private var buffer: UnsafeMutableRawPointer
    private var capacity: Int

    init() {
        capacity = 256 << 10
        buffer = .allocate(byteCount: capacity, alignment: 16)
    }

    deinit {
        buffer.deallocate()
    }

    /// The file's bytes, valid until the next read.
    func read(_ path: String, maxSize: Int) -> Result {
        let descriptor = open(path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return .unreadable }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return .unreadable }
        let size = Int(info.st_size)
        guard size <= maxSize else { return .tooLarge }
        if size > capacity {
            buffer.deallocate()
            capacity = max(size, capacity * 2)
            buffer = .allocate(byteCount: capacity, alignment: 16)
        }
        var total = 0
        while total < size {
            let count = Darwin.read(descriptor, buffer + total, size - total)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { break }
            total += count
        }
        return .read(UnsafeRawBufferPointer(start: buffer, count: total), FileStamp(info))
    }
}
