import NIO
import NIOEmbedded
import NIOIMAP
import NIOIMAPCore
import NIOSSL
import Testing
@testable import SwiftMail

/// Where the plain part of a connection ends and the TLS part begins.
///
/// Every case runs the real upgrade over an in-memory channel against a peer that
/// completes a real TLS handshake, so a connection that is let through is a working one.
@Suite(.serialized, .timeLimit(.minutes(1)))
struct IMAPStartTLSSwitchTests {
    static let trailingData = "Server sent data after the STARTTLS response and before the TLS handshake"
    /// A fatal TLS alert record with the description protocol_version (70).
    static let protocolVersionAlert = "\u{15}\u{3}\u{3}\u{0}\u{2}\u{2}\u{46}"

    // MARK: - Nothing may follow the server's OK

    @Test(arguments: [
        "* 7 EXISTS\r\n",
        "* 7 EXI",
        "\r\n",
        "A002 OK done\r\n",
        "A001 OK again\r\n"
    ], [MailTransportSecurity.startTLS, .automatic])
    func dataBehindTheAcceptanceEndsTheConnection(
        _ extra: String, security: MailTransportSecurity
    ) async throws {
        try await withPeer(security: security) { peer in
            try await peer.send("A001 OK begin TLS\r\n" + extra)
            let error = await peer.finishConnecting()
            #expect(connectionFailure(error) == Self.trailingData, "\(String(describing: error))")
            #expect(!peer.channel.isActive)
            #expect(peer.connection.drainBufferedEvents().isEmpty)
            // Nothing went out after STARTTLS: no TLS bytes and no command in plain text.
            #expect(peer.sentAfterUpgrade.isEmpty, "\(peer.sentAfterUpgrade)")
        }
    }

    /// The IMAP parser takes a lone carriage return as the end of a line, so the OK
    /// can end in the middle of what reads as one line up to the line feed.
    @Test(arguments: [
        ["A001 OK begin TLS\r* 7 EXISTS\r\n"],
        ["A001 OK begin TLS\r* 7 EXISTS\n"],
        ["A001 OK begin TLS\r* 7 EXI"],
        ["A001 OK begin TLS\rA002 OK done"],
        ["A001 OK begin TLS\r\r\n"],
        ["A001 OK begin TLS\n\r"],
        ["A001 OK begin TLS\r", "* 7 EXI"]
    ])
    func dataBehindALoneCarriageReturnEndsTheConnection(_ packets: [String]) async throws {
        try await withPeer { peer in
            for packet in packets { try await peer.send(packet) }
            let error = await peer.finishConnecting()
            #expect(connectionFailure(error) == Self.trailingData, "\(String(describing: error))")
            #expect(!peer.channel.isActive)
            #expect(peer.sentAfterUpgrade.isEmpty, "\(peer.sentAfterUpgrade)")
        }
    }

    /// TLS is in place in the step that reads the OK, so a packet right behind it is
    /// read as TLS, which it is not. Nothing but the ClientHello has gone out.
    @Test(arguments: ["* 7 EXISTS\r\n", "* 7 EXI"])
    func dataInThePacketBehindTheAcceptanceFailsTheHandshake(_ extra: String) async throws {
        try await withPeer { peer in
            try await peer.sendInOneStep(["A001 OK begin TLS\r\n", extra])
            let error = await peer.finishConnecting()
            expectHandshakeFailure(error, "WRONG_VERSION_NUMBER")
            #expect(!peer.channel.isActive)
            #expect(peer.connection.drainBufferedEvents().isEmpty)
            #expect(peer.commandsOverTLS.isEmpty)
            #expect(!peer.sentAfterUpgrade.contains { $0.contains("CAPABILITY") }, "\(peer.sentAfterUpgrade)")
        }
    }

    /// The server refuses the handshake with a TLS alert before the handler of the command
    /// that follows the upgrade is there to see it: before that command, or as it starts.
    @Test(arguments: [false, true])
    func alertBeforeTheNextCommandListensReportsTheHandshakeError(asItStarts: Bool) async throws {
        try await withPeer { peer in
            let channel = peer.channel
            if asItStarts {
                peer.connection.handlerPromiseCreatedForTesting = {
                    channel.eventLoop.execute {
                        channel.pipeline.fireChannelRead(ByteBuffer(string: Self.protocolVersionAlert))
                    }
                }
            }
            try await peer.sendInOneStep(["A001 OK begin TLS\r\n"] + (asItStarts ? [] : [Self.protocolVersionAlert]))
            let error = await peer.finishConnecting()
            expectHandshakeFailure(error, "TLSV1_ALERT_PROTOCOL_VERSION")
            #expect(!channel.isActive)
            #expect(peer.commandsOverTLS.isEmpty)
        }
    }

