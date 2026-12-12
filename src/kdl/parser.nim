## KDL v2 Parser - Single-pass recursive descent parser
##
## This is a complete rewrite of the KDL parser based on kdl-rs's proven
## architecture. It uses a hand-rolled recursive descent approach that closely
## mirrors the Winnow combinator patterns from kdl-rs.

import std/[algorithm, strutils, unicode, options]
import bigints
import ./types
import ./nodes
import ./combinator
import ./new_error

# Forward declarations
proc nodes(p: Parser): ParseResult[seq[KdlNode]]

# Helper functions moved to top to avoid type inference issues

proc parseDecimalDigits(p: Parser, allowSign: bool = true): ParseResult[string] =
  var numStr = ""
  if allowSign and not p.atEnd() and (p.source[p.pos] == '+' or p.source[p.pos] == '-'):
    numStr.add(p.source[p.pos])
    p.advance()

  # Must start with a digit (not underscore)
  if p.atEnd() or p.source[p.pos] notin Digits:
    return ParseResult[string](ok: false)

  let digitStart = p.pos
  while not p.atEnd():
    let c = p.source[p.pos]
    if c in Digits:
      numStr.add(c)
      p.advance()
    elif c == '_':
      p.advance()
    else:
      break
  if p.pos == digitStart:
    return ParseResult[string](ok: false)
  return ParseResult[string](ok: true, value: numStr, endPos: p.pos)

proc parseDecimalDigitsInt(p: Parser, allowSign: bool = true): ParseResult[int64] =
  ## Parses a decimal as int64 without allocating. Fails, consuming nothing,
  ## if the value overflows, so the caller can fall back to BigInt.
  let start = p.pos
  var magnitude: uint64 = 0
  var isNegative = false

  if allowSign and not p.atEnd() and (p.source[p.pos] == '+' or p.source[p.pos] == '-'):
    isNegative = (p.source[p.pos] == '-')
    p.advance()

  if p.atEnd() or p.source[p.pos] notin Digits:
    p.pos = start
    return ParseResult[int64](ok: false)

  # int64 holds magnitudes up to 2^63 - 1, or 2^63 when negative
  let limit = if isNegative: uint64(high(int64)) + 1 else: uint64(high(int64))

  while not p.atEnd():
    let c = p.source[p.pos]
    if c in Digits:
      let digit = uint64(ord(c) - ord('0'))
      if magnitude > (limit - digit) div 10:
        p.pos = start
        return ParseResult[int64](ok: false)
      magnitude = magnitude * 10 + digit
      p.advance()
    elif c == '_':
      p.advance()
    else:
      break

  let value =
    if not isNegative: int64(magnitude)
    elif magnitude == uint64(high(int64)) + 1: low(int64)
    else: -int64(magnitude)

  return ParseResult[int64](ok: true, value: value, endPos: p.pos)

proc slashdash(p: Parser): bool =
  p.tryStr("/-").ok

# Character-level parsers. These consume input and report success; none of
# them allocate.

proc newline(p: Parser): bool =
  ## Consumes one newline: CRLF, CR, LF, NEL, VT, FF, LS, or PS.
  if p.atEnd():
    return false
  case p.source[p.pos]
  of '\n', '\x0B', '\x0C':
    p.pos += 1
  of '\r':
    p.pos += (if p.pos + 1 < p.source.len and p.source[p.pos + 1] == '\n': 2 else: 1)
  of '\xC2':
    if not p.lookingAt("\u0085"):
      return false
    p.pos += 2
  of '\xE2':
    if not (p.lookingAt("\u2028") or p.lookingAt("\u2029")):
      return false
    p.pos += 3
  else:
    return false
  true

proc unicodeSpace(p: Parser): bool =
  ## Consumes one Unicode space character.
  if p.atEnd():
    return false
  let c = p.source[p.pos]
  if c == ' ' or c == '\t':
    p.pos += 1
    return true
  if c.ord < 0x80:
    return false
  let r = p.source.runeAt(p.pos)
  if isUnicodeSpace(r):
    p.pos += r.size
    return true
  false

proc singleLineComment(p: Parser): bool =
  ## Consumes a // comment, up to but not including the newline.
  if not p.tryStr("//").ok:
    return false
  while not p.atEnd() and p.source[p.pos] notin {'\n', '\r'}:
    p.pos += 1
  true

proc multiLineComment(p: Parser): bool =
  ## Consumes a /* */ comment, which may nest.
  if not p.tryStr("/*").ok:
    return false

  var depth = 1
  while not p.atEnd() and depth > 0:
    if p.lookingAt("/*"):
      p.advance(2)
      depth += 1
    elif p.lookingAt("*/"):
      p.advance(2)
      depth -= 1
    else:
      p.advance()

  if depth > 0:
    p.addError("Unclosed multi-line comment", "expected */")
    return false
  true

proc ws(p: Parser): bool =
  ## Consumes one Unicode space or multi-line comment.
  unicodeSpace(p) or multiLineComment(p)

proc wss(p: Parser) =
  ## Consumes zero or more whitespace.
  while ws(p):
    discard

proc wsp(p: Parser): bool =
  ## Consumes one or more whitespace.
  if not ws(p):
    return false
  wss(p)
  true

proc lineSpace(p: Parser): bool =
  ## Consumes a newline, whitespace, or single-line comment.
  newline(p) or ws(p) or singleLineComment(p)

proc escline(p: Parser): bool =
  ## Consumes a line continuation: \ then optional whitespace and comment,
  ## then a newline or the end of input.
  let start = p.pos
  if not p.tryChar('\\').ok:
    return false

  wss(p)
  discard singleLineComment(p)

  if newline(p):
    wss(p)
    return true
  if p.atEnd():
    return true

  p.pos = start
  false

proc nodeSpace(p: Parser): bool =
  ## Consumes node-space: (ws* escline ws*) | ws+
  let start = p.pos
  wss(p)
  if escline(p):
    wss(p)
    return true
  p.pos = start
  wsp(p)

# String parsing

