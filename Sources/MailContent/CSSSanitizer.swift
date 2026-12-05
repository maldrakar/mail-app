/// The CSS rules of the HTML sanitiser (0021), for `style` attributes and `<style>` elements.
///
/// CSS is tokenised as a browser does (``CSSTokenizer``: escapes decoded, comments removed),
/// checked token by token against allow-lists, and written out again from the tokens in a
/// canonical form: identifiers and strings re-escaped, no comments, no `<`. Nothing of the input
/// text is copied as it is, so what is kept is exactly what was checked, and a `<style>` element's
/// text cannot end the element early.
///
/// Kept: declarations of ``properties``, whose values hold only identifiers, numbers, colours,
/// strings, commas, the operators `/ + - *`, `!important`, and the functions of ``functions``;
/// `url()` only in ``imageProperties`` and only for an image the image rule keeps (otherwise it
/// becomes `none`); `position` only `static` or `relative`. In `<style>` elements: style rules
/// whose selectors use only plain selector syntax, and `@media` blocks of them. Everything else
/// (other at-rules, `@import`, `@font-face`, `expression()`, `image-set()`, `behavior`,
/// `-moz-binding`, custom properties, `var()`) is dropped.
struct CSSSanitizer {
  /// The CSS properties kept.
  static let properties: Set<String> = [
    "align-content", "align-items", "align-self",
    "background", "background-clip", "background-color", "background-image", "background-origin",
    "background-position", "background-position-x", "background-position-y", "background-repeat",
    "background-size",
    "border", "border-bottom", "border-bottom-color", "border-bottom-left-radius",
    "border-bottom-right-radius", "border-bottom-style", "border-bottom-width", "border-collapse",
    "border-color", "border-left", "border-left-color", "border-left-style", "border-left-width",
    "border-radius", "border-right", "border-right-color", "border-right-style",
    "border-right-width", "border-spacing", "border-style", "border-top", "border-top-color",
    "border-top-left-radius", "border-top-right-radius", "border-top-style", "border-top-width",
    "border-width",
    "bottom", "box-shadow", "box-sizing", "caption-side", "clear", "color", "column-gap",
    "direction", "display", "empty-cells",
    "flex", "flex-basis", "flex-direction", "flex-flow", "flex-grow", "flex-shrink", "flex-wrap",
    "float", "font", "font-family", "font-size", "font-stretch", "font-style", "font-variant",
    "font-weight", "gap", "height", "justify-content", "left", "letter-spacing", "line-height",
    "list-style", "list-style-image", "list-style-position", "list-style-type",
    "margin", "margin-bottom", "margin-left", "margin-right", "margin-top",
    "max-height", "max-width", "min-height", "min-width", "opacity", "order",
    "outline", "outline-color", "outline-offset", "outline-style", "outline-width",
    "overflow", "overflow-wrap", "overflow-x", "overflow-y",
    "padding", "padding-bottom", "padding-left", "padding-right", "padding-top",
    "position", "right", "row-gap", "table-layout",
    "text-align", "text-decoration", "text-decoration-color", "text-decoration-line",
    "text-decoration-style", "text-indent", "text-overflow", "text-shadow", "text-transform",
    "top", "vertical-align", "visibility", "white-space", "width", "word-break", "word-spacing",
    "word-wrap",
  ]

  /// The properties whose value may hold an image address (`url()`).
  static let imageProperties: Set<String> = [
    "background", "background-image", "list-style", "list-style-image",
  ]

  /// The functions a value may use, besides `url()`. None of them loads anything.
  static let functions: Set<String> = [
    "rgb", "rgba", "hsl", "hsla", "calc", "min", "max", "clamp",
    "linear-gradient", "radial-gradient", "repeating-linear-gradient",
    "repeating-radial-gradient",
  ]

  /// The values `position` may have: none of them takes an element out of the message's flow
  /// to lay it over the reading view.
  static let positions: Set<String> = ["static", "relative"]

  /// The functions a selector may use (pseudo-classes with arguments).
  static let selectorFunctions: Set<String> = [
    "not", "is", "where", "nth-child", "nth-last-child", "nth-of-type", "nth-last-of-type", "lang",
    "dir",
  ]

  /// How deep blocks and functions may nest; deeper CSS is dropped.
  static let maximumNesting = 16

