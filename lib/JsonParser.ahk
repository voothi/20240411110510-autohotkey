#Requires AutoHotkey v2.0
; Bounded zero-dependency pure JSON parser preserving boolean/null/number/string/array/object identity.

class JsonBool {
    __New(val) {
        this.value := val ? true : false
    }
}

class JsonNull {
}

JsonIsBool(val) {
    return val is JsonBool
}

JsonIsNull(val) {
    return val is JsonNull
}

JsonIsNumber(val) {
    return (Type(val) == "Integer" || Type(val) == "Float")
}

JsonIsString(val) {
    return Type(val) == "String"
}

JsonParse(text, maxBytes := 1048576, maxDepth := 32) {
    if Type(text) != "String"
        throw ValueError("JSON input must be a string")
    if StrLen(text) > maxBytes
        throw ValueError("JSON input exceeds byte limit")
    state := { pos: 1, len: StrLen(text), maxDepth: maxDepth, nextSlash: InStr(text, "\", true, 1) }
    _JsonSkipWs(&text, state)
    if state.pos > state.len
        throw ValueError("Empty JSON input")
    value := _JsonParseValue(&text, state, 0)
    _JsonSkipWs(&text, state)
    if state.pos <= state.len
        throw ValueError("Trailing characters after JSON value at position " state.pos)
    return value
}

_JsonSkipWs(&text, state) {
    while state.pos <= state.len {
        ch := SubStr(text, state.pos, 1)
        if (ch == " " || ch == "`t" || ch == "`r" || ch == "`n")
            state.pos += 1
        else
            break
    }
}

_JsonParseValue(&text, state, depth) {
    if depth > state.maxDepth
        throw ValueError("JSON nesting exceeds maximum depth")
    _JsonSkipWs(&text, state)
    if state.pos > state.len
        throw ValueError("Unexpected end of JSON input")
    ch := SubStr(text, state.pos, 1)
    if ch == "{"
        return _JsonParseObject(&text, state, depth + 1)
    if ch == "["
        return _JsonParseArray(&text, state, depth + 1)
    if ch == '"'
        return _JsonParseString(&text, state)
    if ch == "t" || ch == "f" || ch == "n"
        return _JsonParseLiteral(&text, state)
    if ch == "-" || (ch >= "0" && ch <= "9")
        return _JsonParseNumber(&text, state)
    throw ValueError("Unexpected JSON token '" ch "' at position " state.pos)
}

_JsonParseObject(&text, state, depth) {
    obj := Map()
    obj.CaseSense := "On"
    state.pos += 1 ; consume '{'
    _JsonSkipWs(&text, state)
    if state.pos <= state.len && SubStr(text, state.pos, 1) == "}" {
        state.pos += 1
        return obj
    }
    loop {
        _JsonSkipWs(&text, state)
        if state.pos > state.len || SubStr(text, state.pos, 1) != '"'
            throw ValueError("Expected JSON object key string at position " state.pos)
        key := _JsonParseString(&text, state)
        if obj.Has(key)
            throw ValueError("Duplicate JSON object key: " key)
        _JsonSkipWs(&text, state)
        if state.pos > state.len || SubStr(text, state.pos, 1) != ":"
            throw ValueError("Expected ':' after JSON key at position " state.pos)
        state.pos += 1
        obj[key] := _JsonParseValue(&text, state, depth)
        _JsonSkipWs(&text, state)
        if state.pos > state.len
            throw ValueError("Unterminated JSON object")
        sep := SubStr(text, state.pos, 1)
        state.pos += 1
        if sep == "}"
            return obj
        if sep != ","
            throw ValueError("Expected ',' or '}' in JSON object at position " (state.pos - 1))
    }
}

_JsonParseArray(&text, state, depth) {
    arr := []
    state.pos += 1 ; consume '['
    _JsonSkipWs(&text, state)
    if state.pos <= state.len && SubStr(text, state.pos, 1) == "]" {
        state.pos += 1
        return arr
    }
    loop {
        arr.Push(_JsonParseValue(&text, state, depth))
        _JsonSkipWs(&text, state)
        if state.pos > state.len
            throw ValueError("Unterminated JSON array")
        sep := SubStr(text, state.pos, 1)
        state.pos += 1
        if sep == "]"
            return arr
        if sep != ","
            throw ValueError("Expected ',' or ']' in JSON array at position " (state.pos - 1))
    }
}

_JsonParseString(&text, state) {
    startPos := state.pos + 1 ; consume opening '"'
    pos := startPos
    nextQuote := InStr(text, '"', true, pos)
    if !nextQuote
        throw ValueError("Unterminated JSON string")
    nextSlash := state.nextSlash
    if nextSlash && nextSlash < pos
        nextSlash := InStr(text, "\", true, pos)

    if !nextSlash || nextQuote < nextSlash {
        run := (nextQuote > startPos) ? SubStr(text, startPos, nextQuote - startPos) : ""
        if run != "" && RegExMatch(run, "[\x00-\x1F]")
            throw ValueError("Unescaped control character in JSON string")
        state.pos := nextQuote + 1
        state.nextSlash := nextSlash
        return run
    }

    out := ""
    loop {
        if !nextSlash || nextQuote < nextSlash {
            if nextQuote > pos
                out .= SubStr(text, pos, nextQuote - pos)
            rawSpan := SubStr(text, startPos, nextQuote - startPos)
            if RegExMatch(rawSpan, "[\x00-\x1F]")
                throw ValueError("Unescaped control character in JSON string")
            state.pos := nextQuote + 1
            state.nextSlash := nextSlash
            return out
        }
        if nextSlash > pos
            out .= SubStr(text, pos, nextSlash - pos)
        state.pos := nextSlash + 1
        out .= _JsonParseEscape(&text, state)
        pos := state.pos
        if pos > nextQuote {
            nextQuote := InStr(text, '"', true, pos)
            if !nextQuote
                throw ValueError("Unterminated JSON string")
        }
        nextSlash := InStr(text, "\", true, pos)
    }
}

_JsonParseEscape(&text, state) {
    static simple := Map('"', '"', "\", "\", "/", "/", "b", "`b", "f", "`f", "n", "`n", "r", "`r", "t", "`t")
    if state.pos > state.len
        throw ValueError("Truncated JSON string escape")
    esc := SubStr(text, state.pos, 1)
    state.pos += 1
    if simple.Has(esc)
        return simple[esc]
    if esc == "u"
        return _JsonParseUnicodeEscape(&text, state)
    throw ValueError("Invalid JSON escape '\\" esc "'")
}

_JsonReadHex4(&text, state) {
    hex := SubStr(text, state.pos, 4)
    if StrLen(hex) != 4 || !RegExMatch(hex, "^[0-9A-Fa-f]{4}$")
        throw ValueError("Invalid JSON unicode escape")
    state.pos += 4
    return Integer("0x" hex)
}

_JsonParseUnicodeEscape(&text, state) {
    code := _JsonReadHex4(&text, state)
    if (code >= 0xD800 && code <= 0xDBFF) {
        if SubStr(text, state.pos, 2) != "\u"
            throw ValueError("Unpaired high surrogate in JSON string")
        state.pos += 2
        low := _JsonReadHex4(&text, state)
        if (low < 0xDC00 || low > 0xDFFF)
            throw ValueError("Invalid low surrogate in JSON string")
        cp := 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00)
        return Chr(cp)
    }
    if (code >= 0xDC00 && code <= 0xDFFF)
        throw ValueError("Unpaired low surrogate in JSON string")
    return Chr(code)
}

_JsonParseLiteral(&text, state) {
    if SubStr(text, state.pos, 4) == "true" {
        state.pos += 4
        return JsonBool(true)
    }
    if SubStr(text, state.pos, 5) == "false" {
        state.pos += 5
        return JsonBool(false)
    }
    if SubStr(text, state.pos, 4) == "null" {
        state.pos += 4
        return JsonNull()
    }
    throw ValueError("Invalid JSON literal at position " state.pos)
}

_JsonParseNumber(&text, state) {
    if !RegExMatch(text, "A)-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?", &m, state.pos)
        throw ValueError("Invalid JSON number at position " state.pos)
    raw := m[0]
    state.pos += StrLen(raw)
    if InStr(raw, ".") || InStr(raw, "e") || InStr(raw, "E")
        return Float(raw)
    return Integer(raw)
}
