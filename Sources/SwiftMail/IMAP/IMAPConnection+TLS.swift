import Foundation
@preconcurrency import NIOIMAP
import NIOIMAPCore
import NIO
import NIOSSL

/// Lets STARTTLS replace the decoder that read plain text; NIO's default does the removal.
extension IMAPClientHandler: @retroactive RemovableChannelHandler {}

extension IMAPConnection {
    static func resolveLegacyTransportSecurity(port: Int, useTLS: Bool?) -> MailTransportSecurity {
        guard let useTLS else {
            return .automatic
        }

        if useTLS {
            return port == 143 ? .startTLS : .implicitTLS
        }

        return .plainText
    }

    static func resolveTLSTransportMode(
        port: Int,
        transportSecurity: MailTransportSecurity
    ) throws -> TLSTransportMode {
        switch transportSecurity {
            case .automatic:
                switch port {
                    case 993:
                        return .implicitTLS
                    case 143:
                        return .startTLSIfAvailable
                    default:
                        throw IMAPError.invalidArgument(
                            "Port \(port) requires explicit transportSecurity because TLS mode cannot be inferred"
                        )
                }
            case .implicitTLS:
                return .implicitTLS
            case .startTLS:
                return .startTLSRequired
            case .plainText:
                return .plainText
        }
    }

    static func requiresSTARTTLSUpgrade(
        tlsTransportMode: TLSTransportMode,
        capabilities: [Capability]
    ) -> Bool {
        switch tlsTransportMode {
            case .startTLSIfAvailable, .startTLSRequired:
                return capabilities.contains(.startTLS)
            case .implicitTLS, .plainText:
                return false
        }
    }

    static func requiresMissingSTARTTLSError(
        tlsTransportMode: TLSTransportMode,
        capabilities: [Capability]
    ) -> Bool {
        tlsTransportMode == .startTLSRequired && !capabilities.contains(.startTLS)
    }

    /// - Note: `minimumTLSVersion` has **no default on purpose.** It used to default to
    ///   `.tlsv12`, and the implicit-TLS call site simply omitted it — so a caller asking for
    ///   `.tlsv13` on port 993 silently got a TLS 1.2 floor. A default here makes forgetting the
    ///   argument indistinguishable from choosing a value, and the compiler cannot help. Every
    ///   call site now has to say what it means.
    static func makeTLSHandler(
        for channel: Channel,
        host: String,
        certificateVerificationPolicy: MailCertificateVerificationPolicy,
        minimumTLSVersion: MailTLSMinimumVersion
    ) throws -> NIOSSLClientHandler {
        let configuration = MailTLSConfiguration.makeClientConfiguration(
            certificateVerificationPolicy: certificateVerificationPolicy,
            minimumTLSVersion: minimumTLSVersion
        )
        let context = try NIOSSLContext(configuration: configuration)
        let serverHostname = MailTLSConfiguration.serverHostnameForTLSHandler(host: host)
        return try NIOSSLClientHandler(context: context, serverHostname: serverHostname)
    }

    func applyPostGreetingTLSPolicy(
        tlsTransportMode: TLSTransportMode,
        capabilities: [Capability]
    ) async throws {
        try validateOperation()
        let context = try capturedTransport()
        if Self.requiresMissingSTARTTLSError(tlsTransportMode: tlsTransportMode, capabilities: capabilities) {
            await closeTransport(context)
            throw IMAPError.connectionFailed("Server did not advertise STARTTLS on port \(port)")
        }

        if Self.requiresSTARTTLSUpgrade(tlsTransportMode: tlsTransportMode, capabilities: capabilities) {
            do {
                try await startTLS()
                try validateTransport(context)
            } catch {
                await closeTransport(context)
                throw error
            }
        }
    }

    func startTLS() async throws {
        let context = try capturedTransport()
        let token = operationToken
        if let startTLSUpgradeOverrideForTesting {
            try await startTLSUpgradeOverrideForTesting()
            try validateTransport(context)
            return
        }

        let channel = context.channel
        guard channel.isActive else {
            throw IMAPError.connectionFailed("Channel not initialized")
        }

        let host = self.host
        let certificateVerificationPolicy = self.certificateVerificationPolicy
        let minimumTLSVersion = self.minimumTLSVersion
        let handshake = TLSHandshakeErrorRecorder(eventLoop: channel.eventLoop)
        let tlsSwitch = StartTLSSwitch(eventLoop: channel.eventLoop) {
            try self.validateTransport(context, token: token)
            let sslHandler = try Self.makeTLSHandler(
                for: channel,
                host: host,
                certificateVerificationPolicy: certificateVerificationPolicy,
                minimumTLSVersion: minimumTLSVersion
            )
            // The decoder can hold bytes behind the OK, or be inside a FETCH response,
            // when it takes the OK. The encrypted session gets a new one.
            let pipeline = channel.pipeline.syncOperations
            let plainTextDecoder = try pipeline.handler(type: IMAPClientHandler.self)
            try pipeline.addHandler(self.makeDecoder(), position: .before(plainTextDecoder))
            pipeline.removeHandler(plainTextDecoder, promise: nil)
            // Untagged responses may come before the server's OK, but they came in
            // plain text: they must not be handed on as part of the encrypted session.
            context.responseBuffer.reset()
            // Adding the TLS handler starts the handshake, which can fail at once, so the
            // recorder goes in first and the TLS handler then goes in front of it.
            try pipeline.addHandler(handshake, position: .first)
            try pipeline.addHandler(sslHandler, position: .first)
        }
        try await channel.pipeline.addHandler(tlsSwitch, position: .first).get()
        do {
            _ = try await executeCommandBody(IMAPStartTLSCommand(tlsSwitch: tlsSwitch))
            try await tlsSwitch.result()
            try await lifecycleCheckpoint("tlsInstalled", context: context)

            let refreshedCapabilities = try await executeCommandBody(CapabilityCommand(reopensClosedConnection: false))
            try commit(on: context) { context.capabilities = Set(refreshedCapabilities) }
        } catch let error as StartTLSTrailingDataError {
            throw IMAPError.connectionFailed(error.description)
        } catch {
            // A failed handshake closes the channel, which can be all that CAPABILITY
            // sees of it; report the handshake's own error instead.
            if let cause = await handshake.recordedError() { throw cause }
            guard error is IMAPSessionAlreadyEnded else { throw error }
            throw IMAPError.connectionFailed("Connection closed during the STARTTLS upgrade")
        }
    }
}