    /// Running out of time closes the connection during the handshake: still a timeout.
    @Test
    func unansweredHandshakeReportsTheTimeout() async throws {
        try await withPeer { peer in
            try await peer.send("A001 OK begin TLS\r\n")
            let error = await peer.finishConnecting(answering: false)
            guard case .timeout? = error as? IMAPError else {
                Issue.record("\(String(describing: error))")
                return
            }
            #expect(!peer.channel.isActive)
        }
    }

    /// The attempt fails: it doesn't open another connection inside itself.
    @Test
    func connectionClosedWithTheAcceptanceFailsTheAttempt() async throws {
        try await withPeer { peer in
            try await peer.sendInOneStep(["A001 OK begin TLS\r\n"], thenClose: true)
            let error = await peer.finishConnecting()
            expectHandshakeFailure(error, "EOF")
            #expect(!peer.channel.isActive)
            #expect(peer.commandsOverTLS.isEmpty)
        }
    }

    /// The rest of a line that was refused can still arrive in the same step.
    @Test
    func dataBehindARefusedAcceptanceIsNotRead() async throws {
        try await withPeer { peer in
            try await peer.sendInOneStep(["A001 OK begin TLS\r\n* 7 EXI", "STS\r\n"])
            let error = await peer.finishConnecting()
            #expect(connectionFailure(error) == Self.trailingData, "\(String(describing: error))")
            #expect(!peer.channel.isActive)
            #expect(peer.connection.drainBufferedEvents().isEmpty)
            #expect(peer.sentAfterUpgrade.isEmpty, "\(peer.sentAfterUpgrade)")
        }
    }

    // MARK: - Nothing the decoder still holds is read over TLS

    /// In each of these the decoder takes the OK while it holds more than the OK: it
    /// is inside a FETCH, or it has first read on for a literal or a quoted string and
    /// has kept the rest of the text.
    @Test(arguments: [
        (early: "* 1 FETCH (", packets: ["A001 OK begin TLS\r\n"]),
        (early: "", packets: ["* 1 FETCH (", "A001 OK begin TLS\r\n"]),
        (early: "", packets: ["* 1 FETCH (A001 OK begin TLS\r\n"]),
        (early: "", packets: ["A001 OK [NAMESPACE (({12}\r\n* OK abcdefgh"]),
        (early: "", packets: ["A001 OK [NAMESPACE (({12}\r\n", "* OK abcdefgh"]),
        (early: "", packets: ["A001 OK [NAMESPACE ((\"a\r\n* OK b\"cdefgh"]),
        (early: "", packets: ["A001 OK [NAMESPACE ((\"a\r\n", "* OK b\"cdefgh"]),
        (early: "", packets: ["* OK [NAMESPACE (({27}\r\nA001 OK begin TLS\r\n* OK abcdefgh"]),
        (early: "", packets: ["* OK [NAMESPACE (({27}\r\n", "A001 OK begin TLS\r\n", "* OK abcdefgh"])
    ])
    func plainTextHeldByTheDecoderIsNotReadOverTLS(_ plain: (early: String, packets: [String])) async throws {
        try await withPeer(beforeSTARTTLS: plain.early) { peer in
            for packet in plain.packets { try await peer.send(packet) }
            try await expectUpgrade(peer)
        }
    }

    // MARK: - TLS that can't be installed

    /// The connection ends: it never goes on in plain text after the OK.
    @Test(arguments: [MailTransportSecurity.startTLS, .automatic])
    func acceptanceWithoutTLSEndsTheConnection(security: MailTransportSecurity) async throws {
        try await withPeer(host: String(repeating: "a", count: 256), security: security) { peer in
            try await peer.send("A001 OK begin TLS\r\n")
            let error = await peer.finishConnecting()
            #expect(error as? NIOSSLExtraError == .invalidSNIHostname, "\(String(describing: error))")
            #expect(!peer.channel.isActive)
            #expect(peer.sentAfterUpgrade.isEmpty, "\(peer.sentAfterUpgrade)")
        }
    }

    // MARK: - A refused STARTTLS

