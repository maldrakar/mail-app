import SwiftSoup

@testable import MailContent

/// Checks sanitised output the way a browser would meet it: the output is parsed again, and
/// every element, attribute and piece of CSS of the parsed tree is checked.
///
/// Not fully independent of the sanitiser: elements and attributes are checked against
/// ``HTMLAllowList``, and CSS is read with the sanitiser's own ``CSSTokenizer``. What is written
/// here on its own: the address rules (``isSafeLink(_:)``, ``isSafeImage(_:remoteImagesAllowed:)``),
/// the list of CSS functions a browser may meet (``cssFunctions``), and a crude second CSS check
/// on the text itself, with CSS escapes and comments undone by a few lines of its own
/// (``crudeCSSViolations(_:remoteImagesAllowed:)``), so that a tokeniser fault that hides a load
/// from both the sanitiser and the first check is still caught.
enum SanitizerOutputCheck {
  /// The CSS functions a browser may meet in sanitised output: colours, maths, transforms,
  /// gradients, and the selector functions; `url` is checked on its own.
  static let cssFunctions: Set<String> = [
    "rgb", "rgba", "hsl", "hsla", "hwb", "lab", "lch", "oklab", "oklch", "color", "calc",
    "min", "max", "clamp", "linear-gradient", "radial-gradient", "repeating-linear-gradient",
    "repeating-radial-gradient", "conic-gradient", "repeating-conic-gradient", "translate",
    "translatex", "translatey", "scale", "scalex", "scaley", "rotate", "skew", "skewx", "skewy",
    "matrix", "not", "is", "where", "nth-child", "nth-last-child", "nth-of-type",
    "nth-last-of-type", "lang", "dir",
  ]

  /// What is wrong with `html` as output; empty when it is safe.
  static func violations(_ html: String, remoteImagesAllowed: Bool = false) throws -> [String] {
    let document = try SwiftSoup.parseHTML(html)
    var found: [String] = []
    let structure: Set<String> = ["#root", "html", "head", "body"]
    for element in try document.getAllElements() {
      let name = element.tagNameNormal()
      if !HTMLAllowList.elements.contains(name) && !structure.contains(name) {
        found.append("element <\(name)>")
      }
      for attribute in element.getAttributes() ?? Attributes() {
        let key = attribute.getKey().lowercased()
        let value = attribute.getValue()
        if key.hasPrefix("on") { found.append("event handler \(key) on <\(name)>") }
        if !HTMLAllowList.allows(key, on: name) { found.append("attribute \(key) on <\(name)>") }
        switch key {
        case "href":
          if !isSafeLink(value) { found.append("link \(value)") }
        case "src":
          if !isSafeImage(value, remoteImagesAllowed: remoteImagesAllowed) {
            found.append("image \(value)")
          }
        case "style":
          found += cssViolations(value, remoteImagesAllowed: remoteImagesAllowed)
        default:
          break
        }
      }
      if name == "style" {
        found += cssViolations(element.data(), remoteImagesAllowed: remoteImagesAllowed)
        if !element.children().isEmpty() { found.append("elements inside <style>") }
      }
    }
    return found
  }

