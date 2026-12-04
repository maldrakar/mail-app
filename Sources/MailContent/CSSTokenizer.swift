/// A CSS token as CSS Syntax Level 3 defines it, with escapes decoded and comments removed, so
/// that the sanitiser checks what a browser would read (`\75rl(` is the function `url`,
/// `ur/**/l(` is not).
enum CSSToken: Equatable {
  case ident(String)
  /// A name followed by `(`; the name without it.
  case function(String)
  case atKeyword(String)
  case hash(String)
  case string(String)
  /// A string that ends at a line break: invalid, never kept.
  case badString
  /// An unquoted `url(...)`: the address.
  case url(String)
  /// A malformed `url(...)`: invalid, never kept.
  case badURL
  case delim(Unicode.Scalar)
  /// A number as written: digits, sign, point and exponent only.
  case number(String)
  case percentage(String)
  case dimension(String, unit: String)
  case whitespace
  /// `<!--` and `-->`.
  case cdo, cdc
  case colon, semicolon, comma
  case openSquare, closeSquare, openParen, closeParen, openCurly, closeCurly
}

/// Splits CSS text into tokens (CSS Syntax Level 3, section 4). Linear in the input.
struct CSSTokenizer {
  private let input: [Unicode.Scalar]
  private var position = 0

  init(_ text: String) {
    // Preprocessing (section 3.3): CR, FF and CRLF become LF; NUL and surrogates U+FFFD.
    var scalars: [Unicode.Scalar] = []
    scalars.reserveCapacity(text.unicodeScalars.count)
    var previousWasCR = false
    for scalar in text.unicodeScalars {
      switch scalar {
      case "\r":
        scalars.append("\n")
        previousWasCR = true
        continue
      case "\n":
        if !previousWasCR { scalars.append("\n") }
      case "\u{0C}": scalars.append("\n")
      case "\u{0}": scalars.append("\u{FFFD}")
      default: scalars.append(scalar)
      }
      previousWasCR = false
    }
    input = scalars
  }

  /// Every token of the input.
  static func tokens(_ text: String) -> [CSSToken] {
    var tokenizer = CSSTokenizer(text)
    var result: [CSSToken] = []
    while let token = tokenizer.next() { result.append(token) }
    return result
  }

  private func peek(_ offset: Int = 0) -> Unicode.Scalar? {
    let index = position + offset
    return index < input.count ? input[index] : nil
  }

  /// The next token, or `nil` at the end.
  mutating func next() -> CSSToken? {
    skipComments()
    guard let scalar = peek() else { return nil }
    switch scalar {
    case _ where Self.isWhitespace(scalar):
      while let next = peek(), Self.isWhitespace(next) { position += 1 }
      return .whitespace
    case "\"", "'":
      position += 1
      return string(ending: scalar)
    case "#":
      if let next = peek(1), Self.isNameCharacter(next) || startsEscape(at: position + 1) {
        position += 1
        return .hash(name())
      }
      position += 1
      return .delim(scalar)
    case "(":
      position += 1
      return .openParen
    case ")":
      position += 1
      return .closeParen
    case "+", ".":
      if startsNumber(at: position) { return numeric() }
      position += 1
      return .delim(scalar)
    case ",":
      position += 1
      return .comma
    case "-":
      if startsNumber(at: position) { return numeric() }
      if peek(1) == "-", peek(2) == ">" {
        position += 3
        return .cdc
      }
      if startsIdentifier(at: position) { return identLike() }
      position += 1
      return .delim(scalar)
    case ":":
      position += 1
      return .colon
    case ";":
      position += 1
      return .semicolon
    case "<":
      if peek(1) == "!", peek(2) == "-", peek(3) == "-" {
        position += 4
        return .cdo
      }
      position += 1
      return .delim(scalar)
    case "@":
      if startsIdentifier(at: position + 1) {
        position += 1
        return .atKeyword(name())
      }
      position += 1
      return .delim(scalar)
    case "[":
      position += 1
      return .openSquare
    case "]":
      position += 1
      return .closeSquare
    case "{":
      position += 1
      return .openCurly
    case "}":
      position += 1
      return .closeCurly
    case "\\":
      if startsEscape(at: position) { return identLike() }
      position += 1
      return .delim(scalar)
    case "0"..."9":
      return numeric()
    case _ where Self.isNameStart(scalar):
      return identLike()
    default:
      position += 1
      return .delim(scalar)
    }
  }

  private mutating func skipComments() {
    while peek() == "/", peek(1) == "*" {
      position += 2
      while position < input.count, !(peek() == "*" && peek(1) == "/") { position += 1 }
      position = min(position + 2, input.count)
    }
  }

  // MARK: Checks (section 4.3.8 to 4.3.10)

  static func isWhitespace(_ scalar: Unicode.Scalar) -> Bool {
    scalar == " " || scalar == "\t" || scalar == "\n"
  }

  static func isNameStart(_ scalar: Unicode.Scalar) -> Bool {
    switch scalar {
    case "a"..."z", "A"..."Z", "_": true
    default: scalar.value >= 0x80
    }
  }

  static func isNameCharacter(_ scalar: Unicode.Scalar) -> Bool {
    isNameStart(scalar) || scalar == "-" || ("0"..."9").contains(scalar)
  }

  private static func hexValue(_ scalar: Unicode.Scalar) -> UInt32? {
    switch scalar {
    case "0"..."9": scalar.value - 0x30
    case "a"..."f": scalar.value - 0x61 + 10
    case "A"..."F": scalar.value - 0x41 + 10
    default: nil
    }
  }