  /// Whether remote images are kept.
  var remoteImagesAllowed: Bool
  /// How many remote image addresses were removed because remote images are off.
  private(set) var blockedRemoteImages = 0
  /// The `cid:` addresses, as written out, of the images kept in the `background` and
  /// `background-image` declarations of `style` attributes: images an element shows in place.
  /// Those of `<style>` elements are not among them, as a rule may match nothing.
  private(set) var backgroundImages: Set<String> = []
  /// Whether a `style` attribute is being read.
  private var readingAttribute = false
  /// The local image addresses written for the declaration being written.
  private var writtenImages: [String] = []

  init(remoteImagesAllowed: Bool) {
    self.remoteImagesAllowed = remoteImagesAllowed
  }

  // MARK: Entry points

  /// The declarations of a `style` attribute that are kept, written out again; empty when none.
  mutating func declarations(_ text: String) -> String {
    var parser = ComponentParser(tokens: CSSTokenizer.tokens(text))
    let components = parser.all()
    readingAttribute = true
    defer { readingAttribute = false }
    return declarationList(components)
  }

  /// The rules of a `<style>` element that are kept, written out again; empty when none.
  mutating func stylesheet(_ text: String) -> String {
    var parser = ComponentParser(tokens: CSSTokenizer.tokens(text))
    let components = parser.all()
    return rules(components, allowMedia: true).joined(separator: "\n")
  }

  // MARK: Rules

  private mutating func rules(_ components: [Component], allowMedia: Bool) -> [String] {
    var output: [String] = []
    var index = 0
    var prelude: [Component] = []
    while index < components.count {
      let component = components[index]
      index += 1
      switch component {
      case .token(.whitespace), .token(.cdo), .token(.cdc):
        if !prelude.isEmpty { prelude.append(component) }
      case .token(.atKeyword(let name)) where prelude.isEmpty:
        // An at-rule runs to a `;` or through its `{}` block.
        var atPrelude: [Component] = []
        var block: [Component]?
        while index < components.count {
          let next = components[index]
          index += 1
          if case .token(.semicolon) = next { break }
          if case .block(.openCurly, let content) = next {
            block = content
            break
          }
          atPrelude.append(next)
        }
        if allowMedia, name.lowercased() == "media", let block,
          let query = mediaQuery(atPrelude)
        {
          let inner = rules(block, allowMedia: false)
          if !inner.isEmpty {
            output.append("@media " + query + "{" + inner.joined(separator: "\n") + "}")
          }
        }
      case .block(.openCurly, let content):
        if let selector = selector(prelude) {
          let declarations = declarationList(content)
          if !declarations.isEmpty { output.append(selector + "{" + declarations + "}") }
        }
        prelude.removeAll()
      default:
        prelude.append(component)
      }
    }
    return output
  }

  /// A selector list written out again, or `nil` when it uses anything but plain selector
  /// syntax.
  private func selector(_ prelude: [Component]) -> String? {
    var writer = CSSWriter()
    func write(_ components: ArraySlice<Component>) -> Bool {
      for component in components {
        switch component {
        case .token(let token):
          switch token {
          case .ident, .hash, .string, .whitespace, .colon, .comma, .number, .dimension:
            writer.write(token)
          case .delim(let scalar) where ".*>+~|=^$".unicodeScalars.contains(scalar):
            writer.write(token)
          default:
            return false
          }
        case .block(.openSquare, let content):
          writer.writeRaw("[")
          guard write(content[...]) else { return false }
          writer.writeRaw("]")
        case .function(let name, let content):
          guard Self.selectorFunctions.contains(name.lowercased()) else { return false }
          writer.writeFunction(name)
          guard write(content[...]) else { return false }
          writer.writeRaw(")")
        default:
          return false
        }
      }
      return true
    }
    guard write(Self.trimmed(prelude)) else { return nil }
    return writer.text.isEmpty ? nil : writer.text
  }

