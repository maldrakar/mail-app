import SwiftSoup

@testable import MailContent

/// Checks sanitised output the way a browser would meet it: the output is parsed again, and
/// every element, attribute and piece of CSS of the parsed tree is checked.
///
/// Written independently of the sanitiser's code: its own lists of the elements and attributes
/// that cannot run code or load anything (``inertElements``, ``inertAttributes``), its own
/// address rules (``isSafeLink(_:)``, ``isSafeImage(_:remoteImagesAllowed:)``), its own list of
/// the CSS functions a browser may meet (``cssFunctions``), and a crude CSS check on the text
/// itself, with CSS escapes and comments undone by a few lines of its own
/// (``crudeCSSViolations(_:remoteImagesAllowed:)``). The one piece shared with the sanitiser is
/// the CSS tokeniser (``CSSTokenizer``) of the finer CSS check; a tokeniser fault that hid a load
/// from both would still be caught by the crude check.
enum SanitizerOutputCheck {
  /// Elements that neither run code, embed another document, load anything by themselves nor
  /// change how the parser reads what follows (`style` is checked on its own).
  static let inertElements: Set<String> = [
    "html", "head", "body", "a", "abbr", "acronym", "address", "article", "aside", "b", "bdi",
    "bdo", "big", "blockquote", "br", "caption", "center", "cite", "code", "col", "colgroup", "dd",
    "del", "details", "dfn", "div", "dl", "dt", "em", "figcaption", "figure", "font", "footer",
    "h1", "h2", "h3", "h4", "h5", "h6", "header", "hr", "i", "img", "ins", "kbd", "li", "main",
    "mark", "nav", "ol", "p", "pre", "q", "rp", "rt", "ruby", "s", "samp", "section", "small",
    "span", "strike", "strong", "style", "sub", "summary", "sup", "table", "tbody", "td", "tfoot",
    "th", "thead", "time", "tr", "tt", "u", "ul", "var", "wbr",
  ]

  /// Attributes that hold no address and run nothing (`href`, `src` and `style` are checked on
  /// their own, and so is ``remoteImageMarker``).
  static let inertAttributes: Set<String> = [
    "abbr", "align", "alink", "alt", "bgcolor", "border", "cellpadding", "cellspacing", "class",
    "color", "colspan", "datetime", "dir", "face", "frame", "headers", "height", "hspace", "id",
    "lang", "link", "name", "noshade", "nowrap", "open", "reversed", "rowspan", "rules", "scope",
    "size", "span", "start", "summary", "text", "title", "type", "valign", "value", "vlink",
    "vspace", "width",
  ]

  /// The sanitiser's mark on an image whose remote address it removed: only on an `img` without
  /// `src`, only with this value.
  static let remoteImageMarker = (name: "data-mail-remote-image", value: "blocked")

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
    for element in try document.getAllElements() {
      let name = element.tagNameNormal()
      if !inertElements.contains(name) && name != "#root" {
        found.append("element <\(name)>")
      }
      for attribute in element.getAttributes() ?? Attributes() {
        let key = attribute.getKey().lowercased()
        let value = attribute.getValue()
        if key.hasPrefix("on") { found.append("event handler \(key) on <\(name)>") }
        switch key {
        case _ where inertAttributes.contains(key):
          break
        case remoteImageMarker.name:
          if name != "img" || value != remoteImageMarker.value || element.hasAttr("src") {
            found.append("marker \(key)=\(value) on <\(name)>")
          }
        case "href":
          if !isSafeLink(value) { found.append("link \(value)") }
        case "src":
          if !isSafeImage(value, remoteImagesAllowed: remoteImagesAllowed) {
            found.append("image \(value)")
          }
        case "style":
          found += cssViolations(value, remoteImagesAllowed: remoteImagesAllowed)
        default:
          found.append("attribute \(key) on <\(name)>")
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
  /// characters at all, and an `http` or `https` address written out in full (`https://` and a
  /// host), leaving nothing for a browser's URL parser to repair: `https:javascript:x`,
  /// `http:\\host` and `https:///host` are not accepted.
  static func isSafeLink(_ value: String) -> Bool {
    guard !value.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7F }) else {
      return false
    }
    let lower = value.lowercased()
    if lower.hasPrefix("mailto:") || lower.hasPrefix("#") { return true }
    return isFullWebAddress(lower)
  }

  /// Whether `address` (in lower case) starts with `http://` or `https://` and then a host:
  /// neither a further slash nor a backslash.
  static func isFullWebAddress(_ address: String) -> Bool {
    for prefix in ["http://", "https://"] where address.hasPrefix(prefix) {
      guard let first = address.dropFirst(prefix.count).first else { return false }
      return first != "/" && first != "\\"
    }
    return false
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
    return remoteImagesAllowed && isFullWebAddress(lower)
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