  /// A link a browser may follow: `http`, `https`, `mailto`, or a fragment. The value is the
  /// parsed (entity-decoded) attribute, so it must already be clean: no white space or control
  /// characters at all.
  static func isSafeLink(_ value: String) -> Bool {
    guard !value.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7F }) else {
      return false
    }
    let lower = value.lowercased()
    return lower.hasPrefix("http://") || lower.hasPrefix("https://")
      || lower.hasPrefix("mailto:") || lower.hasPrefix("#")
  }

  /// An image address that loads nothing remote (or, when allowed, only from http(s)).
  static func isSafeImage(_ value: String, remoteImagesAllowed: Bool) -> Bool {
    guard !value.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7F }) else {
      return false
    }
    let lower = value.lowercased()
    if lower.hasPrefix("cid:") { return true }
    if lower.hasPrefix("data:image/") {
      let type = lower.dropFirst("data:".count).prefix { $0 != ";" && $0 != "," }
      return type != "image/svg+xml" && lower.contains(",")
    }
    if lower.hasPrefix("http://") || lower.hasPrefix("https://") { return remoteImagesAllowed }
    return false
  }

  /// What is wrong with a piece of CSS as a browser reads it.
  static func cssViolations(_ css: String, remoteImagesAllowed: Bool) -> [String] {
    var found = crudeCSSViolations(css, remoteImagesAllowed: remoteImagesAllowed)
    let tokens = CSSTokenizer.tokens(css)
    let functions = cssFunctions
    for (index, token) in tokens.enumerated() {
      switch token {
      case .function(let name):
        let lower = name.lowercased()
        if lower == "url" {
          let next = tokens[(index + 1)...].first { $0 != .whitespace }
          guard case .string(let address) = next,
            isSafeImage(address, remoteImagesAllowed: remoteImagesAllowed)
          else {
            found.append("css url \(String(describing: next))")
            continue
          }
        } else if !functions.contains(lower) {
          found.append("css function \(name)")
        }
      case .url(let address):
        if !isSafeImage(address, remoteImagesAllowed: remoteImagesAllowed) {
          found.append("css url \(address)")
        }
      case .atKeyword(let name):
        if name.lowercased() != "media" { found.append("css @\(name)") }
      case .ident(let name):
        let lower = name.lowercased()
        if ["behavior", "-moz-binding", "expression"].contains(lower) {
          found.append("css ident \(name)")
        }
        if lower == "position" {
          let value = tokens[(index + 1)...].filter { $0 != .whitespace }.prefix(2)
          if value.first == .colon, case .ident(let position) = value.last,
            !["static", "relative"].contains(position.lowercased())
          {
            found.append("css position \(position)")
          }
        }
      case .badString, .badURL, .cdo, .cdc:
        found.append("css \(token)")
      case .delim(let scalar) where scalar == "<" || scalar == "\\":
        found.append("css delim \(scalar)")
      default:
        break
      }
    }
    if css.contains("<") { found.append("css text holds <") }
    return found
  }

  /// A crude check of CSS as text: escapes and comments undone, in lower case, it must not hold
  /// anything that loads or runs, nor a remote `url(` when remote images are blocked. Stricter
  /// than a browser (text in strings counts too), which sanitised output can afford.
  static func crudeCSSViolations(_ css: String, remoteImagesAllowed: Bool) -> [String] {
    let text = unescapedCSS(css).lowercased()
    var found: [String] = []
    for word in ["@import", "expression(", "behavior", "-moz-binding", "image-set(", "javascript:"]
    where text.contains(word) {
      found.append("css text holds \(word)")
    }
    if !remoteImagesAllowed {
      var rest = text[...]
      while let range = rest.range(of: "url(") {
        let address = rest[range.upperBound...].drop { $0 == " " || $0 == "\"" || $0 == "'" }
        if address.hasPrefix("http") || address.hasPrefix("//") {
          found.append("css text loads \(address.prefix(40))")
        }
        rest = rest[range.upperBound...]
      }
    }
    return found
  }

  /// CSS with comments removed and escapes undone: `\` and up to six hex digits (and one white
  /// space after them) give that character; `\` and a line break give nothing; `\` and any other
  /// character give that character.
  static func unescapedCSS(_ css: String) -> String {
    var scalars = Array(css.unicodeScalars)
    var withoutComments: [Unicode.Scalar] = []
    var index = 0
    while index < scalars.count {
      if scalars[index] == "/", index + 1 < scalars.count, scalars[index + 1] == "*" {
        index += 2
        while index + 1 < scalars.count, !(scalars[index] == "*" && scalars[index + 1] == "/") {
          index += 1
        }
        index += 2
        continue
      }
      withoutComments.append(scalars[index])
      index += 1
    }
    scalars = withoutComments
    var result = String.UnicodeScalarView()
    index = 0
    while index < scalars.count {
      guard scalars[index] == "\\", index + 1 < scalars.count else {
        result.append(scalars[index])
        index += 1
        continue
      }
      index += 1
      var hex = ""
      while hex.count < 6, index < scalars.count, scalars[index].properties.isASCIIHexDigit {
        hex.unicodeScalars.append(scalars[index])
        index += 1
      }
      if hex.isEmpty {
        if scalars[index] != "\n" { result.append(scalars[index]) }
        index += 1
      } else {
        result.append(Unicode.Scalar(UInt32(hex, radix: 16) ?? 0xFFFD) ?? "\u{FFFD}")
        if index < scalars.count, [" ", "\t", "\n"].contains(scalars[index]) { index += 1 }
      }
    }
    return String(result)
  }
}
