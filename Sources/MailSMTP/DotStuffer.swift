import NIOCore

/// Turns a message, given in chunks, into SMTP DATA content (RFC 5321 4.5.2), keeping only a few
/// bits of state between chunks, so a chunk boundary anywhere (between CR and LF, before a dot
/// at a line start) changes nothing:
///
/// - every line end becomes CRLF: CRLF stays, and a bare LF or a bare CR becomes CRLF;
/// - a line that starts with "." gets a second ".";
/// - the last line end written is held back, so that ``finish(into:)`` writes it together with
///   the terminator: the whole CRLF "." CRLF always goes out in one write. A message that does
///   not end with a line end gets one.
struct DotStuffer {
  private var atLineStart = true
  private var pendingCR = false
  private var heldLineEnd = false

  private static let cr = UInt8(ascii: "\r")
  private static let lf = UInt8(ascii: "\n")
  private static let dot = UInt8(ascii: ".")

  /// Appends the stuffed form of `bytes` to `out`.
  mutating func process(_ bytes: UnsafeRawBufferPointer, into out: inout ByteBuffer) {
    var index = 0
    let count = bytes.count
    while index < count {
      let byte = bytes[index]
      if pendingCR {
        pendingCR = false
        lineEnd(&out)
        if byte == Self.lf {
          index += 1
          continue
        }
      }
      if byte == Self.cr {
        pendingCR = true
        index += 1
        continue
      }
      if byte == Self.lf {
        lineEnd(&out)
        index += 1
        continue
      }
      // A run of ordinary bytes up to the next CR or LF, copied in one go.
      writeHeld(&out)
      if atLineStart, byte == Self.dot { out.writeInteger(Self.dot) }
      atLineStart = false
      var end = index + 1
      while end < count, bytes[end] != Self.cr, bytes[end] != Self.lf { end += 1 }
      out.writeBytes(UnsafeRawBufferPointer(rebasing: bytes[index..<end]))
      index = end
    }
  }

  /// Appends what is left and the terminator: CRLF "." CRLF, or "." CRLF alone for an empty
  /// message (the CRLF of the DATA command then ends the empty content).
  mutating func finish(into out: inout ByteBuffer) {
    if pendingCR {
      pendingCR = false
      lineEnd(&out)
    }
    if !atLineStart { lineEnd(&out) }
    if heldLineEnd {
      heldLineEnd = false
      out.writeString("\r\n.\r\n")
    } else {
      out.writeString(".\r\n")
    }
  }

  private mutating func lineEnd(_ out: inout ByteBuffer) {
    writeHeld(&out)
    heldLineEnd = true
    atLineStart = true
  }

  private mutating func writeHeld(_ out: inout ByteBuffer) {
    if heldLineEnd {
      out.writeString("\r\n")
      heldLineEnd = false
    }
  }
}
