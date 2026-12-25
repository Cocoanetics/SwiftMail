import Foundation
import NIOCore

/**
 Command to initiate TLS/SSL encryption on the connection
 */
struct StartTLSCommand: SMTPCommand {
    /// The result type is a simple success Boolean
    typealias ResultType = Bool

    /// The handler type that will process responses for this command
    typealias HandlerType = StartTLSHandler

    /// Fallback timeout in seconds; `SMTPServer` waits for `SMTPConnectionTimeouts.startTLSResponse` instead
    let timeoutSeconds: Int = 10

    /// Installs TLS as soon as this command succeeds
    let tlsSwitch: StartTLSSwitch

    /**
     Convert the command to a string that can be sent to the server
     */
    func toCommandString() -> String {
        return "STARTTLS"
    }

    func makeHandler(commandTag: String?, promise: EventLoopPromise<Bool>) -> StartTLSHandler {
        tlsSwitch.observe(promise.futureResult)
        return StartTLSHandler(commandTag: commandTag, promise: promise)
    }
}