proc resolveEscapeSequence(escSeq: string): string =
  ## Resolves a stored escape sequence (e.g., "\\n" -> newline)
  ## This is called AFTER dedentation for multiline strings
  if escSeq.len < 2 or escSeq[0] != '\\':
    return escSeq

  let c = escSeq[1]
  case c
  of 'n': return "\n"
  of 'r': return "\r"
  of 't': return "\t"
  of '\\': return "\\"
  of '"': return "\""
  of 'b': return "\b"
  of 'f': return "\f"
  of 's': return " "
  of 'u':
    # Unicode escape: \u{HEXDIGITS}
    if escSeq.len > 3 and escSeq[2] == '{':
      let closeBrace = escSeq.find('}', 3)
      if closeBrace > 3:
        let hexDigits = escSeq[3..<closeBrace]
        try:
          let codepoint = parseHexInt(hexDigits)
          if codepoint <= 0x10FFFF:
            return Rune(codepoint).toUTF8
        except:
          discard
    return escSeq  # Invalid, return as-is
  else:
    return escSeq  # Unknown escape, return as-is

proc resolveNonWhitespaceEscapes(s: string): string =
  ## Resolves all non-whitespace escapes in a string after dedentation
  ## This implements the KDL v2 spec requirement to resolve non-whitespace
  ## escapes AFTER dedentation and blank line detection
  result = ""
  var i = 0
  while i < s.len:
    if s[i] == '\\' and i + 1 < s.len:
      # Check if this is an escape we should resolve
      let next = s[i + 1]
      if next in {'n', 'r', 't', '\\', '"', 'b', 'f', 's', 'u'}:
        # Find the full escape sequence
        var escSeq = "\\"
        i += 1
        escSeq.add(s[i])
        i += 1

        # For \u{...}, include the full sequence
        if next == 'u' and i < s.len and s[i] == '{':
          escSeq.add(s[i])
          i += 1
          while i < s.len and s[i] != '}':
            escSeq.add(s[i])
            i += 1
          if i < s.len:  # Include closing }
            escSeq.add(s[i])
            i += 1

        result.add(resolveEscapeSequence(escSeq))
      else:
        # Not a valid escape, keep backslash
        result.add(s[i])
        i += 1
    else:
      result.add(s[i])
      i += 1

proc escapedCharMultiline(p: Parser): ParseResult[string] =
  ## Parses escape in multiline string - only resolves whitespace escapes immediately
  ## Other escapes are stored literally for later resolution (per KDL v2 spec)
  if not p.tryChar('\\').ok:
    return failure[string]()

  if p.atEnd():
    p.unexpectedEof("escape sequence")
    return failure[string]()

  let c = p.source[p.pos]

  # Check if this is a whitespace escape (must be resolved immediately)
  if c in {' ', '\t', '\n', '\r'}:
    p.advance()
    # Whitespace escape: consume all following whitespace
    while not p.atEnd():
      let ch = p.source[p.pos]
      if ch in {' ', '\t', '\n', '\r'}:
        p.advance()
      else:
        break
    return success("", p.pos)

  # For non-whitespace escapes, store literally for later resolution
  p.advance()

  # Validate it's a known escape sequence
  if c in {'n', 'r', 't', '\\', '"', 'b', 'f', 's'}:
    return success("\\" & $c, p.pos)
  elif c == 'u':
    # Store \u{...} literally
    var escSeq = "\\u"
    if not p.atEnd() and p.source[p.pos] == '{':
      escSeq.add('{')
      p.advance()
      while not p.atEnd() and p.source[p.pos] != '}':
        escSeq.add(p.source[p.pos])
        p.advance()
      if not p.atEnd() and p.source[p.pos] == '}':
        escSeq.add('}')
        p.advance()
    return success(escSeq, p.pos)
  else:
    p.addError("Invalid escape sequence: \\" & $c)
    return failure[string]()

proc escapedChar(p: Parser): ParseResult[string] =
  ## Parses an escaped character sequence (for single-line strings)
  if not p.tryChar('\\').ok:
    return failure[string]()

  if p.atEnd():
    p.unexpectedEof("escape sequence")
    return failure[string]()

  let c = p.source[p.pos]
  p.advance()

  case c
  of 'n': return success("\n", p.pos)
  of 'r': return success("\r", p.pos)
  of 't': return success("\t", p.pos)
  of '\\': return success("\\", p.pos)
  of '"': return success("\"", p.pos)
  of 'b': return success("\b", p.pos)
  of 'f': return success("\f", p.pos)
  of 's': return success(" ", p.pos)
  of 'u':
    # Unicode escape: \u{HEXDIGITS}
    if not p.expect('{').ok:
      p.addError("Expected '{' after \\u")
      return failure[string]()

    var hexDigits = ""
    while not p.atEnd() and p.source[p.pos] != '}':
      let c = p.source[p.pos]
      if c in HexDigits:
        hexDigits.add(c)
        p.advance()
      else:
        break

    if not p.expect('}').ok:
      p.addError("Expected '}' after Unicode escape")
      return failure[string]()

    if hexDigits.len == 0 or hexDigits.len > 6:
      p.addError("Invalid Unicode escape length")
      return failure[string]()

    try:
      let codepoint = parseHexInt(hexDigits)
      if codepoint > 0x10FFFF:
        p.addError("Unicode code point too large")
        return failure[string]()
      # KDL v2 spec: Reject Unicode surrogates (U+D800-U+DFFF)
      if codepoint >= 0xD800 and codepoint <= 0xDFFF:
        p.addError("Unicode surrogates (U+D800..U+DFFF) not allowed in escape sequences")
        return failure[string]()
      # Escapes may encode code points that are disallowed as literals.
      return success(Rune(codepoint).toUTF8, p.pos)
    except:
      p.addError("Invalid Unicode escape")
      return failure[string]()
  of ' ', '\t', '\n', '\r':
    # Whitespace escape: backslash followed by whitespace consumes all following whitespace
    # This is used for line continuation in strings
    # The backslash and all following whitespace are discarded
    while not p.atEnd():
      let ch = p.source[p.pos]
      if ch in {' ', '\t', '\n', '\r'}:
        p.advance()
      else:
        break
    return success("", p.pos)
  else:
    p.addError("Invalid escape sequence: \\" & $c)
    return failure[string]()

