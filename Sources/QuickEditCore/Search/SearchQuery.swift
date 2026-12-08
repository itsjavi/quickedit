import Foundation

/// What Find in Folder looks for (decision-9): a literal or a regular expression, with VS Code's Match Case, Whole
/// Word and Use Regular Expression options and its "files to include / exclude" globs.
public struct SearchQuery: Sendable, Hashable {
    public var pattern: String
    public var isRegex: Bool
    public var matchCase: Bool
    public var wholeWord: Bool
    /// Comma-separated globs; empty includes every file. See `PathGlobs`.
    public var include: String
    public var exclude: String

    public init(
        _ pattern: String, isRegex: Bool = false, matchCase: Bool = false, wholeWord: Bool = false,
        include: String = "", exclude: String = ""
    ) {
        self.pattern = pattern
        self.isRegex = isRegex
        self.matchCase = matchCase
        self.wholeWord = wholeWord
        self.include = include
        self.exclude = exclude
    }
}

public enum SearchQueryError: Error, Equatable, LocalizedError {
    case empty
    case invalidRegex(String)

    public var errorDescription: String? {
        switch self {
        case .empty: "Type something to search for."
        case .invalidRegex(let message): message
        }
    }
}

/// One match in a file's text.
public struct SearchMatch: Sendable, Hashable {
    /// UTF-16 range in the whole text (what NSTextView selects).
    public let range: NSRange
    /// 1-based line and UTF-16 column of the match's start.
    public let line: Int
    public let column: Int
    /// The line around the match: leading whitespace trimmed, long lines cut around the match (with "…").
    public let preview: String
    /// The match within `preview` (cut short when the match runs past the preview).
    public let previewRange: NSRange
    /// The matched text.
    public let text: String
    /// Capture groups 1…n of a regular expression match (nil for groups that didn't take part); empty for literals.
    public let groups: [String?]

    public init(range: NSRange, line: Int, column: Int, preview: String, previewRange: NSRange, text: String, groups: [String?] = []) {
        self.range = range
        self.line = line
        self.column = column
        self.preview = preview
        self.previewRange = previewRange
        self.text = text
        self.groups = groups
    }
}

/// A `SearchQuery` ready to run on many threads: the regular expression compiled, a byte pattern that rules out most
/// files before they're decoded, and the include/exclude globs parsed.
public final class CompiledQuery: Sendable {
    public let query: SearchQuery
    let regex: NSRegularExpression?
    let compareOptions: NSString.CompareOptions
    /// Bytes every matching file contains, in any ASCII-compatible encoding (an ASCII part of the pattern).
    let prefilter: BytePattern?
    /// For patterns with no ASCII at all: their UTF-8 bytes, which rule out only files that are valid UTF-8.
    let utf8Prefilter: BytePattern?
    let includeGlobs: PathGlobs?
    let excludeGlobs: PathGlobs?

    public init(_ query: SearchQuery) throws {
        guard !query.pattern.isEmpty else { throw SearchQueryError.empty }
        self.query = query
        compareOptions = query.matchCase ? [.literal] : [.literal, .caseInsensitive]
        if query.isRegex {
            var options: NSRegularExpression.Options = [.anchorsMatchLines]
            if !query.matchCase { options.insert(.caseInsensitive) }
            do {
                regex = try NSRegularExpression(pattern: query.pattern, options: options)
            } catch {
                throw SearchQueryError.invalidRegex(Self.regexErrorMessage(query.pattern))
            }
        } else {
            regex = nil
        }
        let literal = query.isRegex ? Self.requiredLiteral(ofRegex: query.pattern) : query.pattern
        var ascii: [UInt8] = []
        if let literal { ascii = Self.longestASCIIRun(literal) }
        if !ascii.isEmpty {
            prefilter = BytePattern(ascii, caseFold: !query.matchCase)
            utf8Prefilter = nil
        } else if let literal, query.matchCase, !literal.isEmpty {
            prefilter = nil
            utf8Prefilter = BytePattern(Array(literal.utf8), caseFold: false)
        } else {
            prefilter = nil
            utf8Prefilter = nil
        }
        includeGlobs = PathGlobs(query.include)
        excludeGlobs = PathGlobs(query.exclude)
    }

    /// Whether a file (relative path) is searched at all: it matches an include glob, when there are any, and no
    /// exclude glob.
    public func searches(_ path: String) -> Bool {
        if let includeGlobs, !includeGlobs.matches(path) { return false }
        if let excludeGlobs, excludeGlobs.matches(path) { return false }
        return true
    }

    /// Whether a whole folder (relative path) is excluded, so a walk needn't enter it.
    public func skipsFolder(_ path: String) -> Bool {
        excludeGlobs?.matchesFolder(path) ?? false
    }

