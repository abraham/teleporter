package studio.teleporter.companion.domain.text

/** Plain [text] with the inline styles that apply to it. */
data class FormattedNotes(val text: String, val spans: List<NotesSpan>)

data class NotesSpan(val start: Int, val end: Int, val style: NotesStyle)

sealed interface NotesStyle {
    data object Bold : NotesStyle
    data object Italic : NotesStyle
    data object Strikethrough : NotesStyle
    data object Code : NotesStyle
    data class Link(val url: String) : NotesStyle
}

/**
 * Formats GitHub release notes and F-Droid changelogs, which can be Markdown, HTML, or a mix of both. Follows the
 * same rules as `NotesParser` in Teleporter Studio: only known tags are interpreted, so `<file>` or `Zeroizing<T>`
 * stay as written, and code is shown literally.
 */
object ReleaseNotesFormatter {
    fun format(source: String): FormattedNotes = NotesScanner(source.replace("\r\n", "\n")).run()
}

private class NotesScanner(private val source: String) {
    private enum class LineKind { TEXT, HEADING, LIST_ITEM, CODE }

    private class Line(val kind: LineKind, val text: String, val spans: List<NotesSpan>, val blankBefore: Boolean)

    /** Markdown formatting that ends at [at], after which scanning continues from [resumeAt]. */
    private class Closer(val at: Int, val resumeAt: Int, val style: NotesStyle?)

    private class HtmlTag(val name: String, val isClosing: Boolean, val attributes: String, val end: Int)

    private val lastClosingTag: Map<String, Int> =
        CLOSING_TAG.findAll(source).associate { it.groupValues[1].lowercase() to it.range.first }
    private val lastCommentEnd = source.lastIndexOf("-->")

    private val lines = mutableListOf<Line>()
    private val text = StringBuilder()
    private val spans = mutableListOf<NotesSpan>()
    private var kind = LineKind.TEXT
    /** Length of the bullet or number at the start of the line. */
    private var prefixLength = 0
    private var blankBefore = false

    private val openStyles = mutableListOf<Pair<NotesStyle, Int>>()
    private val closers = ArrayDeque<Closer>()
    private val lists = ArrayDeque<ListState>()

    /** Inside an HTML list item or heading, where source line breaks are only whitespace. */
    private var enclosingTag: String? = null
    private var index = 0
    private var atLineStart = true

    private class ListState(val isOrdered: Boolean, var count: Int = 0)

    fun run(): FormattedNotes {
        while (index < source.length) {
            if (atLineStart && enclosingTag == null && scanBlockMarker()) continue
            scanInline()
        }
        endLine()
        return join()
    }

    // Blocks

    /** Consumes a Markdown marker at the start of a line. Returns false when there is none. */
    private fun scanBlockMarker(): Boolean {
        atLineStart = false
        while (index < source.length && (source[index] == ' ' || source[index] == '\t')) index++
        if (source.startsWith("```", index)) {
            scanFence()
            return true
        }
        val lineEnd = lineEnd(index)
        if (source.substring(index, minOf(lineEnd, index + MAX_DIVIDER_LENGTH)).trim() in DIVIDERS) {
            endLine()
            blankBefore = true
            index = minOf(lineEnd + 1, source.length)
            atLineStart = true
            return true
        }
        val marker = BLOCK_MARKER.matchAt(source, index) ?: return false
        when (marker.groupValues[1].first()) {
            '#' -> kind = LineKind.HEADING
            '>' -> atLineStart = true
            '-', '*', '+' -> startListItem(BULLET)
            else -> startListItem(marker.groupValues[1] + " ")
        }
        index = marker.range.last + 1
        return true
    }

    private fun scanFence() {
        val bodyStart = minOf(lineEnd(index) + 1, source.length)
        val fenceEnd = CLOSING_FENCE.find(source, bodyStart)
        addCodeBlock(source.substring(bodyStart, fenceEnd?.range?.first ?: source.length))
        index = fenceEnd?.let { it.range.last + 1 } ?: source.length
    }

