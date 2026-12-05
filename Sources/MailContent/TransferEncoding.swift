import Foundation

/// A part's Content-Transfer-Encoding.
public enum TransferEncoding: Sendable, Hashable {
  case sevenBit
  case eightBit
  case binary
  case base64
  case quotedPrintable
  /// An encoding this parser does not know, in lower case. Its content is given as it is.
  case unknown(String)

  /// The encoding a header value names; a missing or empty value is 7bit (RFC 2045).
  init(headerValue: String?) {
    let name = (headerValue ?? "").trimmingCharacters(in: .whitespaces).lowercased()
    switch name {
    case "", "7bit": self = .sevenBit
    case "8bit": self = .eightBit
    case "binary": self = .binary
    case "base64": self = .base64
    case "quoted-printable": self = .quotedPrintable
    default: self = .unknown(name)
    }
  }

  /// Whether content in this encoding is given as it is stored.
  var isIdentity: Bool {
    switch self {
    case .base64, .quotedPrintable: false
    default: true
    }
  }
}

/// Decoding of transfer-encoded content, lenient: no input fails, and the work is one pass. Each
/// decoder writes into a buffer of at least ``maximumDecodedCount(of:_:)`` bytes and returns how
/// many it wrote, so the caller allocates the result once.
enum TransferDecoding {
  /// The decoded bytes of `encoded`, in one allocation.
  static func bytes(_ encoded: UnsafeRawBufferPointer, _ encoding: TransferEncoding) -> [UInt8] {
    [UInt8](unsafeUninitializedCapacity: maximumDecodedCount(of: encoded.count, encoding)) {
      buffer, count in
      count = decode(encoded, encoding, into: UnsafeMutableRawBufferPointer(buffer))
    }
  }

  /// The decoded bytes of `encoded` as data, in one allocation.
  static func data(_ encoded: UnsafeRawBufferPointer, _ encoding: TransferEncoding) -> Data {
    var output = Data(count: maximumDecodedCount(of: encoded.count, encoding))
    let written = output.withUnsafeMutableBytes { decode(encoded, encoding, into: $0) }
    output.count = written
    return output
  }

  /// An upper bound of the decoded size of `count` encoded bytes.
  static func maximumDecodedCount(of count: Int, _ encoding: TransferEncoding) -> Int {
    if case .base64 = encoding { return count / 4 * 3 + 3 }
    return count
  }

  static func decode(
    _ encoded: UnsafeRawBufferPointer, _ encoding: TransferEncoding,
    into out: UnsafeMutableRawBufferPointer
  ) -> Int {
    switch encoding {
    case .base64: return base64(encoded, into: out)
    case .quotedPrintable: return quotedPrintable(encoded, into: out)
    default:
      if let base = encoded.baseAddress {
        out.copyMemory(from: UnsafeRawBufferPointer(start: base, count: encoded.count))
      }
      return encoded.count
    }
  }

  /// Base64, skipping every byte outside the alphabet (line breaks, spaces, noise). Padding ends
  /// a group: bits left over before it are dropped, and decoding goes on after it, so that
  /// encoded chunks joined one after another decode as they were.
  static func base64(_ encoded: UnsafeRawBufferPointer, into out: UnsafeMutableRawBufferPointer)
    -> Int
  {
    var state = Base64State()
    return state.decode(encoded, into: out)
  }

  /// Base64 decoding that can be given its input in pieces: the bits of a group left over at the
  /// end of one piece are carried into the next. Each piece needs room for
  /// ``maximumDecodedCount(of:_:)`` bytes.
  struct Base64State {
    private var accumulator: UInt32 = 0
    private var bits = 0

    mutating func decode(_ encoded: UnsafeRawBufferPointer, into out: UnsafeMutableRawBufferPointer)
      -> Int
    {
      var count = 0
      for byte in encoded {
        let value = base64Values[Int(byte)]
        if value == padding {
          accumulator = 0
          bits = 0
          continue
        }
        guard value != invalid else { continue }
        accumulator = accumulator << 6 | UInt32(value)
        bits += 6
        if bits >= 8 {
          bits -= 8
          out[count] = UInt8(truncatingIfNeeded: accumulator >> UInt32(bits))
          count += 1
          accumulator &= (1 << UInt32(bits)) - 1
        }
      }
      return count
    }
  }

