import NIO

/**
 Switches a plain connection to TLS once the server has accepted STARTTLS.

 The server's acceptance is the last thing it may send in plain text. This handler
 sits in front of the protocol's decoder while the STARTTLS command runs and passes
 the received bytes on one line at a time. The line on which the command succeeds
 is the acceptance, and TLS is installed in that same step of the event loop, so
 nothing received later can be read as plain text. If bytes were received behind
 that line, TLS is not installed and `result` is the error: a line that is not
 complete yet counts too, which only the raw bytes show.

 A decoder may take an earlier line as the acceptance only after it has read more.
 What it holds then is out of reach here, so `installTLS` must not let such a
 decoder read the encrypted session.

 Used for IMAP (RFC 3501, 6.2.1) and SMTP (RFC 3207, 4) alike.
 */
final class StartTLSSwitch: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias InboundOut = ByteBuffer

    private let eventLoop: EventLoop
    private let installTLS: () throws -> Void

    // Read and written on `eventLoop` only.
    private var isAccepted = false
    private var unread = ByteBuffer()
    private var outcome: Result<Void, Error> = .failure(ChannelError.ioOnClosedChannel)

    /// - Parameter installTLS: Puts TLS at the front of the pipeline, with nothing behind it
    ///   that still holds plain text; runs on `eventLoop`.
    init(eventLoop: EventLoop, installTLS: @escaping () throws -> Void) {
        self.eventLoop = eventLoop
        self.installTLS = installTLS
    }

    /// Takes the success of the STARTTLS command, whose promise belongs to
    /// `eventLoop`, as the server's acceptance.
    func observe(_ command: EventLoopFuture<Bool>) {
        command.whenSuccess { self.isAccepted = $0 }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        // Only a refused switch is still here once STARTTLS is accepted: the
        // connection is about to be closed, and nothing more is read from it.
        guard !isAccepted else { return }

        unread.writeImmutableBuffer(unwrapInboundIn(data))
        while let line = unread.readLineOrPart() {
            context.fireChannelRead(wrapInboundOut(line))
            guard isAccepted else { continue }

            if unread.readableBytes > 0 {
                outcome = .failure(StartTLSTrailingDataError())
            } else {
                outcome = Result { try installTLS() }
            }
            if case .success = outcome {
                context.pipeline.syncOperations.removeHandler(context: context, promise: nil)
            }
            return
        }
    }

    /// Returns once TLS is installed. Throws `StartTLSTrailingDataError`, the error of
    /// `installTLS`, or `ChannelError.ioOnClosedChannel` if the acceptance was never read.
    func result() async throws {
        try await eventLoop.submit { try self.outcome.get() }.get()
    }
}

/// The server sent more plain text behind its acceptance of STARTTLS.
struct StartTLSTrailingDataError: Error, CustomStringConvertible {
    let description = "Server sent data after the STARTTLS response and before the TLS handshake"
}

private extension ByteBuffer {
    /// The bytes up to and including the next line ending, or all of them if there is
    /// none. The IMAP parser ends a line on CR LF, on LF and on CR alone, so each of
    /// them ends a line here. A CR at the very end stays unread until the next bytes
    /// show whether its LF follows.
    mutating func readLineOrPart() -> ByteBuffer? {
        let view = readableBytesView
        var length = view.count
        if let ending = view.firstIndex(where: { $0 == 0x0D || $0 == 0x0A }) {
            length = ending - view.startIndex
            let rest = view[ending...]
            if rest.starts(with: [0x0D, 0x0A]) {
                length += 2
            } else if rest.count > 1 || rest.first == 0x0A {
                length += 1
            }
        }
        return length > 0 ? readSlice(length: length) : nil
    }
}