    @Test(arguments: ["A001 NO not now\r\n", "A001 BAD unknown command\r\n"])
    func refusalEndsTheConnectionWithNothingMoreSent(_ answer: String) async throws {
        try await withPeer { peer in
            try await peer.send(answer)
            let error = await peer.finishConnecting()
            #expect(connectionFailure(error)?.hasPrefix("STARTTLS failed: ") == true, "\(String(describing: error))")
            #expect(!peer.channel.isActive)
            #expect(peer.sentAfterUpgrade.isEmpty, "\(peer.sentAfterUpgrade)")
        }
    }

    // MARK: - A server that keeps to the protocol is upgraded

    @Test(arguments: [
        ["A001 OK begin TLS\r\n"],
        ["A001 OK begin TLS\n"],
        ["A001 OK beg", "in TLS\r\n"],
        ["A001 OK begin TLS\r", "\n"],
        // Text, not the start of a literal that would take in the first encrypted bytes.
        ["A001 OK begin {30}\r\n"]
    ])
    func acceptanceInAnyNumberOfPacketsIsUpgraded(_ packets: [String]) async throws {
        try await withPeer { peer in
            for packet in packets { try await peer.send(packet) }
            try await expectUpgrade(peer)
        }
    }

    /// Untagged lines before the OK are allowed, but they came in plain text: they
    /// are not handed on as part of the encrypted session.
    @Test
    func linesReceivedInPlainTextAreNotKeptForTheEncryptedSession() async throws {
        try await withPeer(beforeSTARTTLS: "* 7 EXISTS\r\n") { peer in
            try await peer.send("* 8 EXISTS\r\n* 1 FETCH (FLAGS ())\r\n")
            try await peer.send("* 9 EXISTS\r\nA001 OK begin TLS\r\n")
            try await expectUpgrade(peer)
        }
    }

    // MARK: Harness

    /// The connection works, and all it has read is what the peer sent over TLS.
    private func expectUpgrade(_ peer: STARTTLSPeer) async throws {
        let error = await peer.finishConnecting()
        #expect(error == nil, "\(String(describing: error))")
        #expect(peer.channel.isActive)
        #expect(peer.connection.capabilities == [Capability("IMAP4rev1"), .idle])
        #expect(peer.commandsOverTLS == ["A002 CAPABILITY\r\n"])
        let events = peer.connection.drainBufferedEvents()
        #expect(events.isEmpty, "\(events)")
    }

    private func expectHandshakeFailure(_ error: Error?, _ reason: String) {
        guard case .handshakeFailed? = error as? NIOSSLError else {
            Issue.record("Expected handshakeFailed, got \(String(describing: error))")
            return
        }
        #expect("\(String(describing: error))".contains(reason), "\(String(describing: error))")
    }

    private func connectionFailure(_ error: Error?) -> String? {
        guard case .connectionFailed(let reason)? = error as? IMAPError else { return nil }
        return reason
    }

    private func withPeer(
        host: String = "localhost",
        security: MailTransportSecurity = .startTLS,
        beforeSTARTTLS early: String = "",
        _ body: (STARTTLSPeer) async throws -> Void
    ) async throws {
        try await withEventLoopGroup { group in
            let peer = try await STARTTLSPeer(group: group, host: host, security: security, early: early)
            do {
                try await body(peer)
            } catch {
                peer.connection.abortNow()
                throw error
            }
            peer.connection.abortNow()
        }
    }
}

extension IMAPBootstrapRaceTests {
    /// STARTTLS upgrades the connection being opened: when that one ends, so does the attempt.
    @Test
    func goodbyeBehindTheGreetingEndsTheAttemptWithoutAnotherConnection() async throws {
        try await withEventLoopGroup { group in
            let connection = makeConnection(group, security: .startTLS)
            defer { connection.abortNow() }
            let driver = BootstrapDriver(connection)
            let connecting = Task { try await connection.connect() }
            let channel = try await driver.initializeChannel()
            try await inbound(channel, "* OK [CAPABILITY IMAP4rev1 STARTTLS] ready\r\n* BYE closing\r\n")
            driver.tcp.succeed(channel)
            let error = await #expect(throws: IMAPError.self) { try await connecting.value }
            guard case .connectionFailed(let reason)? = error else { return }
            #expect(reason == "Connection closed during the STARTTLS upgrade")
            #expect(driver.bootstraps.withLock { $0 } == 1)
        }
    }
}

private extension NIOAsyncTestingChannel {
    /// Closes as at the end of the peer's stream, past the pipeline. Runs on the event loop.
    func closedByPeer() {
        _channelCore.close0(error: ChannelError.eof, mode: .all, promise: nil)
    }
}

