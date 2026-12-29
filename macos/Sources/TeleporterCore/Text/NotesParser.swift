import Foundation

/// A block of release notes or an app description. Text carries inline formatting for `NotesParser.attributedText`.
public enum NotesBlock: Equatable, Sendable {
    case heading(level: Int, text: String)
    case bullet(text: String)
    case ordered(number: String, text: String)
    case blockquote(text: String)
    case codeBlock(text: String)
    case divider
    case paragraph(text: String)
}

/// Parses GitHub release notes and F-Droid descriptions, which can be Markdown, HTML, or a mix of both.
public enum NotesParser {
    /// Parses the inline formatting within a block.
    public static func attributedText(from text: String) -> AttributedString {
        let parsed = (try? AttributedString(
            markdown: text,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )) ?? AttributedString(text)
        guard text.unicodeScalars.contains(where: HTMLTagTranslator.isStyleMarker) else { return parsed }
        return applyingStyleMarkers(in: parsed)
    }

    private static func applyingStyleMarkers(in text: AttributedString) -> AttributedString {
        let intents: [HTMLTagTranslator.Style: InlinePresentationIntent] = [
            .bold: .stronglyEmphasized, .italic: .emphasized, .strikethrough: .strikethrough,
        ]
        var result = AttributedString()
        var active: InlinePresentationIntent = []
        var segmentStart = text.startIndex

        func appendSegment(upTo end: AttributedString.Index) {
            guard segmentStart < end else { return }
            let segment = AttributedString(text[segmentStart..<end])
            result += active.isEmpty ? segment : segment.transformingAttributes(\.inlinePresentationIntent) {
                $0.value = ($0.value ?? []).union(active)
            }
        }

        for index in text.unicodeScalars.indices {
            let scalar = text.unicodeScalars[index]
            guard HTMLTagTranslator.isStyleMarker(scalar) else { continue }
            appendSegment(upTo: index)
            segmentStart = text.unicodeScalars.index(after: index)
            for (style, intent) in intents {
                if scalar == style.opening { active.insert(intent) }
                if scalar == style.closing { active.remove(intent) }
            }
        }
        appendSegment(upTo: text.endIndex)
        return result
    }

    public static func blocks(from notes: String) -> [NotesBlock] {
        let lines = HTMLTagTranslator.translate(notes)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)

        var blocks: [NotesBlock] = []
        var inCodeFence = false
        var codeLines: [String] = []
        var quoteLines: [String] = []

        func flushQuote() {
            if !quoteLines.isEmpty {
                blocks.append(.blockquote(text: quoteLines.joined(separator: "\n")))
                quoteLines.removeAll()
            }
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("```") {
                flushQuote()
                if inCodeFence {
                    blocks.append(.codeBlock(text: codeLines.joined(separator: "\n")))
                    codeLines.removeAll()
                    inCodeFence = false
                } else {
                    inCodeFence = true
                }
                continue
            }

            if inCodeFence {
                codeLines.append(line)
                continue
            }

            if trimmed.hasPrefix("> ") || trimmed == ">" {
                let content = trimmed == ">" ? "" : String(trimmed.dropFirst(2))
                quoteLines.append(content)
                continue
            } else {
                flushQuote()
            }

            if trimmed.isEmpty {
                continue
            } else if trimmed == "---" || trimmed == "***" || trimmed == "___" {
                blocks.append(.divider)
            } else if trimmed.hasPrefix("#### ") {
                blocks.append(.heading(level: 4, text: String(trimmed.dropFirst(5))))
            } else if trimmed.hasPrefix("### ") {
                blocks.append(.heading(level: 3, text: String(trimmed.dropFirst(4))))
            } else if trimmed.hasPrefix("## ") {
                blocks.append(.heading(level: 2, text: String(trimmed.dropFirst(3))))
            } else if trimmed.hasPrefix("# ") {
                blocks.append(.heading(level: 1, text: String(trimmed.dropFirst(2))))
            } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("+ ") {
                blocks.append(.bullet(text: String(trimmed.dropFirst(2))))
            } else if let ordered = parseOrderedItem(trimmed) {
                blocks.append(.ordered(number: ordered.number, text: ordered.text))
            } else {
                blocks.append(.paragraph(text: trimmed))
            }
        }

        flushQuote()
        if inCodeFence && !codeLines.isEmpty {
            blocks.append(.codeBlock(text: codeLines.joined(separator: "\n")))
        }

        return blocks
    }

    private static func parseOrderedItem(_ line: String) -> (number: String, text: String)? {
        guard let dotIndex = line.firstIndex(of: ".") else { return nil }
        let prefix = line[..<dotIndex]
        guard !prefix.isEmpty, prefix.allSatisfy(\.isNumber) else { return nil }
        let afterDot = line.index(after: dotIndex)
        guard afterDot < line.endIndex, line[afterDot] == " " else { return nil }
        let textStart = line.index(after: afterDot)
        return (String(prefix), String(line[textStart...]))
    }
}