    private fun addCodeBlock(code: String) {
        endLine()
        code.trim('\n').takeIf { it.isNotBlank() }?.let {
            lines += Line(LineKind.CODE, it, listOf(NotesSpan(0, it.length, NotesStyle.Code)), blankBefore)
            blankBefore = false
        }
        atLineStart = true
    }

    private fun startListItem(prefix: String) {
        kind = LineKind.LIST_ITEM
        text.append(prefix)
        prefixLength = text.length
    }

    // Inline content

    private fun scanInline() {
        val closer = closers.lastOrNull()
        if (closer != null && index >= closer.at) {
            closers.removeLast()
            closer.style?.let(::closeStyle)
            index = closer.resumeAt
            return
        }
        when (val char = source[index]) {
            '\n' -> {
                index++
                if (enclosingTag != null) append(" ") else endSourceLine()
            }
            '\\' -> {
                val next = source.getOrNull(index + 1)
                if (next != null && next in ESCAPABLE) index++
                appendCurrent()
            }
            '`' -> scanCodeSpan()
            '<' -> scanAngleBracket()
            '&' -> scanEntity()
            '[' -> if (!scanLink(textStart = index + 1)) appendCurrent()
            '!' -> if (source.getOrNull(index + 1) != '[' || !scanLink(textStart = index + 2, isImage = true)) {
                appendCurrent()
            }
            '*', '_', '~' -> if (!scanEmphasis(char)) appendCurrent()
            else -> appendCurrent()
        }
    }

    private fun appendCurrent() {
        append(source[index].toString())
        index++
    }

    private fun append(content: String) {
        if (content.isBlank() && (text.isEmpty() || text.last().isWhitespace())) return
        text.append(content)
    }

    private fun scanCodeSpan() {
        val fence = source.substring(index, runEnd(index))
        val contentStart = index + fence.length
        val lineEnd = lineEnd(index)
        var end = source.indexOf(fence, contentStart)
        while (end in contentStart until lineEnd && runEnd(end) - end != fence.length) {
            end = source.indexOf(fence, runEnd(end))
        }
        if (end !in contentStart until lineEnd) {
            append(fence)
            index = contentStart
            return
        }
        appendCode(source.substring(contentStart, end).trim())
        index = end + fence.length
    }

    private fun appendCode(code: String) {
        val start = text.length
        text.append(code)
        spans += NotesSpan(start, text.length, NotesStyle.Code)
    }

    private fun scanEmphasis(char: Char): Boolean {
        val length = if (source.getOrNull(index + 1) == char) 2 else 1
        if (char == '~' && length == 1) return false
        val contentStart = index + length
        if (source.getOrNull(contentStart)?.isWhitespace() != false) return false
        if (char == '_' && index > 0 && source[index - 1].isLetterOrDigit()) return false

        val limit = minOf(lineEnd(index), index + MAX_INLINE_LENGTH, closers.lastOrNull()?.at ?: Int.MAX_VALUE)
        var end = contentStart
        while (end < limit) {
            if (source[end] != char) {
                end++
                continue
            }
            val runEnd = minOf(runEnd(end), limit)
            val closes = end > contentStart && !source[end - 1].isWhitespace() &&
                (runEnd - end == length || runEnd - end >= 3) &&
                (char != '_' || source.getOrNull(runEnd)?.isLetterOrDigit() != true)
            if (closes) {
                val style = when {
                    char == '~' -> NotesStyle.Strikethrough
                    length == 2 -> NotesStyle.Bold
                    else -> NotesStyle.Italic
                }
                // In `***both***` the inner style closes first, so the outer one takes the end of the run.
                openStyle(style)
                closers.addLast(Closer(at = runEnd - length, resumeAt = runEnd, style = style))
                index = contentStart
                return true
            }
            end = runEnd
        }
        return false
    }

