import NIOCore

/// Keeps the server's tagged answer to an APPEND that comes while the message is still being
/// sent: most often before the server asked for the message (`+`), as a server refuses an
/// APPEND to a missing mailbox with `NO [TRYCREATE]` (RFC 9051 6.3.12).
///
/// swift-nio-imap 0.5.0 treats a tagged response during an APPEND's message as an unexpected
/// response: it fails the connection and drops the response, so its code and text would be
/// lost. This handler sits between the activity tracker and the IMAP codec and passes every
/// buffer on unchanged. While armed with a tag (from just before the APPEND is written until the
/// command ends), it splits the incoming bytes into lines, skipping the literals that lines
/// announce (`{n}`), and keeps the first line that starts with the tag. The connection reads it
/// back when the APPEND failed, and reports the server's answer instead of the protocol error.
///
/// Confined to its channel's event loop, like every channel handler.
final class EarlyAnswerSniffer: ChannelInboundHandler {
  typealias InboundIn = ByteBuffer
  typealias InboundOut = ByteBuffer

  /// The longest line kept, in bytes; the tagged answer to an APPEND is a short status line.
  static let lineLimit = 8 * 1024
  /// How many of a longer line's last bytes are kept, to find the literal it may announce.
  private static let tailLimit = 32

  private var prefix: [UInt8]?
  private var line: [UInt8] = []
  private var tail: [UInt8] = []
  private var overflowed = false
  private var literalRemaining = 0
  private var answer: [UInt8]?

  /// Starts looking for the tagged answer to the command `tag`, at the start of a line.
  func arm(tag: String) {
    prefix = Array("\(tag) ".utf8)
    line.removeAll(keepingCapacity: true)
    tail.removeAll()
    overflowed = false
    literalRemaining = 0
    answer = nil
  }

  /// Stops looking and returns the answer's line (with its CRLF), if one came.
  func disarm() -> [UInt8]? {
    defer {
      prefix = nil
      answer = nil
      line.removeAll()
      tail.removeAll()
    }
    return answer
  }

  func channelRead(context: ChannelHandlerContext, data: NIOAny) {
    if prefix != nil, answer == nil {
      scan(unwrapInboundIn(data).readableBytesView)
    }
    context.fireChannelRead(data)
  }

  /// Looks for the answer in `bytes`, the next bytes received (internal for tests).
  func scan(_ bytes: ByteBufferView) {
    var index = bytes.startIndex
    while index < bytes.endIndex, answer == nil {
      if literalRemaining > 0 {
        let skipped = min(literalRemaining, bytes.endIndex - index)
        literalRemaining -= skipped
        index += skipped
        continue
      }
      let byte = bytes[index]
      index += 1
      if byte == UInt8(ascii: "\n") {
        endLine()
      } else if !overflowed, line.count < Self.lineLimit {
        line.append(byte)
      } else {
        if !overflowed {
          overflowed = true
          tail = Array(line.suffix(Self.tailLimit))
        }
        tail.append(byte)
        if tail.count > 2 * Self.tailLimit { tail.removeFirst(tail.count - Self.tailLimit) }
      }
    }
  }

  private func endLine() {
    defer {
      line.removeAll(keepingCapacity: true)
      tail.removeAll()
      overflowed = false
    }
    var ending = overflowed ? tail : line
    if ending.last == UInt8(ascii: "\r") { ending.removeLast() }
    if !overflowed, let prefix, ending.starts(with: prefix) {
      answer = ending + Array("\r\n".utf8)
      return
    }
    literalRemaining = Self.literalLength(ending) ?? 0
  }

  /// The size of the literal announced at the end of `line` (`{n}`, or `{n+}` and `~{n}`), if
  /// any.
  static func literalLength(_ line: [UInt8]) -> Int? {
    guard line.last == UInt8(ascii: "}"), let open = line.lastIndex(of: UInt8(ascii: "{")) else {
      return nil
    }
    var digits = line[(open + 1)..<(line.count - 1)]
    if digits.last == UInt8(ascii: "+") { digits = digits.dropLast() }
    guard !digits.isEmpty, digits.count <= 18,
      digits.allSatisfy({ $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") })
    else { return nil }
    return Int(String(decoding: digits, as: UTF8.self))
  }
}

/// Thread-safe handle the connection uses to arm and read the ``EarlyAnswerSniffer``.
struct SnifferControl: Sendable {
  let eventLoop: any EventLoop
  let sniffer: NIOLoopBound<EarlyAnswerSniffer>

  /// Arms the sniffer; runs on the event loop before anything written after this call.
  func arm(tag: String) {
    eventLoop.execute { sniffer.value.arm(tag: tag) }
  }

  /// Disarms the sniffer without waiting.
  func disarm() {
    eventLoop.execute { _ = sniffer.value.disarm() }
  }

  /// Disarms the sniffer and returns the answer it kept, if any.
  func takeAnswer() async -> [UInt8]? {
    (try? await eventLoop.submit { sniffer.value.disarm() }.get()) ?? nil
  }
}
