package studio.teleporter.companion.data.fdroid

import java.io.BufferedReader
import java.io.EOFException
import java.io.Reader
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive

/**
 * Zero-dependency RFC 8259 streaming pull-parser for JSON.
 * Allows skipping arbitrary values (e.g. ~5,000 uninstalled F-Droid packages) in O(1) memory
 * while decoding only the packages currently installed on the device.
 */
class PullJsonReader(reader: Reader) {
    private val input = if (reader is BufferedReader) reader else BufferedReader(reader, 16_384)
    private var peeked: Int = -2 // -2 = empty, -1 = EOF

    fun peekNonWhitespace(): Char {
        while (true) {
            val ch = peekRaw()
            if (ch == -1) throw EOFException("Unexpected end of JSON")
            val c = ch.toChar()
            if (c != ' ' && c != '\t' && c != '\r' && c != '\n') return c
            consumeRaw()
        }
    }

    fun beginObject() {
        expectChar('{')
    }

    fun endObject() {
        expectChar('}')
    }

    fun beginArray() {
        expectChar('[')
    }

    fun endArray() {
        expectChar(']')
    }

    fun hasNextInObject(): Boolean {
        val c = peekNonWhitespace()
        return c != '}'
    }

    fun hasNextInArray(): Boolean {
        val c = peekNonWhitespace()
        return c != ']'
    }

    fun consumeCommaIfPresent() {
        if (peekNonWhitespace() == ',') {
            consumeRaw()
        }
    }

    fun nextName(): String {
        val name = nextString()
        expectChar(':')
        return name
    }

    fun nextString(): String {
        expectChar('"')
        val sb = StringBuilder()
        while (true) {
            val ch = consumeRaw()
            if (ch == -1) throw EOFException("Unterminated JSON string")
            val c = ch.toChar()
            when (c) {
                '"' -> return sb.toString()
                '\\' -> {
                    val esc = consumeRaw()
                    if (esc == -1) throw EOFException("Unterminated escape sequence")
                    when (esc.toChar()) {
                        '"' -> sb.append('"')
                        '\\' -> sb.append('\\')
                        '/' -> sb.append('/')
                        'b' -> sb.append('\b')
                        'f' -> sb.append('\u000C')
                        'n' -> sb.append('\n')
                        'r' -> sb.append('\r')
                        't' -> sb.append('\t')
                        'u' -> {
                            val hex = CharArray(4)
                            for (i in 0 until 4) {
                                val h = consumeRaw()
                                if (h == -1) throw EOFException("Unterminated unicode escape")
                                hex[i] = h.toChar()
                            }
                            sb.append(String(hex).toInt(16).toChar())
                        }
                        else -> throw FDroidException.ParseError("Invalid JSON escape: \\${esc.toChar()}")
                    }
                }
                else -> sb.append(c)
            }
        }
    }

    fun nextLong(): Long {
        val token = readPrimitiveToken()
        return token.toLongOrNull()
            ?: token.toDoubleOrNull()?.toLong()
            ?: throw FDroidException.ParseError("Expected integer, got '$token'")
    }

    fun skipValue() {
        when (val c = peekNonWhitespace()) {
            '{' -> {
                beginObject()
                while (hasNextInObject()) {
                    nextName()
                    skipValue()
                    consumeCommaIfPresent()
                }
                endObject()
            }
            '[' -> {
                beginArray()
                while (hasNextInArray()) {
                    skipValue()
                    consumeCommaIfPresent()
                }
                endArray()
            }
            '"' -> skipString()
            else -> readPrimitiveToken()
        }
    }

    fun readJsonElement(): JsonElement = when (val c = peekNonWhitespace()) {
        '{' -> {
            beginObject()
            val map = LinkedHashMap<String, JsonElement>()
            while (hasNextInObject()) {
                val key = nextName()
                map[key] = readJsonElement()
                consumeCommaIfPresent()
            }
            endObject()
            JsonObject(map)
        }
        '[' -> {
            beginArray()
            val list = ArrayList<JsonElement>()
            while (hasNextInArray()) {
                list.add(readJsonElement())
                consumeCommaIfPresent()
            }
            endArray()
            JsonArray(list)
        }
        '"' -> JsonPrimitive(nextString())
        else -> {
            val token = readPrimitiveToken()
            when (token) {
                "null" -> JsonNull
                "true" -> JsonPrimitive(true)
                "false" -> JsonPrimitive(false)
                else -> {
                    token.toLongOrNull()?.let { JsonPrimitive(it) }
                        ?: token.toDoubleOrNull()?.let { JsonPrimitive(it) }
                        ?: throw FDroidException.ParseError("Invalid JSON token '$token'")
                }
            }
        }
    }

    private fun skipString() {
        expectChar('"')
        while (true) {
            val ch = consumeRaw()
            if (ch == -1) throw EOFException("Unterminated JSON string")
            when (ch.toChar()) {
                '"' -> return
                '\\' -> {
                    val esc = consumeRaw()
                    if (esc == -1) throw EOFException("Unterminated escape sequence")
                    if (esc.toChar() == 'u') {
                        repeat(4) {
                            if (consumeRaw() == -1) throw EOFException("Unterminated unicode escape")
                        }
                    }
                }
            }
        }
    }

    private fun readPrimitiveToken(): String {
        val sb = StringBuilder()
        while (true) {
            val ch = peekRaw()
            if (ch == -1) break
            val c = ch.toChar()
            if (c == ',' || c == '}' || c == ']' || c == ' ' || c == '\t' || c == '\r' || c == '\n') {
                break
            }
            consumeRaw()
            sb.append(c)
        }
        if (sb.isEmpty()) throw FDroidException.ParseError("Expected JSON value")
        return sb.toString()
    }

    private fun expectChar(expected: Char) {
        val actual = peekNonWhitespace()
        if (actual != expected) {
            throw FDroidException.ParseError("Expected '$expected' but found '$actual'")
        }
        consumeRaw()
    }

    private fun peekRaw(): Int {
        if (peeked == -2) {
            peeked = input.read()
        }
        return peeked
    }

    private fun consumeRaw(): Int {
        val v = peekRaw()
        peeked = -2
        return v
    }
}
