import Foundation

/// The MIME structure of a message (its BODYSTRUCTURE), in a provider-neutral form.
///
/// ``MessageHeader/bodyStructure`` holds it as an opaque blob: ``encoded()`` writes it
/// as UTF-8 JSON with sorted keys, wrapped as `{"v":1,"root":{...}}` so the format can change
/// later; ``init(encoded:)`` reads it back. Absent fields are left out of the JSON.
public struct MIMEStructure: Codable, Sendable, Hashable {
  /// The format version written by ``encoded()``.
  public static let formatVersion = 1

  /// The root part.
  public var root: MIMEPart

  /// Wraps a root part.
  public init(root: MIMEPart) {
    self.root = root
  }

  /// Reads a blob written by ``encoded()``; `nil` when it is not one.
  public init?(encoded data: Data) {
    guard let envelope = try? JSONDecoder().decode(Envelope.self, from: data),
      envelope.v == Self.formatVersion
    else { return nil }
    self.root = envelope.root
  }

  /// The blob stored in ``MessageHeader/bodyStructure``.
  public func encoded() -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    // Encoding plain strings and integers cannot fail.
    return (try? encoder.encode(Envelope(v: Self.formatVersion, root: root))) ?? Data()
  }

  private struct Envelope: Codable {
    var v: Int
    var root: MIMEPart
  }
}

/// One MIME part. Multipart parts have ``parts``; a `message/rfc822` part has its embedded
/// message's root as its only element of ``parts``.
public struct MIMEPart: Codable, Sendable, Hashable {
  /// The media type in lower case, for example `text`.
  public var type: String
  /// The media subtype in lower case, for example `plain`.
  public var subtype: String
  /// Content-Type parameters in server order, names in lower case (for example `charset`).
  public var parameters: [Parameter]?
  /// Content-ID.
  public var id: String?
  /// Content-Description.
  public var description: String?
  /// Content-Transfer-Encoding in lower case (for example `base64`).
  public var encoding: String?
  /// The size of the encoded part in bytes (not for multipart parts).
  public var size: Int?
  /// The number of lines of a text or message part.
  public var lines: Int?
  /// The Content-MD5 value.
  public var md5: String?
  /// The disposition in lower case (`inline`, `attachment`).
  public var disposition: String?
  /// Content-Disposition parameters, names in lower case (for example `filename`).
  public var dispositionParameters: [Parameter]?
  /// Content-Language values.
  public var languages: [String]?
  /// Content-Location.
  public var location: String?
  /// Sub-parts: the parts of a multipart, or the root of an embedded message.
  public var parts: [MIMEPart]?

  /// A name and value pair.
  public struct Parameter: Codable, Sendable, Hashable {
    /// The name in lower case.
    public var name: String
    /// The value as the server sent it.
    public var value: String

    /// Creates a parameter.
    public init(name: String, value: String) {
      self.name = name
      self.value = value
    }
  }

  /// Creates a part with the given media type and no other fields.
  public init(type: String, subtype: String) {
    self.type = type
    self.subtype = subtype
  }
}
