import Foundation
import NIO
import NIOIMAP

/// Command for upgrading an existing IMAP connection to TLS.
struct IMAPStartTLSCommand: IMAPTaggedCommand {
    typealias ResultType = Bool
    typealias HandlerType = IMAPStartTLSHandler

    /// Installs TLS as soon as this command succeeds.
    let tlsSwitch: StartTLSSwitch

    /// It upgrades the connection being opened, not another one.
    var reopensClosedConnection: Bool { false }

    func toTaggedCommand(tag: String) -> TaggedCommand {
        TaggedCommand(tag: tag, command: .startTLS)
    }

    func makeHandler(commandTag: String, promise: EventLoopPromise<Bool>) -> IMAPStartTLSHandler {
        tlsSwitch.observe(promise.futureResult)
        return IMAPStartTLSHandler(commandTag: commandTag, promise: promise)
    }
}