proc quotedString(p: Parser): ParseResult[KdlVal] =
  ## Parses a quoted string: "..." or """..."""
  if not p.tryChar('"').ok:
    return failure[KdlVal]()

  # Check for multiline string (""")
  let isMultiline = p.lookingAt("\"\"")
  if isMultiline:
    p.advance(2)  # consume the other two quotes

    # Must have at least one newline after opening """
    let nlRes = newline(p)
    if not nlRes:
      p.addError("Multiline string must start with a newline")
      return failure[KdlVal]()

    # Collect lines
    var lines = newSeqOfCap[string](16)  # Pre-allocate for typical multiline strings
    var currentLine = ""

    while not p.atEnd():
      let c = p.source[p.pos]

      # Check for closing """
      if c == '"':
        if p.lookingAt("\"\"\""):
          # KDL v2: The closing delimiter line must only contain whitespace before """
          # Check if currentLine has any non-whitespace content
          var hasNonWhitespace = false
          var pos = 0
          while pos < currentLine.len:
            let r = currentLine.runeAt(pos)
            if not isUnicodeSpace(r):
              hasNonWhitespace = true
              break
            pos += r.size

          if hasNonWhitespace:
            p.addError("Closing delimiter line must only contain whitespace before \"\"\"")
            return failure[KdlVal]()

          p.advance(3)
          # Add the current line (might be closing line with indent)
          lines.add(currentLine)
          # Dedent based on last line's indentation (Unicode whitespace)
          var indent = ""
          if lines.len > 0:
            let lastLine = lines[lines.len - 1]
            var pos = 0
            while pos < lastLine.len:
              let r = lastLine.runeAt(pos)
              if isUnicodeSpace(r):
                # Add the UTF-8 bytes for this rune
                for i in 0 ..< r.size:
                  indent.add(lastLine[pos + i])
                pos += r.size
              else:
                break
          # Remove indent from all lines and remove last line (closing delimiter line)
          # Empty lines (whitespace-only) should be reflected as empty per spec
          var dedented: seq[string] = @[]
          for i in 0 ..< lines.len - 1:
            let line = lines[i]
            # Check if line is empty (whitespace-only or truly empty)
            # Must check for Unicode whitespace, not just ASCII space/tab
            var isEmpty = true
            var pos = 0
            while pos < line.len:
              let r = line.runeAt(pos)
              if not isUnicodeSpace(r):
                isEmpty = false
                break
              pos += r.size

            if isEmpty:
              # Empty line - add as empty string
              dedented.add("")
            elif line.startsWith(indent):
              # Non-empty line starting with indent - remove indent
              dedented.add(line[indent.len .. ^1])
            else:
              # KDL v2: Non-empty line MUST start with the exact prefix
              p.addError("Multiline string line does not start with required indentation prefix")
              return failure[KdlVal]()

          # Per KDL v2 spec: resolve non-whitespace escapes AFTER dedentation
          let dedentedStr = dedented.join("\n")
          let finalStr = resolveNonWhitespaceEscapes(dedentedStr)
          return success(initKString(finalStr), p.pos)
        else:
          currentLine.add(c)
          p.advance()
      elif c == '\\':
        # Use multiline-specific escape handler that defers non-whitespace escapes
        let escRes = escapedCharMultiline(p)
        if escRes.ok:
          currentLine.add(escRes.value)
        else:
          return failure[KdlVal]()
      elif c == '\n' or c == '\r':
        lines.add(currentLine)
        currentLine = ""
        let nlRes = newline(p)
        if not nlRes:
          p.advance()
      else:
        currentLine.add(c)
        p.advance()

    p.unexpectedEof("multiline quoted string")
    return failure[KdlVal]()

  # Single-line string
  var str = ""

  while not p.atEnd():
    let c = p.source[p.pos]

    if c == '"':
      p.advance()
      return success(initKString(str), p.pos)
    elif c == '\\':
      let escRes = escapedChar(p)
      if not escRes.ok:
        return failure[KdlVal]()
      str.add(escRes.value)
    elif c == '\n' or c == '\r':
      p.addError("Unescaped newline in string")
      return failure[KdlVal]()
    else:
      # Check for disallowed code points
      let r = p.source.runeAt(p.pos)
      if isDisallowedCodePoint(r):
        p.disallowedCodePointError(r)
        return failure[KdlVal]()
      str.add(c)
      p.advance()

  p.unexpectedEof("quoted string")
  return failure[KdlVal]()

