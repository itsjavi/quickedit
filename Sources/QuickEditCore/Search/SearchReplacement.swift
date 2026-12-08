import Foundation

/// Replace in Folder's text side (decision-9): what replaces each match, and the edits for a file's current text.
public enum SearchReplacement {
    public struct Edit: Sendable, Equatable {
        /// UTF-16 range in the text the edits were made for.
        public let range: NSRange
        public let replacement: String

        public init(range: NSRange, replacement: String) {
            self.range = range
            self.replacement = replacement
        }
    }

    /// The text that replaces one match. Literal searches insert `template` as typed; regular expressions expand
    /// `$0`…`$99` (the match and its groups; missing groups insert nothing), `$$` (a dollar sign), and `\n`, `\t`,
    /// `\\` (newline, tab, backslash), like VS Code.
    public static func expand(_ template: String, match: String, groups: [String?], isRegex: Bool) -> String {
        guard isRegex, template.contains(where: { $0 == "$" || $0 == "\\" }) else { return template }
        var result = ""
        let characters = Array(template)
        var index = 0
        while index < characters.count {
            let character = characters[index]
            if character == "\\", index + 1 < characters.count {
                switch characters[index + 1] {
                case "n": result.append("\n"); index += 2; continue
                case "t": result.append("\t"); index += 2; continue
                case "\\": result.append("\\"); index += 2; continue
                default: break
                }
            } else if character == "$", index + 1 < characters.count {
                let next = characters[index + 1]
                if next == "$" {
                    result.append("$")
                    index += 2
                    continue
                }
                if let digit = next.wholeNumberValue, next.isASCII {
                    var number = digit, used = 2
                    // Two digits when that group exists ($12 with 12 groups; otherwise $1 then "2").
                    if index + 2 < characters.count, let second = characters[index + 2].wholeNumberValue, characters[index + 2].isASCII,
                       number * 10 + second <= groups.count {
                        number = number * 10 + second
                        used = 3
                    }
                    if number == 0 {
                        result.append(match)
                    } else if number <= groups.count {
                        result.append(groups[number - 1] ?? "")
                    }
                    index += used
                    continue
                }
            }
            result.append(character)
            index += 1
        }
        return result
    }

    /// The edits replacing the matches at `ranges` in `text` (every match when nil), found again in `text` so groups
    /// and matched text are current. Nil when one of `ranges` isn't a match in `text` any more: the text changed
    /// since the search, and replacing would change something else.
    public static func edits(for query: CompiledQuery, in text: String, replacing ranges: Set<NSRange>?, with template: String) -> [Edit]? {
        let matches = query.matches(in: text)
        var edits: [Edit] = []
        var found = 0
        for match in matches where ranges?.contains(match.range) ?? true {
            found += 1
            edits.append(Edit(range: match.range, replacement: expand(template, match: match.text, groups: match.groups, isRegex: query.query.isRegex)))
        }
        if let ranges, found != ranges.count { return nil }
        return edits
    }

    /// `text` with `edits` (ascending, not overlapping) applied.
    public static func apply(_ edits: [Edit], to text: String) -> String {
        let result = NSMutableString(string: text)
        for edit in edits.reversed() { result.replaceCharacters(in: edit.range, with: edit.replacement) }
        return result as String
    }
}

/// A file's size and modification time, to tell whether it changed since it was searched.
public struct FileStamp: Sendable, Hashable {
    public let size: Int
    public let seconds: Int
    public let nanoseconds: Int

    public init(size: Int, seconds: Int, nanoseconds: Int) {
        self.size = size
        self.seconds = seconds
        self.nanoseconds = nanoseconds
    }

    init(_ info: stat) {
        self.init(size: Int(info.st_size), seconds: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec)
    }

    /// The stamp of the file at `path` now (following links), or nil when it can't be read.
    public static func of(_ path: String) -> FileStamp? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return FileStamp(info)
    }
}
