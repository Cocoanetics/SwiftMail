// CommandHandler.swift
// Protocol for command-specific IMAP handlers

import Foundation
import Logging
@preconcurrency import NIOIMAP
import NIOIMAPCore
import NIO

/// Protocol for command-specific IMAP handlers
/// These handlers are added to the pipeline when a command is sent and removed when the response is received
protocol CommandHandler: ChannelInboundHandler where InboundIn == Response {
    /// The tag associated with this command (optional)
    var commandTag: String? { get }

    /// Whether this handler has completed processing
    var isCompleted: Bool { get }

    /// Handle the completion of this command
    /// - Parameter context: The channel handler context
    func handleCompletion(context: ChannelHandlerContext)
}

/// Base implementation of CommandHandler with common functionality
class BaseIMAPCommandHandler<ResultType: Sendable>: CommandHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = Response
    typealias InboundOut = Response

    /// The tag associated with this command (optional)
    let commandTag: String?

    /// Whether this handler has completed processing
    private(set) var isCompleted: Bool {
        get { lock.withLock { completed } }
        set { lock.withLock { completed = newValue } }
    }
    private var completed = false

    /// Lock for thread-safe access to mutable properties
    let lock = NSRecursiveLock()

    /// Logger for command operations
    let logger = Logger(label: "com.swiftmail.imap.command")

    /// Buffer for logging during command processing
    var logBuffer: [String] = []

    /// Promise for the command result
    let promise: EventLoopPromise<ResultType>
    /// Installed before pipeline insertion. Lifetime invalidation and protocol
    /// completion must contend for the same result cell.
    var settlement: ((Result<ResultType, Error>) -> Void)?

    /// Untagged responses received so far. A command cancelled from outside is over before the
    /// event loop has removed its handler, so the connection reads them while more may arrive.
    var untaggedResponses: [Response] { lock.withLock { collectedResponses } }
    private var collectedResponses: [Response] = []

    /// Initialize a new command handler
    /// - Parameters:
    ///   - commandTag: The tag associated with this command
    ///   - promise: The promise to fulfill when the command completes
    init(commandTag: String, promise: EventLoopPromise<ResultType>) {
        self.commandTag = commandTag
        self.promise = promise
    }

    /// Handle the completion of this command
    /// - Parameter context: The channel handler context
    func handleCompletion(context: ChannelHandlerContext) {
        lock.withLock {
            isCompleted = true
        }

        // Remove this handler from the pipeline
        context.pipeline.removeHandler(self, promise: nil)
    }

    /// Succeed the promise with a result
    /// - Parameter result: The result to succeed with
    func succeedWithResult(_ result: ResultType) {
        let shouldSucceed = lock.withLock { () -> Bool in
            if isCompleted {
                return false
            }
            isCompleted = true
            return true
        }
        guard shouldSucceed else { return }
        if let settlement { settlement(.success(result)) } else { promise.succeed(result) }
    }

    /// Fail the promise with an error
    /// - Parameter error: The error to fail with
    func failWithError(_ error: Error) {
        let shouldFail = lock.withLock { () -> Bool in
            if isCompleted {
                return false
            }
            isCompleted = true
            return true
        }
        guard shouldFail else { return }
        if let settlement { settlement(.failure(error)) } else { promise.fail(error) }
    }

    /// Route an outbound write failure through the same settlement authority as
    /// protocol completion and lifetime invalidation.
    func failWhenWriteFails(_ future: EventLoopFuture<Void>) {
        future.whenFailure { [self] error in
            failWithError(error)
        }
    }

    /// Process an incoming response
    /// - Parameter response: The response to process
    /// - Returns: Whether the response was handled by this handler
    func processResponse(_ response: Response) -> Bool {

        // If commandTag is nil, we're only interested in untagged responses
        if commandTag == nil {
            return handleUntaggedResponse(response)
        }

        // Check if this is a tagged response that matches our command tag
        if case .tagged(let taggedResponse) = response, String(taggedResponse.tag) == commandTag {
            // Check the response status
            if case .ok = taggedResponse.state {
                // Subclasses should override handleTaggedOKResponse to handle the OK response
                handleTaggedOKResponse(taggedResponse)
            } else {
                // Failed response, fail the promise with an error
                handleTaggedErrorResponse(taggedResponse)
            }
            return true
        }

        // Not our tagged response, see if subclasses want to handle untagged responses
        let handled = handleUntaggedResponse(response)
        return handled
    }

    /// Handle a tagged OK response
    /// Subclasses should override this method to handle successful responses
    /// - Parameter response: The tagged response
    func handleTaggedOKResponse(_ response: TaggedResponse) {
        // Check for client bug warnings in the response
        if case .ok(let responseText) = response.state {
            if let code = responseText.code {
                // Check for CLIENTBUG response code
                if case .clientBug = code {
                    logger.warning("CLIENTBUG warning: \(responseText.text)")
                }
            }
        }

        // Default implementation succeeds with Void for handlers that don't need a result.
        // Subclasses must override for non-Void result types; the runtime conditional
        // cast handles the Void case without resorting to `as!`.
        if let voidResult = () as Any as? ResultType {
            succeedWithResult(voidResult)
        }
    }

    /// Handle a tagged error response
    /// Subclasses can override this method to handle error responses differently
    /// - Parameter response: The tagged response
    func handleTaggedErrorResponse(_ response: TaggedResponse) {
        // Default implementation fails with a generic error
        failWithError(IMAPError.commandFailed(String(describing: response.state)))
    }

    /// Handle an untagged response
    /// Subclasses should override this method to handle untagged responses
    /// - Parameter response: The untagged response
    /// - Returns: Whether the response was handled by this handler
    func handleUntaggedResponse(_ response: Response) -> Bool {
        // Collect all untagged responses for later inspection
        lock.withLock { collectedResponses.append(response) }

        // Check for BYE responses which can come at any time and terminate the connection
        if case .untagged(let payload) = response,
           case .conditionalState(let status) = payload,
           case .bye(let text) = status {
            // Fail the current command - executeCommand will handle disconnection
            failWithError(IMAPError.connectionFailed("Server terminated connection: \(text.text)"))
            return true
        }

        // Check for FATAL responses which also terminate the connection
        if case .fatal(let text) = response {
            // Fail the current command - executeCommand will handle disconnection
            failWithError(IMAPError.connectionFailed("Server fatal error: \(text.text)"))
            return true
        }

        // Default implementation doesn't handle other untagged responses
        return false
    }

    /// Channel read method from ChannelInboundHandler
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let response = unwrapInboundIn(data)

        // Process the response (which will buffer it for logging)
        let handled = processResponse(response)

        // If this was our tagged response, handle completion
        if handled {
            handleCompletion(context: context)
        }

        // Always forward the response to the next handler
        context.fireChannelRead(data)
    }
    /// Channel inactive method from ChannelInboundHandler
    func channelInactive(context: ChannelHandlerContext) {
        let shouldFail = lock.withLock { !isCompleted }
        if shouldFail {
            failWithError(IMAPError.connectionFailed("Connection closed before command completed"))
            handleCompletion(context: context)
        }

        context.fireChannelInactive()
    }

    /// Error caught method from ChannelInboundHandler
    func errorCaught(context: ChannelHandlerContext, error: Error) {
        // Handle the error
        handleError(error)

        // Forward the error to the next handler
        context.fireErrorCaught(error)
    }

    /// Handle an error
    /// This method should be overridden by subclasses
    func handleError(_ error: Error) {
        // Fail the promise with the error
        failWithError(error)
    }
}

private extension NSRecursiveLock {
    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}
