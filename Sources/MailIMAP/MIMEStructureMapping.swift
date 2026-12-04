import MailModel
import NIOIMAP

extension MIMEPart {
  /// Maps swift-nio-imap's body structure.
  init(_ body: BodyStructure) {
    let mediaType = body.mediaType
    self.init(
      type: String(mediaType.topLevel).lowercased(), subtype: String(mediaType.sub).lowercased())
    switch body {
    case .singlepart(let single):
      parameters = Self.parameters(single.fields.parameters.elements)
      id = single.fields.id
      description = single.fields.contentDescription
      encoding = single.fields.encoding.map { String($0).lowercased() }
      size = single.fields.octetCount
      switch single.kind {
      case .basic: break
      case .text(let text): lines = text.lineCount
      case .message(let message):
        lines = message.lineCount
        parts = [MIMEPart(message.body)]
      }
      if let ext = single.extension {
        md5 = ext.digest
        apply(ext.dispositionAndLanguage)
      }
    case .multipart(let multi):
      parts = multi.parts.map(MIMEPart.init)
      if let ext = multi.extension {
        parameters = Self.parameters(ext.parameters.elements)
        apply(ext.dispositionAndLanguage)
      }
    }
  }

  private mutating func apply(_ value: BodyStructure.DispositionAndLanguage?) {
    guard let value else { return }
    if let disposition = value.disposition {
      self.disposition = disposition.kind.rawValue.lowercased()
      dispositionParameters = Self.parameters(disposition.parameters.elements)
    }
    if let language = value.language {
      languages = language.languages.isEmpty ? nil : language.languages
      location = language.location?.location
    }
  }

  private static func parameters(
    _ pairs: some Collection<(key: String, value: String)>
  ) -> [Parameter]? {
    pairs.isEmpty ? nil : pairs.map { Parameter(name: $0.key.lowercased(), value: $0.value) }
  }
}
