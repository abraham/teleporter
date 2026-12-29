import Foundation

/// Rewrites the HTML tags found in F-Droid descriptions and GitHub release notes as Markdown, so text that mixes
/// both renders correctly. Only known tags are touched: `<file>` or `Zeroizing<T>` stay as written, as does
/// anything inside Markdown code.
///
/// Bold, italic, and strikethrough become private-use marker characters rather than `**`, because Markdown ignores
/// emphasis in common cases such as `<b>Note:</b>text`. `NotesParser.attributedText` turns the markers into styles.
struct HTMLTagTranslator {
    enum Style: Int, CaseIterable {
        case bold, italic, strikethrough

        var opening: Unicode.Scalar { Unicode.Scalar(0xE000 + UInt32(rawValue) * 2)! }
        var closing: Unicode.Scalar { Unicode.Scalar(0xE001 + UInt32(rawValue) * 2)! }
    }

    static func isStyleMarker(_ scalar: Unicode.Scalar) -> Bool {
        (0xE000..<0xE000 + UInt32(Style.allCases.count) * 2).contains(scalar.value)
    }

    static func translate(_ source: String) -> String {
        guard source.contains("<") || source.contains("&nbsp;") else { return source }
        var translator = HTMLTagTranslator(tokens: tokenize(source))
        return translator.run()
    }

    // MARK: - Tokens

    private struct Tag {
        let name: String
        let isClosing: Bool
        let href: String?
    }

    private enum Token {
        case text(String)
        case newline
        case tag(Tag)
        /// A Markdown code span or fenced block, copied through untouched.
        case markdownCode(String)
    }

    private static let styles: [String: Style] = [
        "b": .bold, "strong": .bold, "summary": .bold,
        "i": .italic, "em": .italic, "cite": .italic,
        "s": .strikethrough, "strike": .strikethrough, "del": .strikethrough,
    ]
    private static let blockTags: Set<String> = ["p", "div", "details", "summary", "center"]
    private static let codeTags: Set<String> = ["code", "tt", "pre"]
    private static let headingLevels = ["h1": 1, "h2": 2, "h3": 3, "h4": 4, "h5": 4, "h6": 4]
    /// Recognized but dropped, keeping their content.
    private static let ignoredTags: Set<String> = ["u", "big", "small", "font", "span", "sup", "sub", "img"]
    private static let knownTags = Set(styles.keys)
        .union(blockTags).union(codeTags).union(headingLevels.keys).union(ignoredTags)
        .union(["a", "br", "hr", "ul", "ol", "li", "blockquote"])

    private static func tokenize(_ source: String) -> [Token] {
        let scalars = Array(source.replacingOccurrences(of: "\r\n", with: "\n").unicodeScalars)
        var tokens: [Token] = []
        var text = String.UnicodeScalarView()
        var index = 0

        func flushText() {
            guard !text.isEmpty else { return }
            tokens.append(.text(String(text).replacingOccurrences(of: "&nbsp;", with: "\u{A0}")))
            text.removeAll()
        }

        while index < scalars.count {
            let scalar = scalars[index]
            if scalar == "\n" {
                flushText()
                tokens.append(.newline)
                index += 1
            } else if scalar == "`", let end = markdownCodeEnd(in: scalars, from: index) {
                flushText()
                tokens.append(.markdownCode(string(scalars[index..<end])))
                index = end
            } else if scalar == "<", let end = commentEnd(in: scalars, from: index) {
                index = end
            } else if scalar == "<", let (tag, end) = parseTag(in: scalars, from: index) {
                flushText()
                tokens.append(.tag(tag))
                index = end
            } else {
                if !isStyleMarker(scalar) { text.append(scalar) }
                index += 1
            }
        }
        flushText()
        return tokens
    }

