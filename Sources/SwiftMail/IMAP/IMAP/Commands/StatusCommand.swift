import Foundation
import NIO
import NIOIMAP

/// Command to get status information about a mailbox without selecting it
struct StatusCommand: IMAPTaggedCommand {
    typealias ResultType = NIOIMAPCore.MailboxStatus
    typealias HandlerType = StatusHandler

    let mailboxName: String
    let attributes: [NIOIMAPCore.MailboxAttribute]
    let timeoutSeconds: Int = 30

    init(mailboxName: String, attributes: [NIOIMAPCore.MailboxAttribute]) {
        self.mailboxName = mailboxName
        self.attributes = attributes
    }

    func validate() throws {
        guard !mailboxName.isEmpty else {
            throw IMAPError.invalidArgument("Mailbox name cannot be empty")
        }
        guard !attributes.isEmpty else {
            throw IMAPError.invalidArgument("At least one attribute must be requested")
        }
    }

    func makeHandler(commandTag: String, promise: EventLoopPromise<NIOIMAPCore.MailboxStatus>) -> StatusHandler {
        StatusHandler(commandTag: commandTag, promise: promise, mailbox: requestedMailbox)
    }

    func toTaggedCommand(tag: String) -> TaggedCommand {
        return TaggedCommand(tag: tag, command: .status(requestedMailbox, attributes))
    }

    /// The mailbox name as sent, which the reply's `* STATUS` line must name.
    private var requestedMailbox: MailboxName {
        MailboxName(ByteBuffer(string: mailboxName))
    }
}
