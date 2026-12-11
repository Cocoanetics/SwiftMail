import Foundation
import Logging
import NIOIMAP
import NIOIMAPCore
import NIO
import NIOConcurrencyHelpers

/// Handler for IMAP STATUS command
///
/// Untagged `* STATUS` lines carry no tag, so a line for another mailbox (an
/// unsolicited STATUS, RFC 5465 NOTIFY, or a non-conforming server) can arrive
/// while this command is in flight. Only the line that names the mailbox this
/// command asked about is taken, and a reply with no such line fails the command
/// instead of returning an empty status. A handler built without a mailbox takes
/// any line and, with none, succeeds with an empty status as it always has.
final class StatusHandler: BaseIMAPCommandHandler<NIOIMAPCore.MailboxStatus>, IMAPCommandHandler, @unchecked Sendable {
    /// The type of result this handler produces
    typealias ResultType = NIOIMAPCore.MailboxStatus

    /// The mailbox the command asked about; nil when the handler was built
    /// without one, which takes any `* STATUS` line.
    private let requestedMailbox: MailboxName?

    /// The status of the requested mailbox, once its line has arrived
    private var mailboxInfo: NIOIMAPCore.MailboxStatus?

    /// Initialize a new status handler
    /// - Parameters:
    ///   - commandTag: The tag associated with this command
    ///   - promise: The promise to fulfill when the status completes
    override convenience init(commandTag: String, promise: EventLoopPromise<NIOIMAPCore.MailboxStatus>) {
        self.init(commandTag: commandTag, promise: promise, mailbox: nil)
    }

    /// Initialize a status handler for one mailbox
    /// - Parameters:
    ///   - commandTag: The tag associated with this command
    ///   - promise: The promise to fulfill when the status completes
    ///   - mailbox: The mailbox name the STATUS command sent
    init(commandTag: String, promise: EventLoopPromise<NIOIMAPCore.MailboxStatus>, mailbox: MailboxName?) {
        self.requestedMailbox = mailbox
        super.init(commandTag: commandTag, promise: promise)
    }

    /// Handle a tagged OK response by succeeding the promise with the mailbox info
    /// - Parameter response: The tagged response
    override func handleTaggedOKResponse(_ response: TaggedResponse) {
        // Call super to handle CLIENTBUG warnings
        super.handleTaggedOKResponse(response)

        if let status = lock.withLock({ mailboxInfo }) {
            succeedWithResult(status)
            return
        }
        guard let requestedMailbox else {
            // Built without a mailbox (the generic initializer): an empty status, as before.
            succeedWithResult(NIOIMAPCore.MailboxStatus())
            return
        }
        let name = String(buffer: ByteBuffer(bytes: requestedMailbox.bytes))
        failWithError(IMAPError.commandFailed("STATUS reply had no status line for \(name)"))
    }

    /// Handle a tagged error response
    /// - Parameter response: The tagged response
    override func handleTaggedErrorResponse(_ response: TaggedResponse) {
        failWithError(IMAPError.commandFailed("STATUS command failed: \(String(describing: response.state))"))
    }

    /// Handle untagged responses to extract mailbox information
    /// - Parameter response: The response to process
    /// - Returns: Whether the response was handled by this handler
    override func handleUntaggedResponse(_ response: Response) -> Bool {
        // Take only the line for the requested mailbox. `MailboxName` compares
        // INBOX case-insensitively (RFC 3501 section 5.1), as the server may.
        if case .untagged(.mailboxData(.status(let name, let statusData))) = response,
           requestedMailbox == nil || name == requestedMailbox {
            lock.withLock {
                mailboxInfo = statusData
            }
        }

        // We've processed the untagged response, but we're not done yet
        return false
    }
}