  private func startsEscape(at index: Int) -> Bool {
    guard index < input.count, input[index] == "\\" else { return false }
    return index + 1 < input.count ? input[index + 1] != "\n" : true
  }

  private func startsIdentifier(at index: Int) -> Bool {
    guard index < input.count else { return false }
    let first = input[index]
    if first == "-" {
      guard index + 1 < input.count else { return false }
      let second = input[index + 1]
      return Self.isNameStart(second) || second == "-" || startsEscape(at: index + 1)
    }
    if Self.isNameStart(first) { return true }
    return startsEscape(at: index)
  }

  private func startsNumber(at index: Int) -> Bool {
    func isDigit(_ offset: Int) -> Bool {
      index + offset < input.count && ("0"..."9").contains(input[index + offset])
    }
    guard index < input.count else { return false }
    switch input[index] {
    case "+", "-":
      return isDigit(1) || (index + 1 < input.count && input[index + 1] == "." && isDigit(2))
    case ".": return isDigit(1)
    default: return isDigit(0)
    }
  }

  // MARK: Consuming

  /// Consumes an escape after its backslash (section 4.3.7); `position` is at the backslash.
  private mutating func escape() -> Unicode.Scalar {
    position += 1
    guard let first = peek() else { return "\u{FFFD}" }
    guard Self.hexValue(first) != nil else {
      position += 1
      return first
    }
    var value: UInt32 = 0
    var count = 0
    while count < 6, let digit = peek().flatMap(Self.hexValue) {
      value = value * 16 + digit
      position += 1
      count += 1
    }
    if let next = peek(), Self.isWhitespace(next) { position += 1 }
    if value == 0 { return "\u{FFFD}" }
    return Unicode.Scalar(value) ?? "\u{FFFD}"
  }

  private mutating func name() -> String {
    var result = String.UnicodeScalarView()
    while let scalar = peek() {
      if Self.isNameCharacter(scalar) {
        result.append(scalar)
        position += 1
      } else if startsEscape(at: position) {
        result.append(escape())
      } else {
        break
      }
    }
    return String(result)
  }

  private mutating func string(ending: Unicode.Scalar) -> CSSToken {
    var result = String.UnicodeScalarView()
    while let scalar = peek() {
      switch scalar {
      case ending:
        position += 1
        return .string(String(result))
      case "\n":
        return .badString
      case "\\":
        if position + 1 >= input.count {
          position += 1
        } else if input[position + 1] == "\n" {
          position += 2
        } else {
          result.append(escape())
        }
      default:
        result.append(scalar)
        position += 1
      }
    }
    return .string(String(result))
  }

  private mutating func numberText() -> String {
    var text = ""
    func take() {
      if let scalar = peek() {
        text.unicodeScalars.append(scalar)
        position += 1
      }
    }
    func isDigit(_ offset: Int) -> Bool {
      if let scalar = peek(offset) { return ("0"..."9").contains(scalar) }
      return false
    }
    if peek() == "+" || peek() == "-" { take() }
    while isDigit(0) { take() }
    if peek() == ".", isDigit(1) {
      take()
      while isDigit(0) { take() }
    }
    if peek() == "e" || peek() == "E" {
      if isDigit(1) || ((peek(1) == "+" || peek(1) == "-") && isDigit(2)) {
        take()
        if peek() == "+" || peek() == "-" { take() }
        while isDigit(0) { take() }
      }
    }
    return text
  }

  private mutating func numeric() -> CSSToken {
    let number = numberText()
    if startsIdentifier(at: position) { return .dimension(number, unit: name()) }
    if peek() == "%" {
      position += 1
      return .percentage(number)
    }
    return .number(number)
  }

  private mutating func identLike() -> CSSToken {
    let text = name()
    if text.lowercased() == "url", peek() == "(" {
      position += 1
      while let first = peek(), Self.isWhitespace(first), let second = peek(1),
        Self.isWhitespace(second)
      {
        position += 1
      }
      let quoteAt = peek().map(Self.isWhitespace) == true ? peek(1) : peek()
      if quoteAt == "\"" || quoteAt == "'" { return .function(text) }
      return url()
    }
    if peek() == "(" {
      position += 1
      return .function(text)
    }
    return .ident(text)
  }

  private mutating func url() -> CSSToken {
    var result = String.UnicodeScalarView()
    while let scalar = peek(), Self.isWhitespace(scalar) { position += 1 }
    while let scalar = peek() {
      switch scalar {
      case ")":
        position += 1
        return .url(String(result))
      case _ where Self.isWhitespace(scalar):
        while let next = peek(), Self.isWhitespace(next) { position += 1 }
        if peek() == ")" || peek() == nil {
          if peek() != nil { position += 1 }
          return .url(String(result))
        }
        skipBadURL()
        return .badURL
      case "\"", "'", "(":
        skipBadURL()
        return .badURL
      case _
      where scalar.value < 0x09 || scalar.value == 0x0B || (0x0E...0x1F).contains(scalar.value)
        || scalar.value == 0x7F:
        skipBadURL()
        return .badURL
      case "\\":
        if startsEscape(at: position) {
          result.append(escape())
        } else {
          skipBadURL()
          return .badURL
        }
      default:
        result.append(scalar)
        position += 1
      }
    }
    return .url(String(result))
  }

  private mutating func skipBadURL() {
    while let scalar = peek() {
      if scalar == ")" {
        position += 1
        return
      }
      if startsEscape(at: position) {
        _ = escape()
      } else {
        position += 1
      }
    }
  }
}