proc rawString(p: Parser): ParseResult[KdlVal] =
  ## Parses a raw string: #"..."# or #"""..."""# (with any number of #)

  # Count leading hashes
  var hashCount = 0
  while not p.atEnd() and p.source[p.pos] == '#':
    hashCount += 1
    p.advance()

  if hashCount == 0:
    return failure[KdlVal]()

  # Check for triple-quote (multiline raw string)
  let isMultiline = p.lookingAt("\"\"\"")

  if isMultiline:
    # Multiline raw string
    p.advance(3)  # Skip """

    # Must have at least one newline after opening """
    let nlRes = newline(p)
    if not nlRes:
      p.addError("Multiline raw string must start with a newline")
      return failure[KdlVal]()

    var lines = newSeqOfCap[string](16)  # Pre-allocate for typical multiline strings
    var currentLine = ""
    var foundClosing = false

    while not p.atEnd():
      # Check for closing """ followed by matching hashes
      if p.lookingAt("\"\"\""):
        let afterQuotes = p.pos + 3
        var closingHashes = 0
        var checkPos = afterQuotes
        while checkPos < p.source.len and p.source[checkPos] == '#' and closingHashes < hashCount:
          closingHashes += 1
          checkPos += 1

        if closingHashes == hashCount:
          # Found closing delimiter
          p.pos = checkPos
          lines.add(currentLine)
          foundClosing = true
          break

      # Regular character
      let c = p.source[p.pos]
      if c == '\n' or c == '\r':
        lines.add(currentLine)
        currentLine = ""
        let nlRes = newline(p)
        if not nlRes:
          p.advance()
      else:
        currentLine.add(c)
        p.advance()

    if not foundClosing:
      p.unexpectedEof("multiline raw string")
      return failure[KdlVal]()

    # Dedent based on last line's indentation (Unicode whitespace)
    var indent = ""
    if lines.len > 0:
      let lastLine = lines[lines.len - 1]
      var pos = 0
      while pos < lastLine.len:
        let r = lastLine.runeAt(pos)
        if isUnicodeSpace(r):
          # Add the UTF-8 bytes for this rune
          for i in 0 ..< r.size:
            indent.add(lastLine[pos + i])
          pos += r.size
        else:
          break

    # Remove indent from all lines except the last line (closing delimiter line)
    # Empty lines (whitespace-only) should be reflected as empty per spec
    var dedented: seq[string] = @[]
    for i in 0 ..< lines.len - 1:
      let line = lines[i]
      # Check if line is empty (whitespace-only or truly empty)
      # Must check for Unicode whitespace, not just ASCII space/tab
      var isEmpty = true
      var pos = 0
      while pos < line.len:
        let r = line.runeAt(pos)
        if not isUnicodeSpace(r):
          isEmpty = false
          break
        pos += r.size

      if isEmpty:
        # Empty line - add as empty string
        dedented.add("")
      elif line.startsWith(indent):
        # Non-empty line starting with indent - remove indent
        dedented.add(line[indent.len .. ^1])
      else:
        # KDL v2: Non-empty line MUST start with the exact prefix
        p.addError("Multiline raw string line does not start with required indentation prefix")
        return failure[KdlVal]()

    return success(initKString(dedented.join("\n")), p.pos)

  else:
    # Single-line raw string
    if not p.tryChar('"').ok:
      return failure[KdlVal]()

    var str = ""

    while not p.atEnd():
      let c = p.source[p.pos]

      # Check for closing quote followed by matching hashes
      if c == '"':
        p.advance()
        var closingHashes = 0
        while not p.atEnd() and p.source[p.pos] == '#' and closingHashes < hashCount:
          closingHashes += 1
          p.advance()

        if closingHashes == hashCount:
          return success(initKString(str), p.pos)
        else:
          # Not enough hashes, continue
          str.add('"')
          str.add(repeat('#', closingHashes))
      elif c == '\n' or c == '\r':
        p.addError("Unescaped newline in single-line raw string")
        return failure[KdlVal]()
      else:
        str.add(c)
        p.advance()

    p.unexpectedEof("raw string")
    return failure[KdlVal]()