  /// A media query list written out again, or `nil` when it holds anything but media types,
  /// features and their values.
  private func mediaQuery(_ prelude: [Component]) -> String? {
    var writer = CSSWriter()
    func write(_ components: ArraySlice<Component>, depth: Int) -> Bool {
      for component in components {
        switch component {
        case .token(let token):
          switch token {
          case .ident, .number, .dimension, .whitespace, .colon, .comma:
            writer.write(token)
          case .delim("/"):
            writer.write(token)
          default:
            return false
          }
        case .block(.openParen, let content) where depth < 2:
          writer.writeRaw("(")
          guard write(content[...], depth: depth + 1) else { return false }
          writer.writeRaw(")")
        default:
          return false
        }
      }
      return true
    }
    guard write(Self.trimmed(prelude), depth: 0) else { return nil }
    return writer.text.isEmpty ? nil : writer.text
  }

  /// The components without white space at either end. (Trimming the written text instead
  /// could cut the space that ends an escape.)
  private static func trimmed(_ components: [Component]) -> ArraySlice<Component> {
    var result = components[...]
    while case .token(.whitespace) = result.first { result.removeFirst() }
    while case .token(.whitespace) = result.last { result.removeLast() }
    return result
  }

  // MARK: Declarations

  private mutating func declarationList(_ components: [Component]) -> String {
    var kept: [String] = []
    var current: [Component] = []
    func flush(_ sanitizer: inout CSSSanitizer) {
      if let declaration = sanitizer.declaration(current) { kept.append(declaration) }
      current.removeAll()
    }
    for component in components {
      if case .token(.semicolon) = component {
        flush(&self)
      } else {
        current.append(component)
      }
    }
    flush(&self)
    return kept.joined(separator: ";")
  }

  /// One declaration written out again, or `nil` when it is dropped.
  private mutating func declaration(_ components: [Component]) -> String? {
    var parts = components[...]
    while case .token(.whitespace) = parts.first { parts.removeFirst() }
    guard case .token(.ident(let rawName)) = parts.first else { return nil }
    parts.removeFirst()
    while case .token(.whitespace) = parts.first { parts.removeFirst() }
    guard case .token(.colon) = parts.first else { return nil }
    parts.removeFirst()
    let name = rawName.lowercased()
    guard Self.properties.contains(name) else { return nil }
    var value = Array(parts)
    while case .token(.whitespace) = value.last { value.removeLast() }
    // `!important` at the end.
    var important = false
    if case .token(.ident(let word)) = value.last, word.lowercased() == "important" {
      var rest = value.dropLast()
      while case .token(.whitespace) = rest.last { rest.removeLast() }
      if case .token(.delim("!")) = rest.last {
        important = true
        value = Array(rest.dropLast())
        while case .token(.whitespace) = value.last { value.removeLast() }
      }
    }
    while case .token(.whitespace) = value.first { value.removeFirst() }
    guard !value.isEmpty else { return nil }
    if name == "position" {
      guard value.count == 1, case .token(.ident(let word)) = value[0],
        Self.positions.contains(word.lowercased())
      else { return nil }
    }
    var writer = CSSWriter()
    writtenImages.removeAll()
    guard write(value, into: &writer, imageAllowed: Self.imageProperties.contains(name)) else {
      return nil
    }
    // Only a declaration that is kept shows its images.
    if readingAttribute, name == "background" || name == "background-image" {
      for address in writtenImages where URLFilter.scheme(of: address) == "cid" {
        backgroundImages.insert(address)
      }
    }
    return name + ":" + writer.text + (important ? "!important" : "")
  }

  /// Writes a declaration's value; `false` when it holds anything not allowed.
  private mutating func write(
    _ components: [Component], into writer: inout CSSWriter, imageAllowed: Bool
  ) -> Bool {
    for component in components {
      switch component {
      case .token(let token):
        switch token {
        case .ident, .number, .percentage, .dimension, .hash, .string, .whitespace, .comma:
          writer.write(token)
        case .delim(let scalar) where "/+-*".unicodeScalars.contains(scalar):
          writer.write(token)
        case .url(let address):
          guard imageAllowed else { return false }
          writeImage(address, into: &writer)
        default:
          return false
        }
      case .function(let rawName, let arguments):
        let name = rawName.lowercased()
        if name == "url" {
          guard imageAllowed else { return false }
          let strings = arguments.filter {
            if case .token(.whitespace) = $0 { return false }
            return true
          }
          guard strings.count == 1, case .token(.string(let address)) = strings[0] else {
            return false
          }
          writeImage(address, into: &writer)
          continue
        }
        guard Self.functions.contains(name) else { return false }
        writer.writeFunction(name)
        guard write(arguments, into: &writer, imageAllowed: false) else { return false }
        writer.writeRaw(")")
      case .block, .tooDeep:
        return false
      }
    }
    return true
  }