    // MARK: Matching text

    /// The matches in `text`, in order, at most `limit`. Zero-length regex matches are skipped.
    public func matches(in text: String, limit: Int = .max) -> [SearchMatch] {
        guard !text.isEmpty, limit > 0 else { return [] }
        // A zero-copy NSString over UTF-16: bridged native strings make NSString searches and ICU slow.
        let units = Array(text.utf16)
        return units.withUnsafeBufferPointer { buffer in
            let string = NSString(
                charactersNoCopy: UnsafeMutablePointer(mutating: buffer.baseAddress!), length: buffer.count, freeWhenDone: false)
            var found: [(range: NSRange, groups: [String?])] = []
            find(in: string, units: buffer, limit: limit) { found.append(($0, $1)) }
            var lines = LineCursor(units: buffer)
            return found.map { match in
                lines.advance(to: match.range.location)
                let preview = lines.preview(for: match.range)
                let text = String(decoding: buffer[match.range.location..<NSMaxRange(match.range)], as: UTF16.self)
                return SearchMatch(
                    range: match.range, line: lines.line, column: match.range.location - lines.lineStart + 1,
                    preview: preview.text, previewRange: preview.range, text: text, groups: match.groups)
            }
        }
    }

    /// Calls `body` with each match's range and, for regular expressions, its groups.
    func find(in string: NSString, units: UnsafeBufferPointer<UInt16>, limit: Int, _ body: (NSRange, [String?]) -> Void) {
        var count = 0
        let length = string.length
        if let regex {
            regex.enumerateMatches(in: string as String, options: [], range: NSRange(location: 0, length: length)) { result, _, stop in
                guard let result, result.range.length > 0 else { return }
                guard !query.wholeWord || Self.isWholeWord(result.range, in: units) else { return }
                var groups: [String?] = []
                if result.numberOfRanges > 1 {
                    for index in 1..<result.numberOfRanges {
                        let range = result.range(at: index)
                        groups.append(range.location == NSNotFound ? nil : String(decoding: units[range.location..<NSMaxRange(range)], as: UTF16.self))
                    }
                }
                body(result.range, groups)
                count += 1
                if count >= limit { stop.pointee = true }
            }
            return
        }
        var start = 0
        while start < length {
            let range = string.range(of: query.pattern, options: compareOptions, range: NSRange(location: start, length: length - start))
            guard range.location != NSNotFound, range.length > 0 else { return }
            if query.wholeWord, !Self.isWholeWord(range, in: units) {
                start = range.location + 1
                continue
            }
            body(range, [])
            count += 1
            if count >= limit { return }
            start = NSMaxRange(range)
        }
    }

    /// Whole Word: no word character (letter, digit, `_`) right before or after the match, where the match itself
    /// starts or ends with one (so "-x" still finds "a-x").
    static func isWholeWord(_ range: NSRange, in units: UnsafeBufferPointer<UInt16>) -> Bool {
        let first = units[range.location], last = units[NSMaxRange(range) - 1]
        if isWordUnit(first), range.location > 0, isWordUnit(units[range.location - 1]) { return false }
        if isWordUnit(last), NSMaxRange(range) < units.count, isWordUnit(units[NSMaxRange(range)]) { return false }
        return true
    }

    static func isWordUnit(_ unit: UInt16) -> Bool {
        switch unit {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x5F: return true
        case 0..<0x80: return false
        case 0xD800...0xDFFF: return true  // astral letters (CJK extensions, …); rare enough to count as word
        default: return Unicode.Scalar(unit).map { CharacterSet.alphanumerics.contains($0) } ?? false
        }
    }

    // MARK: Prefilter

    /// Whether a file's raw bytes (in an ASCII-compatible encoding) may hold a match; false rules it out.
    func mayMatch(_ bytes: UnsafeRawBufferPointer) -> Bool {
        if let prefilter { return prefilter.occurs(in: bytes) }
        if let utf8Prefilter, !utf8Prefilter.occurs(in: bytes) {
            // Only UTF-8 text is ruled out: in a legacy encoding the same characters have other bytes.
            return String(validating: bytes.bindMemory(to: UInt8.self), as: UTF8.self) == nil
        }
        return true
    }

    static func longestASCIIRun(_ string: String) -> [UInt8] {
        var best: [UInt8] = [], current: [UInt8] = []
        for byte in string.utf8 {
            if byte < 0x80 {
                current.append(byte)
                if current.count > best.count { best = current }
            } else {
                current.removeAll(keepingCapacity: true)
            }
        }
        return best
    }