proc identifierString(p: Parser): ParseResult[KdlVal] =
  ## Parses an identifier as a bare string (Unicode-aware)
  let start = p.pos

  if p.atEnd():
    return failure[KdlVal]()

  # Parse first rune - identifier must not start with digit
  let firstRune = p.source.runeAt(p.pos)

  # Check if first character is valid
  if isDisallowedCodePoint(firstRune):
    return failure[KdlVal]()

  if isUnicodeSpace(firstRune):
    return failure[KdlVal]()

  # Check for ASCII disallowed characters
  let firstChar = firstRune.int32
  if firstChar < 128:
    let c = char(firstChar)
    if c in {'(', ')', '{', '}', '[', ']', ';', '=', '"', '\\', '#', '/', ' ', '\t', '\v', '\n', '\r'}:
      return failure[KdlVal]()
    if c in Digits:
      return failure[KdlVal]()
    # Check for dot followed by digit (looks like malformed float: .0, .123)
    if c == '.':
      let nextPos = p.pos + 1
      if nextPos < p.source.len and p.source[nextPos] in Digits:
        return failure[KdlVal]()

  let identStart = p.pos
  while not p.atEnd():
    let c = p.source[p.pos]

    # ASCII fast path for common identifier characters
    if (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or
       (c >= '0' and c <= '9') or c in {'_', '-', '.', '!', '$', '%', '&', '*', '+', '<', '>', '?', '@', '^', '|', '~'}:
      p.pos += 1
      continue

    # Check for comment starts: // or /*
    if c == '/':
      let next = p.peek()
      if next.isSome and (next.get == '/' or next.get == '*'):
        # Stop before comment
        break

    # Unicode slow path (for non-ASCII characters)
    let r = p.source.runeAt(p.pos)
    let runeChar = r.int32

    # Check if this rune is allowed in identifiers
    var isValid = true

    # Check for disallowed code points
    if isDisallowedCodePoint(r):
      isValid = false
    # Check for Unicode whitespace
    elif isUnicodeSpace(r):
      isValid = false
    # Check for ASCII disallowed characters
    elif runeChar < 128:
      # Already handled by fast path, but check remaining disallowed
      if c in {'(', ')', '{', '}', '[', ']', ';', '=', '"', '\\', '#', ' ', '\t', '\v', '\n', '\r'}:
        isValid = false

    if isValid:
      p.pos += r.size
    else:
      break

  if p.pos == identStart:
    return failure[KdlVal]()

  # Extract identifier with single slice
  let ident = p.source[identStart ..< p.pos]

  # KDL v2: Reserved keywords cannot be used as bare identifiers
  # They must be quoted ("true") or use # prefix (#true for actual value)
  if ident in ["true", "false", "null", "inf", "-inf", "nan"]:
    p.pos = start
    return failure[KdlVal]()

  return success(initKString(ident), p.pos)

proc anyString(p: Parser): ParseResult[KdlVal] =
  ## Parses a raw, quoted, or identifier string.
  let start = p.pos

  let rawRes = rawString(p)
  if rawRes.ok:
    return rawRes

  p.pos = start
  let quotedRes = quotedString(p)
  if quotedRes.ok:
    return quotedRes

  p.pos = start
  return identifierString(p)

# Identifier parsing

proc identifier(p: Parser): ParseResult[string] =
  ## Parses a KDL identifier (any string form).
  let start = p.pos
  var strRes = anyString(p)
  if not strRes.ok or strRes.value.kind != KString:
    p.pos = start
    return failure[string]()
  return success(move strRes.value.str, p.pos)

# Number parsing

proc keyword(p: Parser): ParseResult[KdlVal] =
  ## Parses KDL keywords: #true, #false, #null, #inf, #-inf, #nan
  let start = p.pos

  if not p.tryChar('#').ok:
    return failure[KdlVal]()

  # Check if this might be a raw string (# followed by " or more #)
  # If so, don't treat it as a keyword error
  let c = p.peek()
  if c.isSome and c.get in {'"', '#'}:
    p.pos = start
    return failure[KdlVal]()

  if p.tryStr("true").ok:
    return success(initKBool(true), p.pos)

  p.pos = start + 1
  if p.tryStr("false").ok:
    return success(initKBool(false), p.pos)

  p.pos = start + 1
  if p.tryStr("null").ok:
    return success(initKNull(), p.pos)

  p.pos = start + 1
  if p.tryStr("inf").ok:
    return success(initKFloat(Inf), p.pos)

  p.pos = start + 1
  if p.tryStr("-inf").ok:
    return success(initKFloat(NegInf), p.pos)

  p.pos = start + 1
  if p.tryStr("nan").ok:
    return success(initKFloat(NaN), p.pos)

  p.pos = start
  p.addError("Invalid keyword after '#'")
  return failure[KdlVal]()

# parseDecimalDigits moved to top of file

proc parseHexNumber(p: Parser): ParseResult[BigInt] =
  ## Parses a hexadecimal number: 0x...
  let start = p.pos

  if not p.tryStr("0x").ok:
    return failure[BigInt]()

  # Check for underscore immediately after prefix (KDL v2 spec violation)
  if not p.atEnd() and p.source[p.pos] == '_':
    p.pos = start
    p.addError("Underscore cannot immediately follow hex prefix '0x'")
    return failure[BigInt]()

  var hexStr = ""
  while not p.atEnd():
    let c = p.source[p.pos]
    if c in HexDigits:
      hexStr.add(c)
      p.advance()
    elif c == '_':
      p.advance()
    elif c in {'g'..'z', 'G'..'Z'} or c in Digits:
      # Invalid character in hex literal (KDL v2 spec violation)
      # This catches cases like 0x10g10 where 'g' is not a valid hex digit
      p.pos = start
      p.addError("Invalid character '" & c & "' in hexadecimal number (valid: 0-9, a-f, A-F)")
      return failure[BigInt]()
    else:
      break

  if hexStr.len == 0:
    p.pos = start
    p.addError("Invalid hexadecimal number")
    return failure[BigInt]()

  try:
    # Parse hex string as BigInt to avoid overflow
    var val = initBigInt(0)
    let sixteen = initBigInt(16)
    for c in hexStr:
      val = val * sixteen
      let digit = if c in '0'..'9': ord(c) - ord('0')
                  elif c in 'a'..'f': ord(c) - ord('a') + 10
                  elif c in 'A'..'F': ord(c) - ord('A') + 10
                  else: 0
      val = val + initBigInt(digit)
    return success(val, p.pos)
  except:
    p.addError("Failed to parse hexadecimal number")
    return failure[BigInt]()

proc parseOctalNumber(p: Parser): ParseResult[BigInt] =
  ## Parses an octal number: 0o...
  let start = p.pos

  if not p.tryStr("0o").ok:
    return failure[BigInt]()

  # Check for underscore immediately after prefix (KDL v2 spec violation)
  if not p.atEnd() and p.source[p.pos] == '_':
    p.pos = start
    p.addError("Underscore cannot immediately follow octal prefix '0o'")
    return failure[BigInt]()

  var octStr = ""
  while not p.atEnd():
    let c = p.source[p.pos]
    if c in {'0'..'7'}:
      octStr.add(c)
      p.advance()
    elif c == '_':
      p.advance()
    elif c in {'8', '9'}:
      # Invalid octal digit (KDL v2 spec violation)
      p.pos = start
      p.addError("Invalid digit '" & c & "' in octal number (valid: 0-7)")
      return failure[BigInt]()
    elif c in {'a'..'z', 'A'..'Z'} or c in Digits:
      # Invalid character in octal literal
      p.pos = start
      p.addError("Invalid character '" & c & "' in octal number")
      return failure[BigInt]()
    else:
      break

  if octStr.len == 0:
    p.pos = start
    p.addError("Invalid octal number")
    return failure[BigInt]()

  try:
    # Parse octal string as BigInt to avoid overflow
    var val = initBigInt(0)
    let eight = initBigInt(8)
    for c in octStr:
      val = val * eight
      let digit = ord(c) - ord('0')
      val = val + initBigInt(digit)
    return success(val, p.pos)
  except:
    p.addError("Failed to parse octal number")
    return failure[BigInt]()

proc parseBinaryNumber(p: Parser): ParseResult[BigInt] =
  ## Parses a binary number: 0b...
  let start = p.pos

  if not p.tryStr("0b").ok:
    return failure[BigInt]()

  # Check for underscore immediately after prefix (KDL v2 spec violation)
  if not p.atEnd() and p.source[p.pos] == '_':
    p.pos = start
    p.addError("Underscore cannot immediately follow binary prefix '0b'")
    return failure[BigInt]()

  var binStr = ""
  while not p.atEnd():
    let c = p.source[p.pos]
    if c in {'0', '1'}:
      binStr.add(c)
      p.advance()
    elif c == '_':
      p.advance()
    elif c in {'2'..'9'} or c in {'a'..'z', 'A'..'Z'}:
      # Invalid character in binary literal (KDL v2 spec violation)
      p.pos = start
      p.addError("Invalid character '" & c & "' in binary number (valid: 0-1)")
      return failure[BigInt]()
    else:
      break

  if binStr.len == 0:
    p.pos = start
    p.addError("Invalid binary number")
    return failure[BigInt]()

  try:
    # Parse binary string as BigInt to avoid overflow
    var val = initBigInt(0)
    let two = initBigInt(2)
    for c in binStr:
      val = val * two
      let digit = ord(c) - ord('0')
      val = val + initBigInt(digit)
    return success(val, p.pos)
  except:
    p.addError("Failed to parse binary number")
    return failure[BigInt]()

proc parseFloat(p: Parser): ParseResult[KdlVal] =
  ## Parses a floating point number
  let start = p.pos

  # Parse the decimal part
  let decRes = parseDecimalDigits(p, allowSign = true)
  if not decRes.ok:
    return failure[KdlVal]()

  var floatStr = decRes.value

  # Must have decimal point or exponent
  var hasDecimalOrExp = false
  var hasDot = false

  # Optional decimal point + fractional part
  if not p.atEnd() and p.source[p.pos] == '.':
    hasDecimalOrExp = true
    hasDot = true
    floatStr.add('.')
    p.advance()

    # Check for underscore immediately after decimal point (KDL v2 spec violation)
    if not p.atEnd() and p.source[p.pos] == '_':
      p.pos = start
      p.addError("Underscore cannot immediately follow decimal point")
      return failure[KdlVal]()

    # Fractional digits
    var hasFractionDigits = false
    while not p.atEnd():
      let c = p.source[p.pos]
      if c in Digits:
        floatStr.add(c)
        hasFractionDigits = true
        p.advance()
      elif c == '_':
        p.advance()
      elif c == '.':
        # Multiple dots in float (KDL v2 spec violation)
        p.pos = start
        p.addError("Multiple decimal points not allowed in number")
        return failure[KdlVal]()
      else:
        break

    # Decimal point must be followed by at least one digit (reject "1." or "1.e7")
    if not hasFractionDigits:
      p.pos = start
      p.addError("Decimal point must be followed by digits")
      return failure[KdlVal]()

  # Optional exponent
  if not p.atEnd() and p.source[p.pos] in {'e', 'E'}:
    hasDecimalOrExp = true
    floatStr.add(p.source[p.pos])
    p.advance()

    # Optional sign in exponent
    if not p.atEnd() and p.source[p.pos] in {'+', '-'}:
      floatStr.add(p.source[p.pos])
      p.advance()

    # Exponent digits
    var hasExpDigits = false
    while not p.atEnd():
      let c = p.source[p.pos]
      if c in Digits:
        floatStr.add(c)
        hasExpDigits = true
        p.advance()
      elif c == '_':
        p.advance()
      elif c in {'e', 'E'}:
        # Multiple exponents in float (KDL v2 spec violation)
        p.pos = start
        p.addError("Multiple exponent markers not allowed in number")
        return failure[KdlVal]()
      else:
        break

    if not hasExpDigits:
      p.addError("Expected digits after exponent")
      return failure[KdlVal]()

  if not hasDecimalOrExp:
    p.pos = start
    return failure[KdlVal]()

  try:
    var val = initKFloat(parseFloat(floatStr))
    # Keep the literal: printing it back preserves the digits as written,
    # including values beyond float64 such as 1.23E+1000.
    val.floatText = floatStr
    return success(val, p.pos)
  except:
    p.addError("Failed to parse float")
    return failure[KdlVal]()

proc intValue(n: BigInt): KdlVal =
  ## Returns an int64 value when `n` fits, otherwise a BigInt.
  let small = toInt[int64](n)
  if small.isSome: initKInt(small.get) else: initKBigInt(n)

proc parseInteger(p: Parser): ParseResult[KdlVal] =
  ## Parses an integer (decimal, hex, octal, or binary)
  let start = p.pos

  # Hex, octal, and binary literals may be signed
  var negative = false
  if not p.atEnd() and p.source[p.pos] in {'+', '-'}:
    negative = p.source[p.pos] == '-'
    p.advance()
  let radixStart = p.pos

  template signed(n: BigInt): KdlVal =
    intValue(if negative: -n else: n)

  # Try hex
  let hexRes = parseHexNumber(p)
  if hexRes.ok:
    return success(signed(hexRes.value), p.pos)

  # Try octal
  p.pos = radixStart
  let octRes = parseOctalNumber(p)
  if octRes.ok:
    return success(signed(octRes.value), p.pos)

  # Try binary
  p.pos = radixStart
  let binRes = parseBinaryNumber(p)
  if binRes.ok:
    return success(signed(binRes.value), p.pos)

  # Try decimal - direct int64 parsing first (fast path)
  p.pos = start
  let decIntRes = parseDecimalDigitsInt(p, allowSign = true)
  if decIntRes.ok:
    return success(initKInt(decIntRes.value), p.pos)

  # Fallback to BigInt for overflow cases
  p.pos = start
  let decStrRes = parseDecimalDigits(p, allowSign = true)
  if not decStrRes.ok:
    return failure[KdlVal]()

  try:
    let val = decStrRes.value.initBigInt
    return success(intValue(val), p.pos)
  except:
    p.addError("Failed to parse integer")
    return failure[KdlVal]()

proc parseNumber(p: Parser): ParseResult[KdlVal] =
  ## Parses a float or an integer.
  let start = p.pos
  let floatRes = parseFloat(p)
  if floatRes.ok:
    return floatRes
  p.pos = start
  return parseInteger(p)

# Value and Type Annotation parsing

proc valueTerminator(p: Parser): bool =
  ## Checks if we're at a value terminator
  if p.atEnd():
    return true

  let c = p.source[p.pos]
  if c in {'=', ')', '{', '}', ';'}:
    return true

  # Check for slashdash or comments (/, //, /*)
  if c == '/':
    let next = p.peek(1)
    if next.isSome and next.get in {'-', '/', '*'}:
      return true

  # Check for whitespace/newline
  let savedPos = p.pos
  if nodeSpace(p) or newline(p):
    p.pos = savedPos
    return true

  p.pos = savedPos
  return false

proc ty(p: Parser): ParseResult[Option[string]] =
  ## Parses a type annotation such as `(i32)`. Succeeds with `none` after
  ## recovering from a malformed annotation, so parsing can continue.
  if not p.tryChar('(').ok:
    return failure[Option[string]]()

  wss(p)

  var idRes = identifier(p)
  if not idRes.ok:
    p.addError("Expected type identifier")
    while not p.atEnd() and p.source[p.pos] != ')':
      p.advance()
    if not p.atEnd():
      p.advance()
    return success(none(string), p.pos)

  wss(p)

  if not p.expect(')').ok:
    p.addError("Expected ')' after type annotation")
    return failure[Option[string]]()

  return success(some(move idRes.value), p.pos)

proc finishValue(p: Parser, val: sink KdlVal, tag: sink Option[string]): KdlVal =
  ## Applies the type annotation and checks that the value is terminated.
  result = val
  if tag.isSome:
    result.tag = tag
  if not valueTerminator(p):
    p.addError("Expected value terminator (space, newline, =, ), {, }, ;, or EOF)")

proc value(p: Parser): ParseResult[Option[KdlVal]] =
  ## Parses a value with an optional type annotation.
  var tag = none(string)
  var tyRes = ty(p)
  if tyRes.ok:
    tag = move tyRes.value
    wss(p)

  let valueStart = p.pos

  var valRes = keyword(p)
  if not valRes.ok:
    p.pos = valueStart
    valRes = parseNumber(p)
    if not valRes.ok:
      p.pos = valueStart
      valRes = anyString(p)
      if not valRes.ok:
        if tag.isSome:
          p.addError("Expected value after type annotation")
        return success(none(KdlVal), p.pos)

  return success(some(p.finishValue(move valRes.value, tag)), p.pos)

# Node parsing

type Entry = object
  ## An argument, or a property when `isProp` is set.
  isProp: bool
  key: string
  value: KdlVal

proc skipSlashdashSpace(p: Parser) =
  ## Consumes the whitespace, newlines, and line continuations after `/-`.
  while nodeSpace(p) or lineSpace(p) or escline(p):
    discard

proc nodeEntry(p: Parser): ParseResult[Option[Entry]] =
  ## Parses a node entry (argument or property).
  let start = p.pos

  wss(p)

  if slashdash(p):
    # A slashdashed entry is parsed and discarded
    while nodeSpace(p) or newline(p) or lineSpace(p):
      discard

    if not p.atEnd() and p.source[p.pos] == '{':
      # Slashdashed children; the caller handles them
      p.pos = start
      return success(none(Entry), p.pos)

    let savedPos = p.pos
    discard ty(p)
    wss(p)
    if identifier(p).ok:
      wss(p)
      if p.tryChar('=').ok:
        wss(p)
        let propValRes = value(p)
        if propValRes.ok and propValRes.value.isSome:
          return success(none(Entry), p.pos)
        p.addError("Slashdash (/-) must be followed by a valid entry")
        return failure[Option[Entry]]()
    p.pos = savedPos
    let valRes = value(p)
    if valRes.ok and valRes.value.isSome:
      return success(none(Entry), p.pos)
    p.addError("Slashdash (/-) must be followed by a valid entry")
    return failure[Option[Entry]]()

  let propStart = p.pos

  var tag = none(string)
  var tyRes = ty(p)
  if tyRes.ok:
    tag = move tyRes.value
    wss(p)

  # A string here is either a property key or an argument. Parse it once.
  let strStart = p.pos
  var strRes = anyString(p)
  if strRes.ok and strRes.value.kind == KString:
    let strEnd = p.pos
    wss(p)

    if p.tryChar('=').ok:
      if tag.isSome:
        p.pos = propStart
        p.addError("Type annotation not allowed before property key (only before values)")
        return failure[Option[Entry]]()

      wss(p)
      var valRes = value(p)
      if valRes.ok and valRes.value.isSome:
        return success(some(Entry(isProp: true, key: move strRes.value.str,
                                  value: move valRes.value.get)), p.pos)
      # Not a valid property; fall through and report it as an argument
    elif p.source[strStart] notin {'0'..'9', '+', '-'}:
      # Not a number, so the string is the argument
      p.pos = strEnd
      return success(some(Entry(value: p.finishValue(move strRes.value, tag))), p.pos)
  elif not strRes.ok:
    # Something identifier-like followed by '=' is a property with an
    # invalid key, such as a bare keyword
    p.pos = propStart
    if tag.isNone and not p.atEnd() and isIdentifierChar(p.source[p.pos]) and
        p.source[p.pos] notin Digits:
      while not p.atEnd() and isIdentifierChar(p.source[p.pos]):
        p.advance()
      wss(p)
      if not p.atEnd() and p.source[p.pos] == '=':
        p.addError("Invalid property key (reserved keywords like 'true', 'false', 'null', 'inf', 'nan' cannot be used as bare identifiers)")
        while not p.atEnd() and p.source[p.pos] notin {'\n', '\r', ';', '{', '}'}:
          p.advance()
        return success(none(Entry), p.pos)

  # An argument
  p.pos = propStart
  var valRes = value(p)
  if valRes.ok and valRes.value.isSome:
    return success(some(Entry(value: move valRes.value.get)), p.pos)

  return success(none(Entry), p.pos)

proc nodeChildren(p: Parser): ParseResult[seq[KdlNode]] =
  ## Parses a children block: { nodes }
  if not p.tryChar('{').ok:
    return failure[seq[KdlNode]]()

  var nodesRes = nodes(p)

  if not p.expect('}').ok:
    p.addError("Expected '}' to close children block")
    return failure[seq[KdlNode]]()

  if nodesRes.ok:
    return success(move nodesRes.value, p.pos)
  return success(newSeq[KdlNode](), p.pos)

proc baseNode(p: Parser): ParseResult[KdlNode] =
  ## Parses a node, without its leading whitespace or terminator.
  var node: KdlNode
  node.span.offset = p.pos

  var tyRes = ty(p)
  if tyRes.ok:
    node.tag = move tyRes.value
    discard nodeSpace(p)

  var nameRes = identifier(p)
  if not nameRes.ok:
    if node.tag.isSome:
      p.addError("Expected node name after type annotation")
    return failure[KdlNode]()
  node.name = move nameRes.value

  # The name must be followed by whitespace, not "foo(bar)" or "foo\"x\""
  if not p.atEnd():
    let nextChar = p.source[p.pos]
    if nextChar in {'(', ')', '[', ']', '"', '\\'}:
      p.addError("Unexpected character '" & nextChar & "' after node name (whitespace required)")
      return failure[KdlNode]()

  var seenChildren = false  # Any children block, including slashdashed ones
  var hasRealChildren = false

  while true:
    let savedPos = p.pos
    if nodeSpace(p):
      let entryStartPos = p.pos
      var entryRes = nodeEntry(p)
      if entryRes.ok and (entryRes.value.isSome or p.pos != entryStartPos):
        if entryRes.value.isSome:
          if seenChildren:
            p.addError("Arguments and properties must come before children block")
            return failure[KdlNode]()
          var entry = move entryRes.value.get
          if entry.isProp:
            node.props[move entry.key] = move entry.value
          else:
            node.args.add(move entry.value)
        continue

      if slashdash(p):
        skipSlashdashSpace(p)
        discard nodeChildren(p)
        seenChildren = true
        continue
    else:
      # A slashdash may follow without whitespace: node "arg"/-other
      if slashdash(p):
        if nodeEntry(p).ok:
          continue
        p.pos = savedPos + 2  # Just past "/-"
        skipSlashdashSpace(p)
        discard nodeChildren(p)
        seenChildren = true
        continue

      var childrenRes = nodeChildren(p)
      if childrenRes.ok:
        if hasRealChildren:
          p.addError("Node cannot have multiple children blocks")
          return failure[KdlNode]()
        node.children = move childrenRes.value
        seenChildren = true
        hasRealChildren = true

        # The children block must be followed by a terminator
        if not p.atEnd():
          let nextChar = p.source[p.pos]
          if not (nextChar in {' ', '\t', '\r', '\n', ';', '}', '/'} or isUnicodeSpace(p.source.runeAt(p.pos))):
            p.addError("Missing terminator after children block (expected newline, semicolon, or EOF)")
            return failure[KdlNode]()

        # Slashdashed children may follow without whitespace: node {} /-{}
        if slashdash(p):
          skipSlashdashSpace(p)
          discard nodeChildren(p)
        continue

      p.pos = savedPos
      break

  return success(node, p.pos)

proc node(p: Parser): ParseResult[KdlNode] =
  ## Parses a node with its leading whitespace and terminator.
  while true:
    if lineSpace(p) or escline(p):
      continue

    # A slashdashed node is parsed and discarded
    if slashdash(p):
      discard lineSpace(p)
      discard baseNode(p)
      wss(p)
      if not p.atEnd():
        if p.source[p.pos] == ';':
          p.advance()
        else:
          discard newline(p)
      continue

    break

  var nodeRes = baseNode(p)
  if not nodeRes.ok:
    return failure[KdlNode]()

  wss(p)
  discard singleLineComment(p)

  # Terminator: semicolon, line continuation, or newline; optional at EOF
  if not p.atEnd():
    if p.source[p.pos] == ';':
      p.advance()
    elif not escline(p):
      discard newline(p)

  wss(p)
  return success(move nodeRes.value, p.pos)

proc nodes(p: Parser): ParseResult[seq[KdlNode]] =
  ## Parses zero or more nodes.
  var nodeList: seq[KdlNode]

  while lineSpace(p) or escline(p):
    discard

  while not p.atEnd():
    while lineSpace(p) or escline(p):
      discard

    while slashdash(p):
      while lineSpace(p):
        discard
      if not node(p).ok:
        p.addError("Slashdash (/-) must be followed by a node, argument, property, or children block")
        return failure[seq[KdlNode]]()

    let savedPos = p.pos
    var nodeRes = node(p)
    if nodeRes.ok:
      nodeList.add(move nodeRes.value)
    else:
      p.pos = savedPos
      break

  while lineSpace(p) or escline(p):
    discard

  return success(nodeList, p.pos)

proc document(p: Parser): ParseResult[seq[KdlNode]] =
  ## Parses a complete KDL document.
  if p.lookingAt("﻿"):
    p.advance(3)
  return nodes(p)

# Main entry point

proc lineStarts(source: string): seq[int] =
  result = @[0]
  for i, c in source:
    if c == '\n':
      result.add(i + 1)

proc fillSpans(nodes: var seq[KdlNode], starts: seq[int], path: string) =
  for node in nodes.mitems:
    let line = starts.upperBound(node.span.offset)
    node.span.file = path
    node.span.line = line
    node.span.col = node.span.offset - starts[line - 1] + 1
    fillSpans(node.children, starts, path)

proc parserError(p: Parser, source, path: string): ref KdlParserError =
  result = newException(KdlParserError, p.errorMessage(source, path))
  result.file = path
  if p.errors.len > 0:
    let (line, col, _) = lineCol(source, p.errors[0].span.start)
    result.line = line
    result.col = col

proc parseKdl*(source: string, path = ""): KdlDoc =
  ## Parses a KDL document from source string.
  ## Every node's `span` gives its line and column; `path` names the source
  ## in spans and error messages.
  ## Raises KdlParserError, whose `line` and `col` locate the first error.
  var p = initParser(source)

  var docRes = document(p)

  if p.hasErrors():
    raise p.parserError(source, path)

  if not docRes.ok:
    var e = newException(KdlParserError, "Failed to parse KDL document")
    e.file = path
    raise e

  # Check that we've consumed all input
  if not p.atEnd():
    p.addError("Unexpected content after end of document")
    raise p.parserError(source, path)

  result = move docRes.value
  result.fillSpans(source.lineStarts(), path)

proc parseKdlFile*(path: string): KdlDoc =
  ## Load and parse a KDL file from the filesystem.
  ## Raises IOError if file cannot be read, KdlParserError if parsing fails.
  runnableExamples:
    import kdl
    # let config = parseKdlFile("config.kdl")
    discard

  let content = readFile(path)
  parseKdl(content, path)