  /// Writes `url("...")` for an image the image rule keeps, `none` otherwise.
  private mutating func writeImage(_ address: String, into writer: inout CSSWriter) {
    switch URLFilter.image(address) {
    case .local(let kept):
      writer.writeURL(kept)
      writtenImages.append(kept)
    case .remote(let kept):
      if remoteImagesAllowed {
        writer.writeURL(kept)
      } else {
        blockedRemoteImages += 1
        writer.write(.ident("none"))
      }
    case .rejected:
      writer.write(.ident("none"))
    }
  }
}

/// A CSS component value (CSS Syntax Level 3, section 5): a token, a block, or a function with
/// its arguments.
enum Component {
  case token(CSSToken)
  /// A `{}`, `[]` or `()` block; the token is the opening one.
  case block(CSSToken, [Component])
  case function(String, [Component])
  /// Content nested deeper than ``CSSSanitizer/maximumNesting``: never kept.
  case tooDeep
}

/// Groups tokens into component values, nesting up to ``CSSSanitizer/maximumNesting``.
struct ComponentParser {
  private let tokens: [CSSToken]
  private var position = 0

  init(tokens: [CSSToken]) {
    self.tokens = tokens
  }

  mutating func all() -> [Component] {
    var result: [Component] = []
    while position < tokens.count { result.append(component(depth: 0)) }
    return result
  }

  private mutating func component(depth: Int) -> Component {
    let token = tokens[position]
    position += 1
    switch token {
    case .openCurly, .openSquare, .openParen:
      let content = contents(until: closing(token), depth: depth + 1)
      return content.map { .block(token, $0) } ?? .tooDeep
    case .function(let name):
      let content = contents(until: .closeParen, depth: depth + 1)
      return content.map { .function(name, $0) } ?? .tooDeep
    default:
      return .token(token)
    }
  }

  private func closing(_ token: CSSToken) -> CSSToken {
    switch token {
    case .openCurly: .closeCurly
    case .openSquare: .closeSquare
    default: .closeParen
    }
  }

  /// The components up to `end` (consumed) or the end of input; `nil` when nested too deep
  /// (the nested tokens are skipped, balanced, without recursion).
  private mutating func contents(until end: CSSToken, depth: Int) -> [Component]? {
    guard depth <= CSSSanitizer.maximumNesting else {
      var open = 1
      while position < tokens.count, open > 0 {
        switch tokens[position] {
        case .openCurly, .openSquare, .openParen, .function: open += 1
        case .closeCurly, .closeSquare, .closeParen: open -= 1
        default: break
        }
        position += 1
      }
      return nil
    }
    var result: [Component] = []
    while position < tokens.count {
      if tokens[position] == end {
        position += 1
        return result
      }
      result.append(component(depth: depth))
    }
    return result
  }
}

/// Writes CSS tokens in a canonical form: identifiers and strings escaped so that the text holds
/// no `<`, no quote it did not open, no control character and no comment opener, and a `/**/`
/// between two tokens that would otherwise run together into one.
struct CSSWriter {
  private(set) var text = ""
  /// Whether the last thing written was a white-space token.
  private var endsWithWhitespace = false

  mutating func write(_ token: CSSToken) {
    switch token {
    case .ident(let name): append(Self.identifier(name))
    case .function(let name): writeFunction(name)
    case .atKeyword(let name): append("@" + Self.identifier(name))
    case .hash(let name): append("#" + Self.name(name))
    case .string(let value): append(Self.string(value))
    case .url(let address): writeURL(address)
    case .delim(let scalar): append(String(scalar))
    case .number(let number): append(number)
    case .percentage(let number): append(number + "%")
    case .dimension(let number, let unit): append(number + Self.unit(unit))
    case .whitespace:
      // One space for a run of white space; the space that ends an escape does not count.
      if !text.isEmpty, !endsWithWhitespace {
        text += " "
        endsWithWhitespace = true
      }
    case .colon: append(":")
    case .semicolon: append(";")
    case .comma: append(",")
    case .openSquare: append("[")
    case .closeSquare: append("]")
    case .openParen: append("(")
    case .closeParen: append(")")
    case .openCurly: append("{")
    case .closeCurly: append("}")
    case .badString, .badURL, .cdo, .cdc: break
    }
  }