/// A connection that has sent STARTTLS, and the server at its other end.
private final class STARTTLSPeer {
    let connection: IMAPConnection
    let channel: NIOAsyncTestingChannel
    private let server = NIOAsyncTestingChannel()
    private let connecting: Task<Error?, Never>
    private let driver: BootstrapDriver
    /// The connection's bytes after STARTTLS, until the handshake is complete.
    private(set) var sentAfterUpgrade: [String] = []
    private(set) var commandsOverTLS: [String] = []

    init(group: EventLoopGroup, host: String, security: MailTransportSecurity, early: String) async throws {
        let connection = IMAPConnection(
            host: host, port: 143, transportSecurity: security,
            certificateVerificationPolicy: .noVerification, minimumTLSVersion: .tlsv12, group: group,
            loggerLabel: "test.starttls", outboundLabel: "test.starttls.out", inboundLabel: "test.starttls.in",
            connectionID: "starttls", connectionRole: "test", parserLimits: .default,
            minimumCommandTimeoutSeconds: 0
        )
        self.connection = connection
        let driver = BootstrapDriver(connection)
        self.driver = driver
        connecting = Task {
            do { try await connection.connect() } catch { return error }
            return nil
        }
        channel = try await driver.initializeChannel()

        let certificate = try NIOSSLCertificate(bytes: Array(TLSTestCertificates.selfSignedPEM.utf8), format: .pem)
        let key = try NIOSSLPrivateKey(bytes: Array(TLSTestCertificates.selfSignedKeyPEM.utf8), format: .pem)
        let context = try NIOSSLContext(configuration: .makeServerConfiguration(
            certificateChain: [.certificate(certificate)], privateKey: .privateKey(key)
        ))
        let server = self.server
        try await server.eventLoop.submit {
            try server.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: context))
        }.get()
        try await server.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 143))

        try await send("* OK [CAPABILITY IMAP4rev1 STARTTLS] ready\r\n" + early)
        driver.tcp.succeed(channel)
        var command = try await channel.waitForOutboundWrite(as: ByteBuffer.self)
        #expect(command.readString(length: command.readableBytes) == "A001 STARTTLS\r\n")
    }

    /// Sends one packet of plain text.
    func send(_ text: String) async throws {
        try await sendInOneStep([text])
    }

    /// Sends packets that all arrive before anything else runs on the event loop.
    func sendInOneStep(_ packets: [String], thenClose closes: Bool = false) async throws {
        let channel = self.channel
        try await channel.testingEventLoop.executeInContext {
            for packet in packets {
                channel.pipeline.fireChannelRead(ByteBuffer(string: packet))
            }
            channel.pipeline.fireChannelReadComplete()
            if closes { channel.closedByPeer() }
        }
    }

    /// Plays the server's side of TLS, and of the CAPABILITY that follows, until the
    /// connection attempt ends. The answer has a FETCH in it, which a decoder that is
    /// still inside another one can't read. Returns the attempt's error. The channel's own clock
    /// never advances, so an attempt that is stuck is ended here. A peer that isn't `answering`
    /// says nothing, and the clock runs instead.
    func finishConnecting(answering: Bool = true) async -> Error? {
        let connection = self.connection
        let deadline = Task {
            try await Task.sleep(for: .seconds(5))
            connection.abortNow()
        }
        defer { deadline.cancel() }
        let pump = Task { [self] in
            while !Task.isCancelled {
                if answering {
                    try await exchange()
                } else {
                    await channel.testingEventLoop.advanceTime(by: .seconds(1))
                }
                await Task.yield()
            }
        }
        let error = await connecting.value
        pump.cancel()
        _ = await pump.result
        let bootstraps = driver.bootstraps.withLock { $0 }
        #expect(bootstraps == 1, "The attempt opened more connections")
        return error
    }

    private func exchange() async throws {
        if var bytes = try await channel.readOutbound(as: ByteBuffer.self) {
            if commandsOverTLS.isEmpty { sentAfterUpgrade.append(String(buffer: bytes)) }
            _ = try? await server.writeInbound(bytes)
            bytes.clear()
        }
        if let command = try await server.readInbound(as: ByteBuffer.self) {
            let line = String(buffer: command)
            commandsOverTLS.append(line)
            let tag = line.prefix { $0 != " " }
            try await server.writeOutbound(
                ByteBuffer(string: "* CAPABILITY IMAP4rev1 IDLE\r\n* 3 FETCH (FLAGS ())\r\n\(tag) OK done\r\n")
            )
        }
        while let bytes = try await server.readOutbound(as: ByteBuffer.self) {
            _ = try? await channel.writeInbound(bytes)
        }
    }
}
