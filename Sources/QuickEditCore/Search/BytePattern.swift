import Foundation

/// A byte string to look for in a file's raw bytes before decoding it, optionally ASCII case-insensitively. It
/// `memchr`s for its rarest byte (by how common bytes are in source code) and checks the rest around each hit, so most
/// files are ruled out at memory speed.
struct BytePattern: Sendable {
    /// Lowercased when `caseFold`.
    let bytes: [UInt8]
    let caseFold: Bool
    /// The index of the byte `memchr` looks for.
    let anchor: Int

    init(_ bytes: [UInt8], caseFold: Bool) {
        self.caseFold = caseFold
        self.bytes = caseFold ? bytes.map(Self.lower) : bytes
        var anchor = 0, best = Int.max
        for (index, byte) in self.bytes.enumerated() {
            var cost = Self.frequency(byte)
            // Two memchr scans for letters (both cases).
            if caseFold, Self.isLowerLetter(byte) { cost += Self.frequency(byte - 32) }
            if cost < best { best = cost; anchor = index }
        }
        self.anchor = anchor
    }

    @inline(__always) static func lower(_ byte: UInt8) -> UInt8 {
        byte >= 0x41 && byte <= 0x5A ? byte | 0x20 : byte
    }

    @inline(__always) static func isLowerLetter(_ byte: UInt8) -> Bool { byte >= 0x61 && byte <= 0x7A }

    func occurs(in haystack: UnsafeRawBufferPointer) -> Bool {
        let count = haystack.count, length = bytes.count
        guard length > 0 else { return true }
        guard count >= length, let base = haystack.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
        return bytes.withUnsafeBufferPointer { needle in
            let needle = needle.baseAddress!
            // Anchor hits can only start a match between these positions.
            let first = base + anchor
            let end = base + (count - length + anchor) + 1
            @inline(__always) func matches(at hit: UnsafePointer<UInt8>) -> Bool {
                let start = hit - anchor
                if !caseFold { return memcmp(start, needle, length) == 0 }
                for index in 0..<length where Self.lower(start[index]) != needle[index] { return false }
                return true
            }
            @inline(__always) func next(_ byte: UInt8, from position: UnsafePointer<UInt8>) -> UnsafePointer<UInt8>? {
                guard position < end, let found = memchr(position, Int32(byte), end - position) else { return nil }
                return UnsafePointer(found.assumingMemoryBound(to: UInt8.self))
            }
            let anchorByte = needle[anchor]
            if !caseFold || !Self.isLowerLetter(anchorByte) {
                var position = UnsafePointer(first)
                while let hit = next(anchorByte, from: position) {
                    if matches(at: hit) { return true }
                    position = hit + 1
                }
                return false
            }
            // Both cases of a letter: two memchr cursors, taking the nearer hit each time.
            var lowerHit = next(anchorByte, from: first)
            var upperHit = next(anchorByte - 32, from: first)
            while true {
                let hit: UnsafePointer<UInt8>
                switch (lowerHit, upperHit) {
                case (nil, nil): return false
                case (let l?, nil): hit = l; lowerHit = next(anchorByte, from: l + 1)
                case (nil, let u?): hit = u; upperHit = next(anchorByte - 32, from: u + 1)
                case (let l?, let u?):
                    if l < u { hit = l; lowerHit = next(anchorByte, from: l + 1) } else { hit = u; upperHit = next(anchorByte - 32, from: u + 1) }
                }
                if matches(at: hit) { return true }
            }
        }
    }

    /// Rough frequency of a byte in source code and prose, 0 (rare) to 100.
    static func frequency(_ byte: UInt8) -> Int {
        switch byte {
        case 0x20: 100
        case 0x65: 90  // e
        case 0x74: 85  // t
        case 0x61, 0x0A: 80  // a, newline
        case 0x6F, 0x69, 0x6E, 0x73, 0x72: 76  // o i n s r
        case 0x6C: 70  // l
        case 0x63, 0x64, 0x75: 62  // c d u
        case 0x70, 0x6D, 0x68: 55  // p m h
        case 0x09, 0x2E, 0x28, 0x29: 50  // tab . ( )
        case 0x66, 0x67, 0x62, 0x2C, 0x3D: 45  // f g b , =
        case 0x79, 0x77, 0x22, 0x5F, 0x2F, 0x3B: 40  // y w " _ / ;
        case 0x76, 0x2D, 0x3A, 0x7B, 0x7D: 35  // v - : { }
        case 0x6B, 0x30...0x39, 0x27: 30  // k digits '
        case 0x41...0x5A, 0x78: 22  // capitals x
        case 0x6A, 0x71, 0x7A: 12  // j q z
        case 0x21...0x7E: 18  // other punctuation
        default: 5
        }
    }
}

/// VS Code's "files to include / exclude": comma-separated globs (`*`, `**`, `?`, `[…]`, `{a,b}`) against paths
/// relative to the folder. A glob without a `/` matches a name at any depth (`*.ts`, `node_modules`); one with a `/`
/// is relative to the folder (a leading `./` or `/` is optional); a matching folder matches everything in it.
/// Case-insensitive, like the file system. Nil when there are no globs.
struct PathGlobs: Sendable {
    private let rules: GitIgnore

    init?(_ text: String) {
        var lines: [String] = []
        for raw in Self.splitOutsideBraces(text) {
            var glob = raw.trimmingCharacters(in: .whitespaces)
            // "./dist" is the folder's own dist: anchored, like a leading slash.
            if glob.hasPrefix("./") { glob.removeFirst(1) }
            if glob.hasPrefix("!") { glob = "\\" + glob }
            guard !glob.isEmpty, glob != "/" else { continue }
            if glob.hasSuffix("/**") { glob.removeLast(3) }
            lines.append(contentsOf: Self.expandBraces(glob))
        }
        guard !lines.isEmpty else { return nil }
        rules = GitIgnore(contents: lines.joined(separator: "\n"), base: "", ignoreCase: true)
    }

    /// The file, or any folder above it, matches.
    func matches(_ path: String) -> Bool {
        if rules.isIgnored(path, isDirectory: false) == true { return true }
        var index = path.endIndex
        while let slash = path[..<index].lastIndex(of: "/") {
            if rules.isIgnored(String(path[..<slash]), isDirectory: true) == true { return true }
            index = slash
        }
        return false
    }

    /// The folder itself matches (its ancestors were checked as the walk entered them).
    func matchesFolder(_ path: String) -> Bool {
        rules.isIgnored(path, isDirectory: true) == true
    }

    /// Splits at commas, except inside `{…}`.
    static func splitOutsideBraces(_ text: String) -> [String] {
        var parts: [String] = [], current = "", depth = 0
        for character in text {
            switch character {
            case "{": depth += 1
            case "}": depth = max(0, depth - 1)
            case "," where depth == 0:
                parts.append(current)
                current = ""
                continue
            default: break
            }
            current.append(character)
        }
        parts.append(current)
        return parts
    }

    /// `src/{a,b}/*.{ts,tsx}` → four globs (no nesting).
    static func expandBraces(_ glob: String) -> [String] {
        guard let open = glob.firstIndex(of: "{"), let close = glob[open...].firstIndex(of: "}") else { return [glob] }
        let head = glob[..<open], tail = String(glob[glob.index(after: close)...])
        let options = glob[glob.index(after: open)..<close].split(separator: ",", omittingEmptySubsequences: false)
        return options.flatMap { expandBraces(head + $0 + tail) }
    }
}
