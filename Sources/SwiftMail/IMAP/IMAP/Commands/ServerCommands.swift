// ServerCommands.swift
// Commands related to IMAP server operations

import Foundation
import NIO
import NIOIMAP

/// Command for retrieving server capabilities
struct CapabilityCommand: IMAPTaggedCommand {
    typealias ResultType = [Capability]
    typealias HandlerType = CapabilityHandler

    /// `false` for the request that follows STARTTLS, which belongs to the connection just
    /// upgraded. The one sent when the greeting lists no capabilities keeps the default.
    var reopensClosedConnection = true

    /// Convert to an IMAP tagged command
    /// - Parameter tag: The command tag
    /// - Returns: A TaggedCommand ready to be sent to the server
    func toTaggedCommand(tag: String) -> TaggedCommand {
        return TaggedCommand(tag: tag, command: .capability)
    }
}

/// Command for copying messages from one mailbox to another
struct CopyCommand<T: MessageIdentifier>: IMAPTaggedCommand {
    typealias ResultType = CopyUID?
    typealias HandlerType = CopyHandler

    /// The set of message identifiers to copy
    let identifierSet: MessageIdentifierSet<T>

    /// The destination mailbox name
    let destinationMailbox: String

    /// Validate the command before execution
    func validate() throws {
        guard !identifierSet.isEmpty else {
            throw IMAPError.emptyIdentifierSet
        }
    }

    /// RFC 4315 forbids COPYUID from naming source UIDs outside the UID command's set.
    func validate(copyUID: CopyUID?) throws -> CopyUID? {
        guard let copyUID,
              let reason = copyUID.sourceValidationFailure(for: identifierSet)
        else {
            return copyUID
        }
        throw IMAPError.malformedCopyUIDAfterTaggedOK(reason)
    }

    /// Convert to an IMAP tagged command
    /// - Parameter tag: The command tag
    /// - Returns: A TaggedCommand ready to be sent to the server
    func toTaggedCommand(tag: String) -> TaggedCommand {
        let mailbox = MailboxName(ByteBuffer(string: destinationMailbox))

        if T.self == UID.self {
            return TaggedCommand(tag: tag, command: .uidCopy(.set(identifierSet.toNIOSet()), mailbox))
        } else {
            return TaggedCommand(tag: tag, command: .copy(.set(identifierSet.toNIOSet()), mailbox))
        }
    }
}

/// Command for storing flags on messages
struct StoreCommand<T: MessageIdentifier>: IMAPTaggedCommand {
    typealias ResultType = Void
    typealias HandlerType = StoreHandler

    /// The set of message identifiers to update
    let identifierSet: MessageIdentifierSet<T>

    /// The data to store
    let data: StoreData

    /// Validate the command before execution
    func validate() throws {
        guard !identifierSet.isEmpty else {
            throw IMAPError.emptyIdentifierSet
        }
    }

    /// Convert to an IMAP tagged command
    /// - Parameter tag: The command tag
    /// - Returns: A TaggedCommand ready to be sent to the server
    func toTaggedCommand(tag: String) -> TaggedCommand {
        if T.self == UID.self {
            return TaggedCommand(tag: tag, command: .uidStore(.set(identifierSet.toNIOSet()), [], data.toNIO()))
        } else {
            return TaggedCommand(tag: tag, command: .store(.set(identifierSet.toNIOSet()), [], data.toNIO()))
        }
    }
}

/// Command for expunging deleted messages
struct ExpungeCommand: IMAPTaggedCommand {
    typealias ResultType = Void
    typealias HandlerType = ExpungeHandler

    /// Convert to an IMAP tagged command
    /// - Parameter tag: The command tag
    /// - Returns: A TaggedCommand ready to be sent to the server
    func toTaggedCommand(tag: String) -> TaggedCommand {
        return TaggedCommand(tag: tag, command: .expunge)
    }
}

/// Command for expunging specific deleted messages by UID.
struct UIDExpungeCommand: IMAPTaggedCommand {
    typealias ResultType = Void
    typealias HandlerType = ExpungeHandler

    let identifierSet: UIDSet

    func validate() throws {
        guard !identifierSet.isEmpty else {
            throw IMAPError.emptyIdentifierSet
        }
    }

    func toTaggedCommand(tag: String) -> TaggedCommand {
        TaggedCommand(tag: tag, command: .uidExpunge(.set(identifierSet.toNIOSet())))
    }
}
