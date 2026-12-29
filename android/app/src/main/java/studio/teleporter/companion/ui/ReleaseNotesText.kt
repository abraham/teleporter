package studio.teleporter.companion.ui

import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.LinkAnnotation
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.TextLinkStyles
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextDecoration
import studio.teleporter.companion.domain.text.NotesStyle
import studio.teleporter.companion.domain.text.ReleaseNotesFormatter

/** Formats Markdown or HTML release notes for display, using theme colors for links. */
@Composable
internal fun rememberReleaseNotesText(notes: String): AnnotatedString {
    val linkColor = MaterialTheme.colorScheme.primary
    return remember(notes, linkColor) {
        val formatted = ReleaseNotesFormatter.format(notes)
        val linkStyles = TextLinkStyles(SpanStyle(color = linkColor, textDecoration = TextDecoration.Underline))
        buildAnnotatedString {
            append(formatted.text)
            formatted.spans.forEach { (start, end, style) ->
                when (style) {
                    NotesStyle.Bold -> addStyle(SpanStyle(fontWeight = FontWeight.Bold), start, end)
                    NotesStyle.Italic -> addStyle(SpanStyle(fontStyle = FontStyle.Italic), start, end)
                    NotesStyle.Strikethrough ->
                        addStyle(SpanStyle(textDecoration = TextDecoration.LineThrough), start, end)
                    NotesStyle.Code -> addStyle(SpanStyle(fontFamily = FontFamily.Monospace), start, end)
                    is NotesStyle.Link -> addLink(LinkAnnotation.Url(style.url, linkStyles), start, end)
                }
            }
        }
    }
}