    private static func string(_ scalars: ArraySlice<Unicode.Scalar>) -> String {
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars)
        return String(view)
    }

    private static func markdownCodeEnd(in scalars: [Unicode.Scalar], from start: Int) -> Int? {
        var contentStart = start
        while contentStart < scalars.count, scalars[contentStart] == "`" { contentStart += 1 }
        let fenceLength = contentStart - start
        var index = contentStart
        while index < scalars.count {
            if scalars[index] == "\n", fenceLength < 3 { return nil }
            guard scalars[index] == "`" else {
                index += 1
                continue
            }
            let runStart = index
            while index < scalars.count, scalars[index] == "`" { index += 1 }
            if index - runStart == fenceLength { return index }
        }
        return nil
    }

    private static func commentEnd(in scalars: [Unicode.Scalar], from start: Int) -> Int? {
        guard scalars[start...].starts(with: "<!--".unicodeScalars) else { return nil }
        // `<!-->` is a complete, empty comment, so its opening dashes also count towards the end.
        var index = start + 2
        while index + 2 < scalars.count {
            if scalars[index] == "-", scalars[index + 1] == "-", scalars[index + 2] == ">" { return index + 3 }
            index += 1
        }
        return nil
    }

    private static func parseTag(in scalars: [Unicode.Scalar], from start: Int) -> (Tag, Int)? {
        var index = start + 1
        let isClosing = index < scalars.count && scalars[index] == "/"
        if isClosing { index += 1 }

        let nameStart = index
        while index < scalars.count, scalars[index].properties.isAlphabetic || scalars[index].properties.numericType != nil {
            index += 1
        }
        let name = string(scalars[nameStart..<index]).lowercased()
        guard knownTags.contains(name), index < scalars.count,
              scalars[index] == ">" || scalars[index] == "/" || scalars[index].properties.isWhitespace else {
            return nil
        }

        guard let end = tagEnd(in: scalars, from: index, respectingQuotes: true)
            // A missing closing quote would otherwise leave the tag visible or swallow the text after it.
            ?? tagEnd(in: scalars, from: index, respectingQuotes: false) else {
            return nil
        }
        let href = name == "a" && !isClosing ? webLink(in: string(scalars[index..<end])) : nil
        return (Tag(name: name, isClosing: isClosing, href: href), end + 1)
    }

    private static func tagEnd(in scalars: [Unicode.Scalar], from start: Int, respectingQuotes: Bool) -> Int? {
        var quote: Unicode.Scalar?
        for index in start..<scalars.count {
            let scalar = scalars[index]
            if scalar == "<" { return nil }
            if let openQuote = quote {
                if scalar == openQuote { quote = nil }
            } else if respectingQuotes, scalar == "\"" || scalar == "'" {
                quote = scalar
            } else if scalar == ">" {
                return index
            }
        }
        return nil
    }

    /// Returns the `href` of a link that is safe to open in a browser or mail app.
    private static func webLink(in attributes: String) -> String? {
        guard let match = attributes.firstMatch(of: /(?i)(?:^|\s)href\s*=\s*(?:"([^"]*)"|'([^']*)'|["']?([^\s"']+))/),
              let value = match.1 ?? match.2 ?? match.3 else {
            return nil
        }
        let url = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard url.firstMatch(of: /^(?i)(?:https?:\/\/|mailto:)/) != nil,
              !url.contains(where: { $0.isWhitespace || $0 == "<" || $0 == ">" }) else {
            return nil
        }
        return url
    }

    // MARK: - Translation

    private let tokens: [Token]
    private let lastClosingTag: [String: Int]

    private var output = String.UnicodeScalarView()
    private var line = String.UnicodeScalarView()
    private var openStyles: [Style] = []
    private var lineStyles: [Style] = []
    private var lists: [(isOrdered: Bool, count: Int)] = []
    private var quoteDepth = 0
    /// Inside a list item or heading, which must stay on one line for the block parser.
    private var isSingleLine = false
    private var hasContent = false
    private var pendingLineBreak = false
    private var link: (href: String, start: Int)?

    private init(tokens: [Token]) {
        self.tokens = tokens
        var lastClosingTag: [String: Int] = [:]
        for case let (index, .tag(tag)) in tokens.enumerated() where tag.isClosing {
            lastClosingTag[tag.name] = index
        }
        self.lastClosingTag = lastClosingTag
    }

    private mutating func run() -> String {
        var index = 0
        while index < tokens.count {
            switch tokens[index] {
            case let .text(text):
                append(text)
            case .newline:
                if isSingleLine || link != nil {
                    append(" ")
                } else {
                    endLine()
                }
            case let .markdownCode(code):
                append(code)
            case let .tag(tag) where Self.codeTags.contains(tag.name):
                if !tag.isClosing, let end = closingTag(tag.name, after: index) {
                    appendCode(from: index + 1, to: end, isBlock: tag.name == "pre")
                    index = end
                }
            case let .tag(tag):
                apply(tag, at: index)
            }
            index += 1
        }
        endLine()
        return String(output)
    }

    private mutating func apply(_ tag: Tag, at index: Int) {
        if Self.blockTags.contains(tag.name) { breakBlock() }

        if let style = Self.styles[tag.name] {
            if !tag.isClosing {
                // An unclosed tag would otherwise style the whole rest of the text.
                if isClosed(tag.name, after: index) { openStyles.append(style) }
            } else if let position = openStyles.lastIndex(of: style) {
                openStyles.remove(at: position)
                closeLineStyles(downTo: style)
            }
            if tag.name == "summary", tag.isClosing { breakBlock() }
            return
        }

        if let level = Self.headingLevels[tag.name] {
            endBlock()
            if !tag.isClosing, isClosed(tag.name, after: index) {
                startSingleLine(prefix: String(repeating: "#", count: level) + " ")
            }
            return
        }

        switch tag.name {
        case "a":
            if let href = tag.href, link == nil, isClosed("a", after: index) {
                startQuotedLine()
                flushPendingBreak()
                openLineStyles()
                line.append("[")
                link = (href, line.count)
            } else if tag.isClosing {
                closeLink()
            }
        case "br":
            if isSingleLine { pendingLineBreak = hasContent } else { endLine() }
        case "hr":
            endBlock()
            line.append(contentsOf: "---".unicodeScalars)
            hasContent = true
            endLine()
        case "ul", "ol":
            endBlock()
            if !tag.isClosing {
                lists.append((tag.name == "ol", 0))
            } else if !lists.isEmpty {
                lists.removeLast()
            }
        case "li":
            endBlock()
            guard !tag.isClosing else { break }
            guard ["li", "ul", "ol"].contains(where: { isClosed($0, after: index) }) else {
                line.append(contentsOf: "- ".unicodeScalars)
                break
            }
            if lists.last?.isOrdered == true {
                lists[lists.count - 1].count += 1
                startSingleLine(prefix: "\(lists[lists.count - 1].count). ")
            } else {
                startSingleLine(prefix: "- ")
            }
        case "blockquote":
            endBlock()
            quoteDepth = max(0, quoteDepth + (tag.isClosing ? -1 : 1))
        default:
            break
        }
    }

    private func isClosed(_ name: String, after index: Int) -> Bool {
        (lastClosingTag[name] ?? -1) > index
    }

    private func closingTag(_ name: String, after index: Int) -> Int? {
        guard isClosed(name, after: index) else { return nil }
        return tokens[index...].firstIndex {
            if case let .tag(tag) = $0 { return tag.isClosing && tag.name == name }
            return false
        }
    }

    // MARK: - Lines

    private mutating func startSingleLine(prefix: String) {
        line.append(contentsOf: prefix.unicodeScalars)
        isSingleLine = true
    }

    private mutating func append(_ text: String) {
        var text = Substring(text)
        if isSingleLine, !hasContent || pendingLineBreak {
            text = text.drop(while: \.isWhitespace)
        }
        guard !text.isEmpty else { return }
        guard text.contains(where: { !$0.isWhitespace }) else {
            line.append(contentsOf: text.unicodeScalars)
            return
        }
        startQuotedLine()
        flushPendingBreak()
        if !hasContent, !isSingleLine {
            // Block markers have to come before style markers to be recognized, as in `<b>1. Title</b>`.
            if let marker = text.firstMatch(of: /^\s*(?:[-*+]|#{1,4}|\d+\.) +/) {
                line.append(contentsOf: text[..<marker.range.upperBound].unicodeScalars)
                text = text[marker.range.upperBound...]
            }
        }
        openLineStyles()
        if link != nil {
            text = Substring(text.replacing("[", with: "\\[").replacing("]", with: "\\]"))
        }
        line.append(contentsOf: text.unicodeScalars)
        hasContent = true
    }

    private mutating func startQuotedLine() {
        guard quoteDepth > 0, line.isEmpty else { return }
        line.append(contentsOf: "> ".unicodeScalars)
    }

    private mutating func flushPendingBreak() {
        guard pendingLineBreak else { return }
        line.append("\u{2028}")
        pendingLineBreak = false
    }

    private mutating func openLineStyles() {
        for style in openStyles where !lineStyles.contains(style) {
            line.append(style.opening)
            lineStyles.append(style)
        }
    }

    private mutating func closeLineStyles(downTo style: Style? = nil) {
        guard style.map(lineStyles.contains) ?? true else { return }
        if let style, openStyles.contains(style) { return }
        while let last = lineStyles.popLast() {
            line.append(last.closing)
            if last == style { break }
        }
    }

    private mutating func closeLink() {
        guard let link else { return }
        self.link = nil
        if line.count == link.start {
            line.removeLast()
        } else {
            line.append(contentsOf: "](<\(link.href)>)".unicodeScalars)
        }
    }

    /// Separates paragraphs: a line break within a list item, otherwise a new line.
    private mutating func breakBlock() {
        if isSingleLine {
            pendingLineBreak = hasContent
        } else if hasContent {
            endLine()
        }
    }

    private mutating func endBlock() {
        if hasContent || isSingleLine { endLine() }
    }

    private mutating func endLine() {
        closeLink()
        closeLineStyles()
        output.append(contentsOf: line)
        output.append("\n")
        line.removeAll()
        isSingleLine = false
        hasContent = false
        pendingLineBreak = false
    }

    // MARK: - Code

    private mutating func appendCode(from start: Int, to end: Int, isBlock: Bool) {
        var code = ""
        for token in tokens[start..<end] {
            switch token {
            case let .text(text), let .markdownCode(text): code += text
            case .newline: code += "\n"
            case let .tag(tag): if tag.name == "br" { code += "\n" }
            }
        }
        code = Self.decodeEntities(code)

        if isBlock || (code.contains("\n") && !isSingleLine && link == nil) {
            let trimmed = code.trimmingCharacters(in: .newlines)
            guard !trimmed.isEmpty else { return }
            endBlock()
            output.append(contentsOf: "```\n\(trimmed)\n```\n".unicodeScalars)
        } else {
            let content = code.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
            guard !content.isEmpty else { return }
            let longestRun = content.matches(of: /`+/).map(\.output.count).max() ?? 0
            let fence = String(repeating: "`", count: longestRun + 1)
            let padding = longestRun > 0 ? " " : ""
            append(fence + padding + content + padding + fence)
        }
    }

    /// Markdown decodes entities in ordinary text but shows code literally, so code needs them decoded here.
    private static func decodeEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        let named = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": "\u{A0}"]
        return text.replacing(/&(?:#(\d{1,7})|#[xX]([0-9a-fA-F]{1,6})|([a-z]+));/) { match in
            let number = match.1.flatMap { UInt32($0) } ?? match.2.flatMap { UInt32($0, radix: 16) }
            if let scalar = number.flatMap(Unicode.Scalar.init) { return String(Character(scalar)) }
            return match.3.flatMap { named[String($0)] } ?? String(match.0)
        }
    }
}