    /// The longest run of characters every match of `pattern` must contain, or nil when that's unclear (top-level
    /// alternation, inline flags, escapes that take arguments). Conservative: a wrong answer would hide matches.
    static func requiredLiteral(ofRegex pattern: String) -> String? {
        if pattern.contains("|") || pattern.contains("(?") || pattern.contains("\\Q") { return nil }
        var best = "", current = ""
        func endRun() {
            if current.count > best.count { best = current }
            current = ""
        }
        var characters = Array(pattern)
        characters.append("\u{0}")
        var index = 0
        while index < characters.count - 1 {
            let character = characters[index]
            switch character {
            case "\\":
                let next = characters[index + 1]
                index += 2
                if next.isLetter || next.isNumber {
                    // \x41, \u{…}, \p{L}, \N{…}, \k<name>, \c, \0 take arguments; others (\d, \w, \b, \n…) don't.
                    if "xuUNpPkcgo0123456789".contains(next) { return nil }
                    endRun()
                } else {
                    current.append(next)
                    if "?*{".contains(characters[index]) { current.removeLast(); endRun() }
                }
                continue
            case "[":
                endRun()
                // Skip the class: a ] right after [ or [^ is a literal member.
                index += 1
                if characters[index] == "^" { index += 1 }
                if characters[index] == "]" { index += 1 }
                while index < characters.count - 1, characters[index] != "]" {
                    if characters[index] == "\\" { index += 1 }
                    index += 1
                }
            case "?", "*", "{":
                // After a group or class (a character before a quantifier was already dropped).
                endRun()
                if character == "{" { while index < characters.count - 1, characters[index] != "}" { index += 1 } }
            case "+":
                endRun()
            case ".", "(", ")", "^", "$":
                endRun()
            default:
                current.append(character)
                // A quantifier after this character makes it optional; `+` keeps it.
                if "?*{".contains(characters[index + 1]) {
                    current.removeLast()
                    endRun()
                }
            }
            index += 1
        }
        endRun()
        return best.isEmpty ? nil : best
    }

    /// ICU's errors only say "U_REGEX_…": a short explanation instead.
    static func regexErrorMessage(_ pattern: String) -> String {
        var depth = 0, escaped = false, inClass = false
        for character in pattern {
            if escaped { escaped = false; continue }
            switch character {
            case "\\": escaped = true
            case "[": inClass = true
            case "]": inClass = false
            case "(" where !inClass: depth += 1
            case ")" where !inClass: depth -= 1
            default: break
            }
        }
        if escaped { return "Invalid regular expression: it ends with a backslash." }
        if depth != 0 { return "Invalid regular expression: unbalanced parentheses." }
        if inClass { return "Invalid regular expression: a [ isn't closed." }
        return "Invalid regular expression."
    }
}

/// Walks a text's lines forward, for line numbers and previews of matches found in order.
struct LineCursor {
    let units: UnsafeBufferPointer<UInt16>
    private(set) var line = 1
    private(set) var lineStart = 0
    private var position = 0

    init(units: UnsafeBufferPointer<UInt16>) {
        self.units = units
    }

    /// Moves to `location` (not before the last one), counting LF, CRLF and CR line breaks.
    mutating func advance(to location: Int) {
        while position < location {
            let unit = units[position]
            if unit == 0x0A || (unit == 0x0D && (position + 1 >= units.count || units[position + 1] != 0x0A)) {
                line += 1
                lineStart = position + 1
            }
            position += 1
        }
    }

    static let contextBefore = 32
    static let maxPreviewLength = 240

    /// The current line around `range`, which starts on it: leading whitespace trimmed, long lines cut around the
    /// match, never reading far into a huge (minified) line.
    func preview(for range: NSRange) -> (text: String, range: NSRange) {
        var start = lineStart
        var prefix = ""
        if range.location - lineStart > Self.contextBefore + 8 {
            start = range.location - Self.contextBefore
            if UTF16.isTrailSurrogate(units[start]) { start += 1 }
            prefix = "…"
        } else {
            while start < range.location, units[start] == 0x20 || units[start] == 0x09 { start += 1 }
        }
        let limit = min(units.count, start + Self.maxPreviewLength)
        var end = range.location
        while end < limit, units[end] != 0x0A, units[end] != 0x0D { end += 1 }
        if end < units.count, end > start, UTF16.isLeadSurrogate(units[end - 1]) { end -= 1 }
        var suffix = ""
        if end == limit, end < units.count, units[end] != 0x0A, units[end] != 0x0D { suffix = "…" }
        let text = prefix + String(decoding: units[start..<end], as: UTF16.self) + suffix
        let location = (prefix as NSString).length + (range.location - start)
        let length = max(0, min(NSMaxRange(range), end) - range.location)
        return (text, NSRange(location: location, length: length))
    }
}