  /// Where quoted-printable content in `encoded` may be split so that its pieces, decoded one
  /// after another, give what the whole gives: after the last line break before `limit`, else
  /// at the last place before it that is neither inside an `=XX` nor after white space, an `=`
  /// or a CR; when there is none, the first such place after `limit`, else the end.
  static func quotedPrintableSplit(_ encoded: UnsafeRawBufferPointer, before limit: Int) -> Int {
    let count = encoded.count
    guard limit < count else { return count }
    func isSafe(_ cut: Int) -> Bool {
      let last = encoded[cut - 1]
      if last == ASCII.space || last == ASCII.tab || last == ASCII.equals || last == ASCII.cr {
        return false
      }
      return cut < 2 || encoded[cut - 2] != ASCII.equals
    }
    var cut = limit
    while cut > 0 {
      if encoded[cut - 1] == ASCII.lf { return cut }
      cut -= 1
    }
    cut = limit
    while cut > 0 {
      if isSafe(cut) { return cut }
      cut -= 1
    }
    cut = limit + 1
    while cut < count {
      if isSafe(cut) { return cut }
      cut += 1
    }
    return count
  }

  /// Quoted-printable (RFC 2045): `=XX` is a byte (either case of hexadecimal), `=` at the end
  /// of a line (CRLF or bare LF, white space allowed before it) is a soft line break, white space
  /// at the end of a line is dropped, and an `=` that is neither stays as it is.
  static func quotedPrintable(
    _ encoded: UnsafeRawBufferPointer, into out: UnsafeMutableRawBufferPointer
  ) -> Int {
    let count = encoded.count
    var length = 0
    var index = 0
    func isBlank(_ position: Int) -> Bool {
      encoded[position] == ASCII.space || encoded[position] == ASCII.tab
    }
    while index < count {
      let byte = encoded[index]
      if byte == ASCII.equals {
        if index + 2 < count, let high = hexValue(encoded[index + 1]),
          let low = hexValue(encoded[index + 2])
        {
          out[length] = high << 4 | low
          length += 1
          index += 3
          continue
        }
        var next = index + 1
        while next < count, isBlank(next) { next += 1 }
        if next == count {
          index = count
        } else if encoded[next] == ASCII.lf {
          index = next + 1
        } else if encoded[next] == ASCII.cr, next + 1 < count, encoded[next + 1] == ASCII.lf {
          index = next + 2
        } else {
          out[length] = byte
          length += 1
          index += 1
        }
      } else if byte == ASCII.space || byte == ASCII.tab {
        var next = index
        while next < count, isBlank(next) { next += 1 }
        let atLineEnd =
          next == count || encoded[next] == ASCII.lf
          || (encoded[next] == ASCII.cr && next + 1 < count && encoded[next + 1] == ASCII.lf)
        if !atLineEnd {
          for position in index..<next {
            out[length] = encoded[position]
            length += 1
          }
        }
        index = next
      } else {
        out[length] = byte
        length += 1
        index += 1
      }
    }
    return length
  }

  private static func hexValue(_ byte: UInt8) -> UInt8? {
    switch byte {
    case UInt8(ascii: "0")...UInt8(ascii: "9"): byte - UInt8(ascii: "0")
    case UInt8(ascii: "a")...UInt8(ascii: "f"): byte - UInt8(ascii: "a") + 10
    case UInt8(ascii: "A")...UInt8(ascii: "F"): byte - UInt8(ascii: "A") + 10
    default: nil
    }
  }

  private static let invalid: UInt8 = 0xFF
  private static let padding: UInt8 = 0xFE

  /// The value of each byte in the Base64 alphabet; ``invalid`` outside it, ``padding`` for `=`.
  private static let base64Values: [UInt8] = {
    var table = [UInt8](repeating: invalid, count: 256)
    for (value, byte) in "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8
      .enumerated()
    {
      table[Int(byte)] = UInt8(value)
    }
    table[Int(UInt8(ascii: "="))] = padding
    return table
  }()
}

/// Byte values the parser looks for.
enum ASCII {
  static let tab = UInt8(ascii: "\t")
  static let lf = UInt8(ascii: "\n")
  static let cr = UInt8(ascii: "\r")
  static let space = UInt8(ascii: " ")
  static let quote = UInt8(ascii: "\"")
  static let percent = UInt8(ascii: "%")
  static let apostrophe = UInt8(ascii: "'")
  static let openParenthesis = UInt8(ascii: "(")
  static let closeParenthesis = UInt8(ascii: ")")
  static let star = UInt8(ascii: "*")
  static let comma = UInt8(ascii: ",")
  static let dash = UInt8(ascii: "-")
  static let slash = UInt8(ascii: "/")
  static let colon = UInt8(ascii: ":")
  static let semicolon = UInt8(ascii: ";")
  static let lessThan = UInt8(ascii: "<")
  static let equals = UInt8(ascii: "=")
  static let greaterThan = UInt8(ascii: ">")
  static let at = UInt8(ascii: "@")
  static let backslash = UInt8(ascii: "\\")

  static func isWhitespace(_ byte: UInt8) -> Bool {
    byte == space || byte == tab || byte == cr || byte == lf
  }

  static func lowercased(_ byte: UInt8) -> UInt8 {
    byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z") ? byte | 0x20 : byte
  }
}