    private fun scanLink(textStart: Int, isImage: Boolean = false): Boolean {
        val limit = minOf(lineEnd(textStart), textStart + MAX_INLINE_LENGTH, closers.lastOrNull()?.at ?: Int.MAX_VALUE)
        var depth = 1
        var textEnd = textStart
        while (textEnd < limit) {
            when (source[textEnd]) {
                '\\' -> textEnd++
                '[' -> depth++
                ']' -> if (--depth == 0) break
            }
            textEnd++
        }
        if (textEnd >= limit) return false
        val target = LINK_TARGET.matchAt(source, textEnd + 1) ?: return false
        val link = if (isImage) null else webLink(target.groupValues[1])
        link?.let(::openStyle)
        closers.addLast(Closer(at = textEnd, resumeAt = target.range.last + 1, style = link))
        index = textStart
        return true
    }

    private fun scanEntity() {
        val match = ENTITY.matchAt(source, index)
        val decoded = match?.let(::decodeEntity)
        if (match == null || decoded == null) {
            appendCurrent()
        } else {
            append(decoded)
            index = match.range.last + 1
        }
    }

    // HTML

    private fun scanAngleBracket() {
        if (source.startsWith("<!--", index) && index + 2 <= lastCommentEnd) {
            // `<!-->` is a complete, empty comment, so its opening dashes also count towards the end.
            index = source.indexOf("-->", index + 2) + 3
            return
        }
        val autolink = AUTOLINK.matchAt(source, index)
        if (autolink != null) {
            val url = autolink.groupValues[1]
            val start = text.length
            text.append(url)
            spans += NotesSpan(start, text.length, NotesStyle.Link(url))
            index = autolink.range.last + 1
            return
        }
        val tag = parseTag()
        if (tag == null) {
            appendCurrent()
            return
        }
        val tagStart = index
        index = tag.end
        applyTag(tag, tagStart)
    }

    private fun parseTag(): HtmlTag? {
        val match = TAG_NAME.matchAt(source, index) ?: return null
        val name = match.groupValues[2].lowercase()
        if (name !in KNOWN_TAGS) return null
        val attributesStart = match.range.last + 1
        // A missing closing quote would otherwise leave the tag visible or swallow the text after it.
        val end = tagEnd(attributesStart, respectQuotes = true) ?: tagEnd(attributesStart, respectQuotes = false)
            ?: return null
        return HtmlTag(name, match.groupValues[1].isNotEmpty(), source.substring(attributesStart, end), end + 1)
    }

    private fun tagEnd(start: Int, respectQuotes: Boolean): Int? {
        var quote: Char? = null
        for (i in start until source.length) {
            val char = source[i]
            when {
                char == '<' -> return null
                quote != null -> if (char == quote) quote = null
                respectQuotes && (char == '"' || char == '\'') -> quote = char
                char == '>' -> return i
            }
        }
        return null
    }

    private fun applyTag(tag: HtmlTag, tagStart: Int) {
        if (tag.name in CODE_TAGS) {
            if (!tag.isClosing) scanHtmlCode(tag)
            return
        }
        if (tag.name in BLOCK_TAGS) breakParagraph()

        HTML_STYLES[tag.name]?.let { style ->
            // An unclosed tag would otherwise style the whole rest of the text.
            if (tag.isClosing) closeStyle(style) else if (isClosedAfter(tag.name, tagStart)) openStyle(style)
            if (tag.name == "summary" && tag.isClosing) breakParagraph()
            return
        }

        when (tag.name) {
            "a" -> if (tag.isClosing) {
                openStyles.lastOrNull { it.first is NotesStyle.Link }?.let { closeStyle(it.first) }
            } else if (isClosedAfter("a", tagStart)) {
                HREF.find(tag.attributes)?.groupValues?.drop(1)?.firstOrNull { it.isNotEmpty() }
                    ?.let { webLink(decodeEntities(it)) }
                    ?.let(::openStyle)
            }
            "br" -> breakLine()
            "hr" -> breakParagraph()
            "ul", "ol" -> {
                endBlock()
                if (!tag.isClosing) lists.addLast(ListState(tag.name == "ol")) else lists.removeLastOrNull()
                if (lists.isEmpty()) blankBefore = true
            }
            "li" -> {
                endBlock()
                if (!tag.isClosing) {
                    val list = lists.lastOrNull()
                    startListItem(if (list?.isOrdered == true) "${++list.count}. " else BULLET)
                    atLineStart = false
                    if (listOf("li", "ul", "ol").any { isClosedAfter(it, tagStart) }) enclosingTag = "li"
                }
            }
            "blockquote" -> breakParagraph()
            "h1", "h2", "h3", "h4", "h5", "h6" -> {
                breakParagraph()
                if (!tag.isClosing && isClosedAfter(tag.name, tagStart)) {
                    kind = LineKind.HEADING
                    atLineStart = false
                    enclosingTag = tag.name
                }
            }
        }
    }

