package studio.teleporter.companion

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import studio.teleporter.companion.domain.text.NotesStyle
import studio.teleporter.companion.domain.text.ReleaseNotesFormatter

class ReleaseNotesFormatterTest {
    /** Spells inline styles out, such as `[b:Bold] plain`. */
    private fun render(notes: String): String {
        val formatted = ReleaseNotesFormatter.format(notes)
        val insertions = formatted.spans.flatMap { span ->
            val name = when (val style = span.style) {
                NotesStyle.Bold -> "b"
                NotesStyle.Italic -> "i"
                NotesStyle.Strikethrough -> "s"
                NotesStyle.Code -> "c"
                is NotesStyle.Link -> "→${style.url}"
            }
            val length = span.end - span.start
            listOf(Triple(span.start, 1_000_000 - length, "[$name:"), Triple(span.end, length - 1_000_000, "]"))
        }.sortedWith(compareBy({ it.first }, { it.third != "]" }, { it.second }))
        val result = StringBuilder()
        var position = 0
        for ((at, _, marker) in insertions) {
            result.append(formatted.text, position, at).append(marker)
            position = at
        }
        return result.append(formatted.text.substring(position)).toString()
    }

    @Test
    fun formatsGitHubMarkdown() {
        assertEquals(
            "[b:What's Changed]\n• [b:Fix] crash on [→https://github.com/x/y/pull/1:rotation] by @dev\n• Add [c:foo_bar]\n1. One",
            render("## What's Changed\r\n\r\n* **Fix** crash on [rotation](https://github.com/x/y/pull/1) by @dev\n* Add `foo_bar`\n\n1. One"),
        )
        assertEquals("First\n\nSecond\n\n[b:Title]\nBody", render("First\n\n\nSecond\n---\n# Title\nBody"))
        assertEquals("[i:a] [b:b] [s:c] [i:[b:both]] [b:x [i:y]]", render("*a* __b__ ~~c~~ ***both*** **x *y***"))
        assertEquals("[c:<li>raw</li>\n**x**]\n\nAfter", render("```kotlin\n<li>raw</li>\n**x**\n```\n\nAfter"))
    }

    @Test
    fun formatsFDroidHtml() {
        assertEquals(
            "Improved.\n• [b:Dark theme] contrast\n• [→https://x.org/?a=1&b=2:Translations] & more",
            render("Improved.<br>• <b>Dark theme</b> contrast<br>• <a href=\"https://x.org/?a=1&amp;b=2\">Translations</a> &amp; more"),
        )
        assertEquals(
            "[b:New]\n• First\n• Second [i:item] wrapped\n\nEnd",
            render("<h2>New</h2><ul>\n<li>First</li>\n<li>\n  Second <i>item</i>\n  wrapped\n</li>\n</ul>\nEnd"),
        )
        assertEquals("1. One\n2. Two\nmore\n\nA\n\nB", render("<ol><li>One</li><li><p>Two</p>more</li></ol><p>A</p><p>B</p>"))
        assertEquals("[b:first]\n[b:second] third", render("<b>first\nsecond</b> third"))
        assertEquals("Use [c:a < b]", render("Use <code>a &lt; b</code>"))
    }

    @Test
    fun leavesTextThatOnlyLooksLikeMarkupAlone() {
        val plain = "git checkout <file>, Zeroizing<T> & 1 < 2 > 0, snake_case_name, 2 * 3 * 4, [x] done, a ~ b"
        assertEquals(plain, render(plain))
        assertEquals("never closed\nnext **open", render("<b>never closed\nnext **open"))
        assertEquals("*literal* [c:**]", render("\\*literal\\* `**`"))
        assertEquals("AB a <!-- open", render("A<!-- note\nmore -->B a <!-- open"))
    }

    @Test
    fun onlyLinksToWebAndMail() {
        assertEquals("bad file [→mailto:a@x.org:mail]", render("[bad](javascript:alert(1)) <a href='file:///etc'>file</a> [mail](mailto:a@x.org)"))
        assertEquals("Logo", render("![Logo](https://x.org/logo.png)"))
    }

    @Test
    fun handlesMalformedAndHugeInputQuickly() {
        val inputs = listOf("**a ", "[a", "<b>", "`a ", "<!-- ", "_a ", "```\n", "<a href=\"", "&#x110000;", "<li>", "</b>", "![")
        val start = System.nanoTime()
        inputs.forEach { ReleaseNotesFormatter.format(it.repeat(125_000 / it.length)) }
        assertTrue("Took too long", System.nanoTime() - start < 10_000_000_000)
        assertEquals("", render(" \n\n"))
    }
}
