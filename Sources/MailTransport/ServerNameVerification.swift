import NIOCore
import NIOSSL
import NIOTLS
import SwiftASN1

/// Checks, after the TLS handshake and before any application byte is passed on, that the
/// server's certificate carries the DNS name the client asked for.
///
/// swift-nio-ssl already validates the chain and the name, but its name check also accepts a
/// certificate whose IP-address entry equals the peer's address, whatever name was asked for. A
/// client connecting to `mail.example.com` would then accept a publicly trusted certificate issued
/// for the IP address of whoever answered (DNS spoofing). This handler closes that gap: when the
/// name to verify is a DNS name, a matching DNS entry in the certificate's subjectAltName is
/// required and IP entries do not count. It runs in addition to swift-nio-ssl's checks, never
/// instead of them. (When the client connects by IP address, swift-nio-ssl's IP check is the right
/// one and this handler is not installed.)
public final class ServerNameVerifier: ChannelInboundHandler {
  public typealias InboundIn = ByteBuffer
  public typealias InboundOut = ByteBuffer

  /// Thrown into the pipeline when the certificate does not carry the name; protocol clients
  /// report it as a failed TLS handshake.
  public struct Mismatch: Error, CustomStringConvertible {
    public var description: String
  }

  private let serverName: String
  private var verified = false

  init(serverName: String) {
    self.serverName = serverName
  }

  public func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
    if let event = event as? TLSUserEvent, case .handshakeCompleted = event {
      do {
        try verify(context)
        verified = true
      } catch {
        context.fireErrorCaught(error)
        context.close(promise: nil)
        return
      }
    }
    context.fireUserInboundEventTriggered(event)
  }

  public func channelRead(context: ChannelHandlerContext, data: NIOAny) {
    // swift-nio-ssl reports the completed handshake before it passes on any application data;
    // anything earlier is refused rather than trusted.
    guard verified else {
      context.fireErrorCaught(
        Mismatch(description: "data arrived before the certificate was checked"))
      context.close(promise: nil)
      return
    }
    context.fireChannelRead(data)
  }

  private func verify(_ context: ChannelHandlerContext) throws {
    guard let certificate = try context.pipeline.syncOperations.nioSSL_peerCertificate() else {
      throw Mismatch(description: "the server sent no certificate")
    }
    let names = try CertificateNames(der: certificate.toDERBytes())
    guard
      names.dnsNames.contains(where: { CertificateNames.matches(pattern: $0, name: serverName) })
    else {
      throw Mismatch(
        description:
          "the certificate does not carry the DNS name \(serverName) (it names "
          + "\(names.dnsNames.isEmpty ? "no DNS names" : names.dnsNames.joined(separator: ", ")))")
    }
  }
}

/// The DNS names in a certificate's subjectAltName extension, read with swift-asn1's DER parser.
struct CertificateNames {
  /// `dNSName` entries, as written in the certificate.
  var dnsNames: [String] = []

  /// Parses an X.509 certificate (DER). A certificate without the extension has no names.
  init(der: [UInt8]) throws {
    // Certificate ::= SEQUENCE { tbsCertificate, signatureAlgorithm, signature }
    // TBSCertificate ::= SEQUENCE { ..., extensions [3] EXPLICIT SEQUENCE OF Extension }
    let certificate = try DER.parse(der)
    guard case .constructed(let top) = certificate.content,
      let tbs = top.first(where: { _ in true }),
      case .constructed(let fields) = tbs.content
    else { throw ServerNameVerifier.Mismatch(description: "the certificate cannot be read") }
    for field in fields
    where field.identifier.tagClass == .contextSpecific && field.identifier.tagNumber == 3 {
      guard case .constructed(let wrapper) = field.content,
        let list = wrapper.first(where: { _ in true }),
        case .constructed(let extensions) = list.content
      else { continue }
      for item in extensions {
        // Extension ::= SEQUENCE { extnID OBJECT IDENTIFIER, critical BOOLEAN DEFAULT FALSE,
        //                          extnValue OCTET STRING }
        guard case .constructed(let parts) = item.content else { continue }
        let nodes = Array(parts)
        guard let first = nodes.first, let last = nodes.last, nodes.count >= 2,
          let oid = try? ASN1ObjectIdentifier(derEncoded: first),
          oid == [2, 5, 29, 17],
          case .primitive(let value) = last.content
        else { continue }
        dnsNames += try Self.dnsNames(inGeneralNames: Array(value))
      }
    }
  }

  /// GeneralNames ::= SEQUENCE OF GeneralName; dNSName is `[2] IMPLICIT IA5String`.
  private static func dnsNames(inGeneralNames der: [UInt8]) throws -> [String] {
    let names = try DER.parse(der)
    guard case .constructed(let entries) = names.content else { return [] }
    var result: [String] = []
    for entry in entries
    where entry.identifier.tagClass == .contextSpecific && entry.identifier.tagNumber == 2 {
      if case .primitive(let bytes) = entry.content {
        result.append(String(decoding: bytes, as: UTF8.self))
      }
    }
    return result
  }

  /// Whether a certificate name matches the name the client asked for (RFC 6125): equal ignoring
  /// ASCII case and a trailing dot, or a `*.` wildcard standing for exactly one whole leftmost
  /// label (`*.example.com` matches `mail.example.com`, not `example.com` or `a.b.example.com`).
  /// Partial-label wildcards such as `m*.example.com` are not accepted.
  static func matches(pattern: String, name: String) -> Bool {
    let pattern = normalized(pattern)
    let name = normalized(name)
    guard !pattern.isEmpty, !name.isEmpty else { return false }
    if !pattern.contains("*") { return pattern == name }
    guard pattern.hasPrefix("*."), !pattern.dropFirst(2).contains("*") else { return false }
    let suffix = pattern.dropFirst(1)  // ".example.com"
    // At least two labels after the wildcard, so `*.com` matches nothing.
    guard suffix.dropFirst().contains(".") else { return false }
    guard name.hasSuffix(suffix) else { return false }
    let label = name.dropLast(suffix.count)
    return !label.isEmpty && !label.contains(".")
  }

  private static func normalized(_ name: String) -> String {
    var text = name.lowercased()
    if text.hasSuffix(".") { text.removeLast() }
    return text
  }
}