    private fun scanHtmlCode(tag: HtmlTag) {
        if (!isClosedAfter(tag.name, index)) return
        val end = source.indexOf("</${tag.name}", index, ignoreCase = true)
        val raw = source.substring(index, end)
        val code = decodeEntities(raw.replace(LINE_BREAK_TAG, "\n").replace(ANY_KNOWN_TAG, ""))
        index = source.indexOf('>', end).let { if (it < 0) source.length else it + 1 }
        if (tag.name == "pre" || ('\n' in code && enclosingTag == null)) {
            addCodeBlock(code)
        } else {
            code.replace('\n', ' ').trim().takeIf { it.isNotEmpty() }?.let(::appendCode)
        }
    }

    private fun isClosedAfter(name: String, position: Int): Boolean = (lastClosingTag[name] ?: -1) > position

    // Styles

    private fun openStyle(style: NotesStyle) {
        openStyles += style to text.length
    }

    private fun closeStyle(style: NotesStyle) {
        val position = openStyles.indexOfLast { it.first == style }
        if (position < 0) return
        addSpan(openStyles.removeAt(position))
    }

    private fun addSpan(open: Pair<NotesStyle, Int>) {
        val (style, start) = open
        if (start < text.length) spans += NotesSpan(start, text.length, style)
    }

    // Lines

    private fun endSourceLine() {
        if (text.isBlank()) blankBefore = true
        endLine()
        atLineStart = true
    }

    private fun breakLine() {
        val continuedKind = kind
        endLine()
        if (enclosingTag != null) kind = continuedKind else atLineStart = true
    }

    /** Separates paragraphs, or continues on the next line within a list item. */
    private fun breakParagraph() {
        if (enclosingTag == "li") {
            if (text.length > prefixLength) breakLine()
        } else {
            endBlock()
            blankBefore = true
        }
    }

    private fun endBlock() {
        enclosingTag = null
        endLine()
        atLineStart = true
    }

    private fun endLine() {
        openStyles.forEach(::addSpan)
        val content = text.trimEnd().toString()
        if (content.length > prefixLength) {
            if (kind == LineKind.HEADING) spans += NotesSpan(0, content.length, NotesStyle.Bold)
            val visible = spans.map { it.copy(end = minOf(it.end, content.length)) }.filter { it.start < it.end }
            lines += Line(kind, content, visible, blankBefore)
            blankBefore = false
        }
        text.clear()
        spans.clear()
        kind = LineKind.TEXT
        prefixLength = 0
        openStyles.replaceAll { it.first to 0 }
    }

    /** Keeps paragraphs apart but drops blank lines after headings and between list items. */
    private fun join(): FormattedNotes {
        val result = StringBuilder()
        val resultSpans = mutableListOf<NotesSpan>()
        lines.forEachIndexed { position, line ->
            val previous = lines.getOrNull(position - 1)
            if (previous != null) {
                result.append('\n')
                val isTight = previous.kind == LineKind.HEADING ||
                    (previous.kind == LineKind.LIST_ITEM && line.kind == LineKind.LIST_ITEM)
                if ((line.blankBefore || line.kind == LineKind.HEADING) && !isTight) result.append('\n')
            }
            val offset = result.length
            line.spans.mapTo(resultSpans) { it.copy(start = it.start + offset, end = it.end + offset) }
            result.append(line.text)
        }
        return FormattedNotes(result.toString(), resultSpans)
    }

    private fun lineEnd(from: Int): Int = source.indexOf('\n', from).let { if (it < 0) source.length else it }

