import SwiftSoup

@testable import MailContent

/// Checks sanitised output the way a browser would meet it: the output is parsed again, and
/// every element, attribute and piece of CSS of the parsed tree is checked against rules written
/// here independently of the sanitiser's own address and CSS code.
enum SanitizerOutputCheck {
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
    var found: [String] = []
    let tokens = CSSTokenizer.tokens(css)
    let functions = CSSSanitizer.functions.union(CSSSanitizer.selectorFunctions)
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
}
