import NIO
import NIOEmbedded
import Testing
@testable import SwiftMail

/// Where the plain part of a connection ends and the TLS part begins.
extension SMTPStartTLSFailureTests {
    #if os(macOS) || os(Linux)
    // MARK: - Nothing may follow the server's 220

    /// The reason names neither a connection nor a timeout: a server that does this
    /// does it every time, so a caller must not take it for a passing failure.
    @Test(arguments: [
        "250 2.0.0 OK\r\n",
        "250 2.0.",
        "250-smtp.test\r\n",
        "\r\n",
        "220 2.0.0 Ready to start TLS\r\n"
    ])
    func dataBehindTheAcceptanceEndsTheConnection(_ extra: String) async throws {
        let result = try await connectError(answer: .raw("220 2.0.0 Ready to start TLS\r\n" + extra))
        let reason = try #require(tlsFailedReason(result.error))
        #expect(reason == Self.upgradeFailed
            + "Server sent data after the STARTTLS response and before the TLS handshake")
        // Nothing went out after STARTTLS: no TLS bytes and no command in plain text.
        #expect(result.commands.last == "STARTTLS", "\(result.commands)")
    }
    #endif

    /// Also when the server offered STARTTLS and the client only took it up.
    @Test(arguments: [
        "220 2.0.0 Ready to start TLS\r\n250 2.0.",
        "454 4.7.0 TLS not available\r\n"
    ], [SMTPServer.SMTPTransportMode.startTLSRequired, .startTLSIfAvailable])
    func answerThatStartsNoTLSEndsTheConnection(
        _ answer: String, mode: SMTPServer.SMTPTransportMode
    ) async throws {
        let server = SMTPServer(host: "smtp.example.com", port: 587, transportSecurity: .startTLS)
        let channel = try await plainChannel(of: server)
        let upgrade = Task { try await server.applyPostEHLOTLSPolicy(transportMode: mode, capabilities: ["STARTTLS"]) }
        let command = try await channel.waitForOutboundWrite(as: ByteBuffer.self)
        #expect(String(buffer: command) == "STARTTLS\r\n")
        try await channel.writeInbound(ByteBuffer(string: answer))
        if let hello = try await channel.readOutbound(as: ByteBuffer.self) {
            Issue.record("Sent after the answer: \(hello)")
            try await channel.testingEventLoop.executeInContext { channel.pipeline.fireChannelInactive() }
        }

        await #expect(throws: SMTPError.self) { try await upgrade.value }
        #expect(!channel.isActive)
        #expect(try await channel.readOutbound(as: ByteBuffer.self) == nil)
    }

    /// TLS refuses a host name this long: the connection ends and never goes on in plain text.
    @Test(arguments: [SMTPServer.SMTPTransportMode.startTLSRequired, .startTLSIfAvailable])
    func acceptanceWithoutTLSEndsTheConnection(mode: SMTPServer.SMTPTransportMode) async throws {
        let host = String(repeating: "a", count: 256)
        let server = SMTPServer(host: host, port: 587, transportSecurity: .startTLS)
        let channel = try await plainChannel(of: server)
        let upgrade = Task { try await server.applyPostEHLOTLSPolicy(transportMode: mode, capabilities: ["STARTTLS"]) }
        _ = try await channel.waitForOutboundWrite(as: ByteBuffer.self)
        try await channel.writeInbound(ByteBuffer(string: "220 2.0.0 Ready to start TLS\r\n"))
        // Anything written now is the client going on; the end of the stream then ends its wait.
        let goingOn = Task {
            let sent = try? await channel.waitForOutboundWrite(as: ByteBuffer.self)
            if sent != nil {
                try? await channel.testingEventLoop.executeInContext { channel.pipeline.fireChannelInactive() }
            }
            return sent
        }

        let error = await #expect(throws: SMTPError.self) { try await upgrade.value }
        let reason = try #require(tlsFailedReason(error))
        #expect(reason.contains("SNI"), "\(reason)")
        #expect(!channel.isActive)
        #expect(await goingOn.value == nil)
    }

    /// The handshake has begun with the 220, so its own error is the one reported.
    @Test
    func connectionClosedWithTheAcceptanceFailsTheHandshake() async throws {
        let server = SMTPServer(host: "smtp.example.com", port: 587, transportSecurity: .startTLS)
        let channel = try await plainChannel(of: server)
        let upgrade = Task {
            try await server.applyPostEHLOTLSPolicy(transportMode: .startTLSRequired, capabilities: ["STARTTLS"])
        }
        _ = try await channel.waitForOutboundWrite(as: ByteBuffer.self)
        try await channel.testingEventLoop.executeInContext {
            channel.pipeline.fireChannelRead(ByteBuffer(string: "220 2.0.0 Ready to start TLS\r\n"))
            channel._channelCore.close0(error: ChannelError.eof, mode: .all, promise: nil)
        }

        let error = await #expect(throws: SMTPError.self) { try await upgrade.value }
        let reason = try #require(tlsFailedReason(error))
        #expect(reason.hasPrefix(Self.upgradeFailed + "handshakeFailed("), "\(reason)")
        #expect(reason.contains("EOF"), "\(reason)")
    }

    // MARK: - An acceptance in any number of packets is upgraded

    @Test(arguments: [
        ["220 2.0.0 Ready to start TLS\r\n"],
        ["220 2.0.0 Ready to start TLS\n"],
        ["220 2.0.0 Rea", "dy to start TLS\r\n"],
        ["220 2.0.0 Ready to start TLS\r", "\n"],
        ["220-smtp.test\r\n", "220 2.0.0 Ready to start TLS\r\n"]
    ])
    func acceptanceStartsTheHandshake(_ packets: [String]) async throws {
        let server = SMTPServer(host: "smtp.example.com", port: 587, transportSecurity: .startTLS)
        let channel = try await plainChannel(of: server)
        let upgrade = Task {
            try await server.applyPostEHLOTLSPolicy(transportMode: .startTLSRequired, capabilities: ["STARTTLS"])
        }
        let command = try await channel.waitForOutboundWrite(as: ByteBuffer.self)
        #expect(String(buffer: command) == "STARTTLS\r\n")
        for packet in packets { try await channel.writeInbound(ByteBuffer(string: packet)) }

        // A TLS handshake record: the ClientHello.
        let hello = try await channel.waitForOutboundWrite(as: ByteBuffer.self)
        #expect(hello.readableBytesView.first == 0x16)

        try await channel.testingEventLoop.executeInContext { channel.pipeline.fireChannelInactive() }
        _ = await upgrade.result
    }
}
