/// The address rules of the HTML sanitiser (0021): which links and image sources are kept.
///
/// An address is read the way a browser's URL parser reads it (after the HTML parser has decoded
/// entities): leading and trailing C0 controls and spaces are ignored, and tabs and line breaks
/// anywhere are removed. What is kept is that cleaned form, with `http` and `https` addresses
/// written as the URL parser reads them (``web(_:scheme:)``), so the browser sees exactly the
/// address that was checked. Any other control character, or a scheme that is not made only of
/// ASCII letters, digits, `+`, `-` and `.`, rejects the address.
enum URLFilter {
  /// What an image address is.
  enum Image: Equatable {
    /// An address that never leaves the device (`cid:`, raster `data:image/...`).
    case local(String)
    /// An `http` or `https` address.
    case remote(String)
    /// Anything else: never loaded.
    case rejected
  }

  /// The raster image types accepted in `data:` addresses. SVG is not: it can hold scripts and
  /// its own remote loads.
  static let dataImageTypes: Set<String> = [
    "image/png", "image/jpeg", "image/jpg", "image/pjpeg", "image/gif", "image/webp", "image/bmp",
    "image/avif", "image/x-icon", "image/vnd.microsoft.icon",
  ]

  /// The schemes a link may use.
  static let linkSchemes: Set<String> = ["http", "https", "mailto"]

  /// The link address to keep, or `nil`: `http`, `https`, `mailto`, or a fragment within the
  /// message (`#name`).
  static func link(_ raw: String) -> String? {
    guard let cleaned = clean(raw), !cleaned.isEmpty else { return nil }
    if cleaned.hasPrefix("#") { return cleaned }
    guard let scheme = scheme(of: cleaned), linkSchemes.contains(scheme) else { return nil }
    return scheme == "mailto" ? cleaned : web(cleaned, scheme: scheme)
  }

  /// An `http` or `https` address in the form a browser's URL parser gives it: the scheme in
  /// lower case followed by `//`, whatever slashes and backslashes followed the colon (the parser
  /// skips any number of either before the host, so `https:example.com` and
  /// `http:\\example.com` mean `https://example.com` and `http://example.com`).
  static func web(_ address: String, scheme: String) -> String {
    let rest = address.unicodeScalars.dropFirst(scheme.unicodeScalars.count + 1)
      .drop { $0 == "/" || $0 == "\\" }
    return scheme + "://" + String(String.UnicodeScalarView(rest))
  }

  /// What the image address is, cleaned.
  static func image(_ raw: String) -> Image {
    guard let cleaned = clean(raw), let scheme = scheme(of: cleaned) else { return .rejected }
    switch scheme {
    case "cid":
      return cleaned.count > 4 ? .local(cleaned) : .rejected
    case "data":
      return isRasterData(cleaned) ? .local(cleaned) : .rejected
    case "http", "https":
      return .remote(web(cleaned, scheme: scheme))
    default:
      return .rejected
    }
  }

  /// The address as a browser reads it, or `nil` when it holds a control character other than
  /// the tabs and line breaks a browser removes.
  static func clean(_ raw: String) -> String? {
    var scalars = Substring(raw).unicodeScalars[...]
    while let first = scalars.first, first.value <= 0x20 { scalars.removeFirst() }
    while let last = scalars.last, last.value <= 0x20 { scalars.removeLast() }
    var result = String.UnicodeScalarView()
    for scalar in scalars {
      switch scalar.value {
      case 0x09, 0x0A, 0x0D: continue
      case 0x00...0x1F, 0x7F: return nil
      default: result.append(scalar)
      }
    }
    return String(result)
  }

  /// The scheme in lower case, or `nil` for an address without one (a relative address) or with
  /// a malformed one.
  static func scheme(of address: String) -> String? {
    var scheme = ""
    for scalar in address.unicodeScalars {
      switch scalar {
      case ":":
        return scheme.isEmpty ? nil : scheme
      case "a"..."z", "A"..."Z":
        scheme.unicodeScalars.append(Unicode.Scalar(scalar.value | 0x20)!)
      case "0"..."9", "+", "-", ".":
        guard !scheme.isEmpty else { return nil }
        scheme.unicodeScalars.append(scalar)
      default:
        return nil
      }
    }
    return nil
  }

  /// Whether a `data:` address holds a raster image: its media type (before `;` or `,`, spaces
  /// trimmed, in any case) is one of ``dataImageTypes``.
  private static func isRasterData(_ address: String) -> Bool {
    let afterScheme = address.unicodeScalars.dropFirst(5)
    guard afterScheme.contains(",") else { return false }
    let type = String(String.UnicodeScalarView(afterScheme.prefix { $0 != ";" && $0 != "," }))
    return dataImageTypes.contains(type.trimmingASCIIWhitespace().lowercased())
  }
}
