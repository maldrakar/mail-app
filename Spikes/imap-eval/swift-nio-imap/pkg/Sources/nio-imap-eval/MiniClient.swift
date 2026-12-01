// The client layer we have to write ourselves on top of NIOIMAP's channel handler: connection
// setup (TCP, TLS with a custom trust root, timeouts), tag generation, command/response
// correlation, IDLE, and streaming delivery of responses. One command in flight at a time.

import Foundation
import NIOCore
import NIOIMAP
import NIOPosix
import NIOSSL

struct IMAPFailure: Error, CustomStringConvertible {
  var description: String
  init(_ description: String) { self.description = description }
}

enum Security {
  case plaintext
  case tls(caPEMPath: String, serverName: String)
}

/// Closes the channel with an error when nothing has been read for `readTimeout`.
final class ReadTimeoutHandler: ChannelInboundHandler, Sendable {
  typealias InboundIn = NIOAny
  struct ReadTimeout: Error {}
  func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
    if let event = event as? IdleStateHandler.IdleStateEvent, event == .read {
      context.fireErrorCaught(ReadTimeout())
      context.close(promise: nil)
    } else {
      context.fireUserInboundEventTriggered(event)
    }
  }
}

typealias IMAPChannel = NIOAsyncChannel<Response, IMAPClientHandler.Message>

final class MiniClient {
  private var inbound: NIOAsyncChannelInboundStream<Response>.AsyncIterator
  private let outbound: NIOAsyncChannelOutboundWriter<IMAPClientHandler.Message>
  private var nextTag = 1
  var greeting: Response?

  private init(
    inbound: NIOAsyncChannelInboundStream<Response>.AsyncIterator,
    outbound: NIOAsyncChannelOutboundWriter<IMAPClientHandler.Message>
  ) {
    self.inbound = inbound
    self.outbound = outbound
  }

  /// Connects, waits for the greeting, runs `body`, then closes the connection.
  static func with<T>(
    host: String, port: Int, security: Security,
    connectTimeout: TimeAmount = .seconds(5), readTimeout: TimeAmount? = .seconds(30),
    _ body: (MiniClient) async throws -> T
  ) async throws -> T {
    let sslContext: NIOSSLContext?
    let serverName: String?
    switch security {
    case .plaintext:
      sslContext = nil
      serverName = nil
    case .tls(let path, let name):
      var config = TLSConfiguration.makeClientConfiguration()
      config.trustRoots = .certificates(try NIOSSLCertificate.fromPEMFile(path))
      sslContext = try NIOSSLContext(configuration: config)
      serverName = name
    }
    let channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
      .connectTimeout(connectTimeout)
      .connect(host: host, port: port) { channel in
        channel.eventLoop.makeCompletedFuture {
          let ops = channel.pipeline.syncOperations
          if let sslContext {
            try ops.addHandler(NIOSSLClientHandler(context: sslContext, serverHostname: serverName))
          }
          if let readTimeout {
            try ops.addHandler(IdleStateHandler(readTimeout: readTimeout))
            try ops.addHandler(ReadTimeoutHandler())
          }
          try ops.addHandler(IMAPClientHandler())
          return try IMAPChannel(wrappingChannelSynchronously: channel)
        }
      }
    return try await channel.executeThenClose { inbound, outbound in
      let client = MiniClient(inbound: inbound.makeAsyncIterator(), outbound: outbound)
      client.greeting = try await client.next()
      return try await body(client)
    }
  }

  /// Next response, or an error if the stream ended.
  func next() async throws -> Response {
    guard let response = try await inbound.next() else {
      throw IMAPFailure("connection closed by peer")
    }
    return response
  }

  /// Sends a command and passes every response before its tagged completion to `onResponse`
  /// (streaming: nothing is buffered here). Throws if the server answers NO/BAD.
  @discardableResult
  func run(
    _ command: Command, allowNo: Bool = false,
    _ onResponse: (Response) throws -> Void = { _ in }
  ) async throws -> TaggedResponse {
    let tag = Command.Tag("A\(nextTag)")!
    nextTag += 1
    try await outbound.write(.part(.tagged(TaggedCommand(tag: tag, command: command))))
    while true {
      let response = try await next()
      if case .tagged(let tagged) = response, tagged.tag == tag {
        if case .ok = tagged.state { return tagged }
        if allowNo { return tagged }
        throw IMAPFailure("\(command) failed: \(tagged.state)")
      }
      try onResponse(response)
    }
  }

  /// IDLE until `stop` returns true for a response, then DONE and wait for completion.
  func idle(until stop: (Response) -> Bool) async throws {
    let tag = Command.Tag("A\(nextTag)")!
    nextTag += 1
    try await outbound.write(.part(.tagged(TaggedCommand(tag: tag, command: .idleStart))))
    var started = false
    while true {
      let response = try await next()
      if case .idleStarted = response {
        started = true
        continue
      }
      if case .tagged(let tagged) = response, tagged.tag == tag {
        throw IMAPFailure("IDLE ended early: \(tagged.state)")
      }
      if started, stop(response) { break }
    }
    try await outbound.write(.part(.idleDone))
    while true {
      if case .tagged(let tagged) = try await next(), tagged.tag == tag { return }
    }
  }

  func login(_ user: String, _ password: String) async throws {
    try await run(.login(username: user, password: password))
  }
}