    private fun runEnd(from: Int): Int {
        var end = from
        while (end < source.length && source[end] == source[from]) end++
        return end
    }

    private companion object {
        const val BULLET = "• "
        const val MAX_INLINE_LENGTH = 1_000
        const val MAX_DIVIDER_LENGTH = 16
        const val ESCAPABLE = "\\`*_{}[]()#+-.!~<>|&"

        val DIVIDERS = setOf("---", "***", "___")
        val BLOCK_MARKER = Regex("""(#{1,6}|>|[-*+]|\d{1,9}\.)(?: +|(?=\n))""")
        val CLOSING_FENCE = Regex("""(?m)^[ \t]*```[^\n]*$""")
        val LINK_TARGET = Regex("""\(\s*<?([^\s<>()]*(?:\([^\s<>()]*\)[^\s<>()]*)*)>?(?:\s+"[^"\n]*")?\s*\)""")
        val AUTOLINK = Regex("""<(https?://[^\s<>]+)>""")
        val WEB_LINK = Regex("""(?i)(?:https?://|mailto:)[^\s<>]+""")

        val TAG_NAME = Regex("""<(/?)([a-zA-Z][a-zA-Z0-9]*)(?=[\s/>])""")
        val CLOSING_TAG = Regex("""</([a-zA-Z][a-zA-Z0-9]*)\s*>""")
        val HREF = Regex("""(?i)(?:^|\s)href\s*=\s*(?:"([^"]*)"|'([^']*)'|["']?([^\s"']+))""")
        val LINE_BREAK_TAG = Regex("""(?i)<br\s*/?>""")
        val HTML_STYLES = mapOf(
            "b" to NotesStyle.Bold, "strong" to NotesStyle.Bold, "summary" to NotesStyle.Bold,
            "i" to NotesStyle.Italic, "em" to NotesStyle.Italic, "cite" to NotesStyle.Italic,
            "s" to NotesStyle.Strikethrough, "strike" to NotesStyle.Strikethrough, "del" to NotesStyle.Strikethrough,
        )
        val BLOCK_TAGS = setOf("p", "div", "details", "summary", "center")
        val CODE_TAGS = setOf("code", "tt", "pre")
        val KNOWN_TAGS = HTML_STYLES.keys + BLOCK_TAGS + CODE_TAGS +
            setOf("a", "br", "hr", "ul", "ol", "li", "blockquote", "h1", "h2", "h3", "h4", "h5", "h6") +
            // Recognized but dropped, keeping their content.
            setOf("u", "big", "small", "font", "span", "sup", "sub", "img")
        val ANY_KNOWN_TAG = Regex("""(?i)</?(?:${KNOWN_TAGS.joinToString("|")})(?:\s[^<>]*)?/?>""")

        val ENTITY = Regex("""&(?:#(\d{1,7})|#[xX]([0-9a-fA-F]{1,6})|([a-zA-Z]+));""")
        val NAMED_ENTITIES = mapOf(
            "amp" to "&", "lt" to "<", "gt" to ">", "quot" to "\"", "apos" to "'", "nbsp" to "\u00A0",
            "ndash" to "–", "mdash" to "—", "hellip" to "…", "bull" to "•",
            "lsquo" to "‘", "rsquo" to "’", "ldquo" to "“", "rdquo" to "”",
        )

        /** Only web and mail links are clickable. */
        fun webLink(url: String): NotesStyle.Link? = url.trim().takeIf(WEB_LINK::matches)?.let(NotesStyle::Link)

        fun decodeEntities(text: String): String = ENTITY.replace(text) { decodeEntity(it) ?: it.value }

        fun decodeEntity(match: MatchResult): String? {
            val (decimal, hex, name) = match.destructured
            if (name.isNotEmpty()) return NAMED_ENTITIES[name]
            val codePoint = decimal.toIntOrNull() ?: hex.toIntOrNull(16) ?: return null
            val isValid = Character.isValidCodePoint(codePoint) && codePoint !in 0xD800..0xDFFF && codePoint != 0
            return if (isValid) String(Character.toChars(codePoint)) else null
        }
    }
}
