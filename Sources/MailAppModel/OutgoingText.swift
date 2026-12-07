import Foundation
import MailContent
import MailEngine
import MailModel
import MailProvider

/// What the app says about sending: why an attempt failed, why a message came back, why Send
/// refused a message. Never holds message content beyond the server's reply text.
public enum OutgoingText {
  /// Why an attempt failed or a message came back, in a sentence.
  public static func describe(_ failure: SendFailure) -> String {
    let said = serverSaid(failure.message)
    switch failure.reason {
    case .noAnswer:
      return "The outgoing server could not be reached\(said)."
    case .temporary:
      return "The server refused it for now\(said)."
    case .recipientRefusedForNow:
      return "The server refused \(failure.address ?? "a recipient") for now\(said)."
    case .recipientLimit:
      if let limit = failure.limit {
        return "The server takes at most \(limit) recipients per message\(said)."
      }
      let accepted = failure.acceptedRecipients ?? 0
      return
        "The server accepted only \(accepted) \(accepted == 1 ? "recipient" : "recipients") "
        + "of this message\(said)."
    case .authenticationRejected:
      return "The outgoing server rejected the user name or password\(said)."
    case .recipientRefused:
      return "The server refused the address \(failure.address ?? "of a recipient")\(said)."
    case .tooLarge:
      if let limit = failure.limit {
        return "The message is larger than the \(MessageReader.byteCount(limit)) the server "
          + "accepts\(said)."
      }
      return "The message is larger than the server accepts\(said)."
    case .permanent:
      return "The server refused the message\(said)."
    case .answerLost:
      return "The server's answer was lost after the whole message went out\(said)."
    case .fileMissing:
      return "The message's file is missing or damaged on this Mac\(said)."
    case .takenBack:
      return "It was taken back from the Outbox before it was sent."
    }
  }

  /// What the last look in the account's Sent mailbox found for a message that may have been
  /// sent, in a sentence; `nil` when no look was made. Evidence for the user's answer, never the
  /// answer: a copy found says it most likely went out, none found says only when it was looked
  /// for, as the provider may file it late or not at all.
  public static func sentCopy(_ evidence: SentCopyEvidence?) -> String? {
    switch evidence {
    case nil:
      return nil
    case .found?:
      return "A copy was found in the Sent mailbox, so the message most likely went out."
    case .notFound(let checkedAt)?:
      return "No copy was in the Sent mailbox when last checked, at "
        + "\(checkedAt.formatted(date: .abbreviated, time: .shortened)). That does not mean it "
        + "was not sent: the provider may file it there late, or not at all."
    }
  }

  /// What a message that came back unsent says above its text.
  public static func returnedNotice(_ returned: ReturnedMessage) -> String {
    var parts = ["This message came back unsent.", describe(returned.reason)]
    switch returned.reason.reason {
    case .recipientRefused:
      parts.append("Correct or remove the address, then send it again.")
    case .recipientLimit:
      parts.append("Send it to fewer recipients at a time.")
    case .tooLarge:
      parts.append("Remove attachments, then send it again.")
    case .takenBack:
      parts = ["This message was taken back from the Outbox unsent."]
    default:
      parts.append("Change it if needed, then send it again.")
    }
    return parts.joined(separator: " ")
  }

  /// Why Send refused a message, or why a draft could not be changed.
  public static func composeFailure(_ error: any Error) -> String {
    switch error {
    case let error as ComposeError:
      return error.description
    case let error as MessageWriterError:
      return describe(error)
    case OutgoingMailError.draftChanged:
      return "The draft kept changing while it was being sent. Try again."
    case OutgoingMailError.draftNotFound:
      return "The draft is no longer stored (it was sent or deleted elsewhere)."
    case OutgoingMailError.transitionNotAllowed(_, let state, _):
      return "This cannot be done while the message is \(stateName(state))."
    case OutgoingMailError.outboxEntryNotFound:
      return "The message is no longer in the Outbox."
    case OutgoingMailError.noSentMailbox:
      return "The account has no Sent mailbox: choose one in the account's settings first."
    case OutgoingMailError.sentCopyNotKept:
      return "The Sent copy is no longer kept on this Mac."
    case OutgoingMailError.unsentMail(_, let count):
      return count == 1
        ? "The account has an unsent message in its Outbox."
        : "The account has \(count) unsent messages in its Outbox."
    case OutgoingMailError.draftAttachmentNotFound:
      return "The attachment is no longer part of the draft."
    case OutgoingMailError.endOfDataNotRefused:
      return "The server's answer does not show that the message was refused."
    case OutgoingMailError.outgoingFileOfAnotherAccount(let name):
      return "“\(name)” belongs to the message's other account (it was being attached while the "
        + "message moved). Try again."
    case OutgoingMailError.responseCannotChangeAccount(_, let kind):
      return "\(kind == .forward ? "A forward" : "A reply") cannot change account: it is sent "
        + "from the account it is in."
    default:
      return AddAccountFailure(storing: error).message
    }
  }

  /// What the message writer refused.
  static func describe(_ error: MessageWriterError) -> String {
    switch error {
    case .lineBreakInHeader(let field):
      "The \(field) field holds a line break."
    case .invalidAddress(let field, let address):
      "“\(address)” in \(field) is not an email address."
    case .invalidMessageID(let field, _):
      "The original message's \(field) header is malformed."
    case .invalidMediaType(let type), .invalidCharset(let type),
      .unsupportedAttachmentType(let type):
      "An attachment's type (\(type)) cannot be sent."
    case .dateOutOfRange, .invalidZoneOffset:
      "This Mac's date cannot be written in a message."
    case .headerTooLong(let field):
      "The \(field) field is too long."
    case .attachmentNotAFile, .attachmentUnreadable:
      "An attachment can no longer be read on this Mac. Remove it and attach it again."
    case .fileNotWritten(let code):
      "The message could not be written (error \(code))."
    }
  }

  static func stateName(_ state: OutboxState) -> String {
    switch state {
    case .queued: "waiting to be sent"
    case .waiting: "waiting to be tried again"
    case .sending, .awaitingAnswer: "being sent"
    case .mayHaveBeenSent: "possibly sent"
    case .sentCopyWaiting: "sent"
    }
  }

  private static func serverSaid(_ message: String) -> String {
    let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
    return text.isEmpty ? "" : " (\(text))"
  }
}

extension AddAccountFailure {
  /// The failure of a check of an outgoing server, shown like a failed sign-in to the incoming
  /// one.
  init(_ failure: OutgoingFailure, server: String, hint: String?) {
    switch failure.reason {
    case .authenticationRejected, .credentialsMissing:
      self = .passwordRejected(server: server, hint: hint)
    case .noAnswer(.secureConnectionFailed):
      self = .insecureConnection(server: server, detail: failure.detail)
    case .noAnswer(.cancelled):
      self = .cancelled
    case .noAnswer:
      self = .unreachable(server: server, detail: failure.detail)
    case .refused(temporary: true):
      self = .serverUnavailable(server: server, detail: failure.detail)
    case .notOffered:
      self = .unsupported(server: server, detail: failure.detail)
    default:
      self = .refused(server: server, detail: failure.detail)
    }
  }
}
