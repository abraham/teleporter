import Foundation
import Testing
@testable import TeleporterCore

@Suite("Release notes & description parser")
struct NotesParserTests {
    /// Describes each block with its inline styles spelled out, such as `- [b:Bold] plain`.
    private func render(_ notes: String) -> [String] {
        NotesParser.blocks(from: notes).map { block in
            switch block {
            case let .heading(level, text): "h\(level) \(inline(text))"
            case let .bullet(text): "- \(inline(text))"
            case let .ordered(number, text): "\(number). \(inline(text))"
            case let .blockquote(text): "> \(inline(text))"
            case let .codeBlock(text): "code \(text)"
            case .divider: "---"
            case let .paragraph(text): inline(text)
            }
        }
    }

    private func inline(_ text: String) -> String {
        let attributed = NotesParser.attributedText(from: text)
        return attributed.runs.map { run in
            let content = String(attributed[run.range].characters)
            let intent = run.inlinePresentationIntent ?? []
            var style = ""
            if intent.contains(.stronglyEmphasized) { style += "b" }
            if intent.contains(.emphasized) { style += "i" }
            if intent.contains(.strikethrough) { style += "s" }
            if intent.contains(.code) { style += "c" }
            if let link = run.link { style += "→\(link.absoluteString)" }
            return style.isEmpty ? content : "[\(style):\(content)]"
        }.joined()
    }

    @Test("HTML used by F-Droid descriptions becomes blocks and styles")
    func rendersHTML() {
        #expect(render("<b>One tree</b>\n\nCopy.\n\n<ul>\n<li>First</li>\n<li>\n  Second <i>item</i>\n  wrapped\n</li>\n</ul>\nF-Droid’s <i>libre</i>.") == [
            "[b:One tree]", "Copy.", "- First", "- Second [i:item]   wrapped", "F-Droid’s [i:libre].",
        ])
        #expect(render("<ol><li>One</li><li>Two<br/>more</li></ol><h2 id=\"x\"><b>Title</b></h2><p>A</p><p>B<br>C</p><hr>") == [
            "1. One", "2. Two\u{2028}more", "h2 [b:Title]", "A", "B", "C", "---",
        ])
        #expect(render("<blockquote><p><b>Important:</b><br/>Read</p></blockquote>After") == ["> [b:Important:]\nRead", "After"])
        #expect(render("<pre><code>a &lt; b\n  *c*</code></pre>Use <code>x_y_z &amp;</code>") == ["code a < b\n  *c*", "Use [c:x_y_z &]"])
    }

    @Test("Styles work where Markdown emphasis would not, and combine with Markdown")
    func stylesMixWithMarkdown() {
        #expect(render("<b>Note:</b>text <b> spaced </b>end") == ["[b:Note:]text [b: spaced ]end"])
        #expect(render("* <b>one</b> **two**\n<b>1. Numbered</b>\n<b><i>both</i> **x**</b>") == [
            "- [b:one] [b:two]", "1. [b:Numbered]", "[bi:both][b: x]",
        ])
        #expect(render("<b>first\nsecond</b> third") == ["[b:first]", "[b:second] third"])
        #expect(render("<b>never closed\nnext") == ["never closed", "next"])
    }

    @Test("Links keep their text, and only web and mail links are clickable")
    func links() {
        #expect(render("See <a href=\"https://x.org/?a=1&amp;b=2\" target=\"_blank\">the [best] site</a>.") == [
            "See [→https://x.org/?a=1&b=2:the [best] site].",
        ])
        #expect(render("<a href='mailto:a@x.org'>mail</a> <a href=\"javascript:alert(1)\">bad</a> <a href=\"file:///etc\">file</a>") == [
            "[→mailto:a@x.org:mail] bad file",
        ])
        #expect(render("<a href=\"https://x.org/>unquoted</a> rest") == ["[→https://x.org/:unquoted] rest"])
    }

    @Test("Text that only looks like HTML, and Markdown code, stay as written")
    func preservesNonHTML() {
        #expect(render("git checkout <file>, Zeroizing<T> & 1 < 2 > 0") == ["git checkout <file>, Zeroizing<T> & 1 < 2 > 0"])
        #expect(render("Use `<b>` here\n```\n<li>raw</li>\n```") == ["Use [c:<b>] here", "code <li>raw</li>"])
    }

    @Test("Comments are hidden without swallowing the text around them")
    func comments() {
        #expect(render("A<!-- note\nmore -->B") == ["AB"])
        #expect(render("<!-->\nshown\n<!-->\nalso shown") == ["shown", "also shown"])
        #expect(render("a <!-- never closed") == ["a <!-- never closed"])
    }
}
