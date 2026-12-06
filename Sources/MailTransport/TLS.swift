import Foundation
import NIOCore
import NIOSSL

/// Settings for a TLS connection to a mail server.
public struct TLSOptions: Sendable, Hashable {
  /// Which certificate authorities are trusted.
  public var trustRoots: TrustRoots
  /// The name the server certificate is verified against. `nil` means the host connected to.
  ///
  /// What is verified, besides a certificate chain to one of ``trustRoots``:
  /// - When the name is a DNS name, it is sent in SNI, and the certificate must carry a
  ///   matching DNS name in its subjectAltName: equal ignoring case, or a wildcard `*.` that
  ///   stands for exactly one leftmost label. IP-address entries never satisfy a DNS name, even
  ///   when they equal the address actually connected to.
  /// - When the name is an IP address literal, no SNI is sent, and the certificate must carry
  ///   an IP-address entry equal to the address actually connected to.
  public var serverName: String?

  /// Creates TLS settings. The default trusts the system's certificate authorities.
  public init(trustRoots: TrustRoots = .system, serverName: String? = nil) {
    self.trustRoots = trustRoots
    self.serverName = serverName
  }
}

/// The certificate authorities a TLS connection trusts.
public enum TrustRoots: Sendable, Hashable {
  /// The platform's trust store.
  case system
  /// Only the given certificates, PEM-encoded (one or more `BEGIN CERTIFICATE` blocks), for
  /// example a self-hosted server's own certificate authority or a test server's certificate.
  case pemCertificates(Data)
}

/// TLS settings that cannot be used: trust roots that cannot be read, or a configuration
/// swift-nio-ssl refuses. Protocol clients report it as an invalid configuration.
public struct TLSSetupError: Error, Hashable, CustomStringConvertible {
  /// What is wrong, in words.
  public var detail: String

  public var description: String { detail }
}

/// The client side of TLS for one server: the context (TLS 1.2 or later, the chain always
/// verified against the trust roots) and the name to verify.
///
/// The handlers it makes go below the protocol's codec: at connect for implicit TLS (see
/// ``PosixConnector``), or at the front of the pipeline when a plaintext connection is upgraded
/// in place (STARTTLS).
public struct TLSClientSetup: Sendable {
  /// The swift-nio-ssl client context.
  public let context: NIOSSLContext
  /// The DNS name to verify and send in SNI, or `nil` to verify the peer's IP address.
  public let serverName: String?

  /// Builds the context for `options`, for a connection to `host`.
  public init(options: TLSOptions, host: String) throws(TLSSetupError) {
    var tls = TLSConfiguration.makeClientConfiguration()
    tls.certificateVerification = .fullVerification
    tls.minimumTLSVersion = .tlsv12
    switch options.trustRoots {
    case .system:
      tls.trustRoots = .default
    case .pemCertificates(let pem):
      let certificates: [NIOSSLCertificate]
      do {
        certificates = try NIOSSLCertificate.fromPEMBytes(Array(pem))
      } catch {
        throw TLSSetupError(detail: "the trust root PEM cannot be read: \(error)")
      }
      guard !certificates.isEmpty else {
        throw TLSSetupError(detail: "the trust root PEM holds no certificate")
      }
      tls.trustRoots = .certificates(certificates)
    }
    let context: NIOSSLContext
    do {
      context = try NIOSSLContext(configuration: tls)
    } catch {
      throw TLSSetupError(detail: "TLS cannot be set up: \(error)")
    }
    // The name to verify is the configured server name, else the host. A DNS name goes into SNI
    // and must match a DNS entry of the certificate (swift-nio-ssl's check plus
    // ServerNameVerifier, which refuses IP entries for it). An IP address cannot go into SNI;
    // without a name, swift-nio-ssl checks the certificate's IP entries against the peer's
    // address.
    let name = options.serverName ?? host
    self.context = context
    self.serverName = HostAddress.isIPAddress(name) ? nil : name
  }

  /// The handlers that put TLS on a connection, in pipeline order: swift-nio-ssl's client
  /// handler, then, for a DNS name, a ``ServerNameVerifier``. Call on the channel's event loop.
  ///
  /// To upgrade a plaintext connection (STARTTLS), add them at the front of the pipeline, in
  /// this order, so the protocol's codec above them reads decrypted bytes.
  public func makeHandlers() throws -> [any ChannelHandler] {
    var handlers: [any ChannelHandler] = [
      try NIOSSLClientHandler(context: context, serverHostname: serverName)
    ]
    if let serverName {
      handlers.append(ServerNameVerifier(serverName: serverName))
    }
    return handlers
  }

  /// Adds ``makeHandlers()`` at the end of `pipeline`, on the channel's event loop.
  public func addHandlers(to pipeline: ChannelPipeline.SynchronousOperations) throws {
    for handler in try makeHandlers() {
      try pipeline.addHandler(handler)
    }
  }
}