  mutating func writeFunction(_ name: String) {
    append(Self.identifier(name) + "(")
  }

  mutating func writeURL(_ address: String) {
    append("url(" + Self.string(address) + ")")
  }

  mutating func writeRaw(_ piece: String) {
    append(piece)
  }

  private mutating func append(_ piece: String) {
    if let last = text.unicodeScalars.last, let first = piece.unicodeScalars.first,
      Self.runsTogether(last, first)
    {
      text += "/**/"
    }
    text += piece
    endsWithWhitespace = false
  }

  private static func isWordScalar(_ scalar: Unicode.Scalar) -> Bool {
    CSSTokenizer.isNameCharacter(scalar) || scalar == "\\"
  }

  /// Whether two pieces written next to each other would be read as one token, or open a
  /// comment.
  private static func runsTogether(_ last: Unicode.Scalar, _ first: Unicode.Scalar) -> Bool {
    let isDigit = ("0"..."9").contains(first)
    if last == "/" && first == "*" { return true }
    if isWordScalar(last) && (isWordScalar(first) || first == "(") { return true }
    if (last == "." || last == "+") && isDigit { return true }
    if (last == "#" || last == "@") && isWordScalar(first) { return true }
    return false
  }

  /// An identifier (CSSOM "serialize an identifier"), with every ASCII character other than
  /// letters, digits, `-` and `_` written as a hexadecimal escape.
  static func identifier(_ value: String) -> String {
    var result = ""
    let scalars = Array(value.unicodeScalars)
    for (index, scalar) in scalars.enumerated() {
      let isDigit = ("0"..."9").contains(scalar)
      if isDigit && (index == 0 || (index == 1 && scalars[0] == "-")) {
        result += hexEscape(scalar)
      } else if scalar == "-" && index == 0 && scalars.count == 1 {
        result += "\\2d "
      } else {
        result += nameScalar(scalar)
      }
    }
    return result
  }

  /// A name (the part of a hash after `#`): like an identifier, but it may start with a digit.
  static func name(_ value: String) -> String {
    value.unicodeScalars.map(nameScalar).joined()
  }

  /// A dimension's unit, escaped so that it cannot be read as part of the number (`e`
  /// followed by a digit) or run into it.
  private static func unit(_ value: String) -> String {
    let scalars = Array(value.unicodeScalars)
    guard let first = scalars.first else { return "" }
    // `1e3` is a number, so a unit `e3` (or `e+3`) must not be written as it is.
    if first == "e" || first == "E", scalars.count > 1 {
      let second = scalars[1]
      let third = scalars.count > 2 ? scalars[2] : " "
      let isDigit = { (scalar: Unicode.Scalar) in ("0"..."9").contains(scalar) }
      if isDigit(second) || ((second == "+" || second == "-") && isDigit(third)) {
        return hexEscape(first) + scalars.dropFirst().map(nameScalar).joined()
      }
    }
    return name(value)
  }

  private static func nameScalar(_ scalar: Unicode.Scalar) -> String {
    switch scalar {
    case "a"..."z", "A"..."Z", "0"..."9", "-", "_": String(scalar)
    case "\u{0}": "\u{FFFD}"
    case _ where scalar.value >= 0x80: String(scalar)
    default: hexEscape(scalar)
    }
  }

  /// A string in double quotes; quotes, backslashes, `<`, `>`, `&` and control characters
  /// escaped.
  static func string(_ value: String) -> String {
    var result = "\""
    for scalar in value.unicodeScalars {
      switch scalar {
      case "\"", "\\", "<", ">", "&": result += hexEscape(scalar)
      case "\u{0}": result += "\u{FFFD}"
      case _ where scalar.value < 0x20 || scalar.value == 0x7F: result += hexEscape(scalar)
      default: result.unicodeScalars.append(scalar)
      }
    }
    return result + "\""
  }

  private static func hexEscape(_ scalar: Unicode.Scalar) -> String {
    "\\" + String(scalar.value, radix: 16) + " "
  }
}
