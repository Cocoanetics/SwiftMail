// SMTPServer+Connection.swift
// Connection lifecycle, TLS/STARTTLS, and disconnect for SMTPServer.

import Foundation
import NIO
import NIOCore
import NIOSSL

extension SMTPServer {
    /**
     Connect to the SMTP server

     This method establishes a connection to the SMTP server and performs initial handshaking:
     1. Creates a TCP connection to the server
     2. Sets up SSL/TLS if using port 465 (SMTPS)
     3. Receives the server's greeting
     4. Fetches server capabilities using EHLO
     5. Upgrades to TLS using STARTTLS if on port 587

     If a step after the TCP connection fails or is cancelled, the connection is
     closed, and a later call starts a fresh session.

     - Throws:
       - `SMTPError.connectionFailed` if the connection cannot be established
       - `SMTPError.unexpectedResponse` if the server refuses the connection in its
         greeting or its answer to `EHLO` or `STARTTLS`, with the server's reply
       - `SMTPError.tlsFailed` if TLS negotiation fails
       - `NIOSSLError` if SSL/TLS setup fails
       - `CancellationError` if the task is cancelled while waiting for the server
     - Note: Logs connection attempts and capability retrieval at info level
     */
    public func connect() async throws {
        let permit = try await operationGate.acquire()
        defer { operationGate.release(permit) }
        try await connect(holding: permit)
    }

    private func connect(holding permit: SMTPOperationGate.Permit) async throws {
        // Validate configuration before opening a socket. Command execution
        // validates again, but doing it here prevents a malformed identity from
        // leaving a newly connected channel behind when the first EHLO fails.
        try EHLOCommand(clientIdentity: clientIdentity).validate()

        logger.debug("Connecting to SMTP server at \(host):\(port)")

        let transportMode = Self.resolveTransportMode(
            port: port,
            transportSecurity: transportSecurity
        )

        // Create the greeting promise and handler before connecting: the server
        // sends its greeting immediately on accept, so the handler must already
        // be in the pipeline when the first bytes arrive — otherwise a fast
        // (e.g. local) server wins the race against a later addHandler and the
        // greeting is dropped at the pipeline tail. Same pattern as IMAPConnection.
        let greetingPromise = group.next().makePromise(of: SMTPGreeting.self)
        let greetingHandler = SMTPGreetingHandler(commandTag: "", promise: greetingPromise)

        let bootstrap = makeClientBootstrap(
            useImplicitTLS: transportMode == .implicitTLS,
            greetingHandler: greetingHandler
        )

        // Connect to the server
        let channel: Channel
        do {
            channel = try await bootstrap.connect(host: host, port: port).get()
        } catch {
            // Fail the greeting promise before rethrowing — prevents NIO "leaking
            // promise" fatal error when the TCP connection fails (e.g. no internet).
            greetingPromise.fail(error)
            throw error
        }

        // Store the channel
        self.channel = channel

        // A setup step that fails or is cancelled leaves the session half set
        // up, so close the channel; a later connect() starts afresh.
        do {
            // Wait for the server greeting
            let greeting = try await waitForGreeting(greetingPromise: greetingPromise)

            // Check if the greeting is positive
            guard greeting.code >= 200 && greeting.code < 300 else {
                throw SMTPError.unexpectedResponse(SMTPResponse(code: greeting.code, message: greeting.message))
            }

            // Fetch capabilities using our new method
            let capabilities = try await fetchCapabilities(holding: permit)

            try await applyPostEHLOTLSPolicy(
                transportMode: transportMode,
                capabilities: capabilities,
                holding: permit
            )
        } catch {
            await closeAndClearChannel(holding: permit)
            throw error
        }

        logger.info("Connected to SMTP server \(self.host):\(self.port)")
    }

    /// Await the server greeting captured by the greeting handler installed in
    /// the channel initializer, bounded by ``SMTPConnectionTimeouts/greeting``.
    /// `EventLoopFuture.get()` ignores task cancellation, so cancellation fails
    /// the promise instead of leaving the caller waiting out the timeout.
    private func waitForGreeting(greetingPromise: EventLoopPromise<SMTPGreeting>) async throws -> SMTPGreeting {
        let timeoutTask = group.next().scheduleTask(in: Self.nioTimeAmount(seconds: connectionTimeouts.greeting)) {
            greetingPromise.fail(SMTPError.connectionFailed("Greeting timeout"))
        }
        defer { timeoutTask.cancel() }

        do {
            let greeting = try await withTaskCancellationHandler {
                try await greetingPromise.futureResult.get()
            } onCancel: {
                greetingPromise.fail(CancellationError())
            }
            duplexLogger.flushInboundBuffer()
            return greeting
        } catch {
            duplexLogger.flushInboundBuffer()
            throw error
        }
    }

    /// Build the NIO `ClientBootstrap` used by ``connect()``, optionally configured for implicit TLS.
    private func makeClientBootstrap(
        useImplicitTLS: Bool,
        greetingHandler: SMTPGreetingHandler
    ) -> ClientBootstrap {
        let host = self.host
        let certificateVerificationPolicy = self.certificateVerificationPolicy
        let minimumTLSVersion = self.minimumTLSVersion
        let duplexLogger = self.duplexLogger

        return ClientBootstrap(group: group)
            .channelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .channelOption(ChannelOptions.tcpOption(.tcp_nodelay), value: 1)
            .channelInitializer { channel in
                if useImplicitTLS {
                    do {
                        // Create SSL context with proper configuration for secure connection
                        let tlsConfig = MailTLSConfiguration.makeClientConfiguration(
                            certificateVerificationPolicy: certificateVerificationPolicy,
                            minimumTLSVersion: minimumTLSVersion
                        )

                        let sslContext = try NIOSSLContext(configuration: tlsConfig)
                        let serverHostname = MailTLSConfiguration.serverHostnameForTLSHandler(host: host)
                        let sslHandler = try NIOSSLClientHandler(context: sslContext, serverHostname: serverHostname)

                        // Add SSL handler first, then SMTP handlers using syncOperations
                        try channel.pipeline.syncOperations.addHandler(sslHandler)
                        try channel.pipeline.syncOperations.addHandlers([
                            ByteToMessageHandler(SMTPLineBasedFrameDecoder()),
                            duplexLogger,
                            SMTPResponseHandler(),
                            greetingHandler
                        ])

                        return channel.eventLoop.makeSucceededFuture(())
                    } catch {
                        return channel.eventLoop.makeFailedFuture(error)
                    }
                } else {
                    // Just add SMTP handlers without SSL using syncOperations
                    do {
                        try channel.pipeline.syncOperations.addHandlers([
                            ByteToMessageHandler(SMTPLineBasedFrameDecoder()),
                            duplexLogger,
                            SMTPResponseHandler(),
                            greetingHandler
                        ])
                    } catch {
                        return channel.eventLoop.makeFailedFuture(error)
                    }

                    return channel.eventLoop.makeSucceededFuture(())
                }
            }
    }

    func applyPostEHLOTLSPolicy(
        transportMode: SMTPTransportMode,
        capabilities: [String],
        startTLSOverrideForTesting: (@Sendable () async throws -> TLSHandshakeErrorRecorder?)? = nil
    ) async throws {
        let permit = try await operationGate.acquire()
        defer { operationGate.release(permit) }
        try await applyPostEHLOTLSPolicy(
            transportMode: transportMode,
            capabilities: capabilities,
            holding: permit,
            startTLSOverrideForTesting: startTLSOverrideForTesting
        )
    }

    private func applyPostEHLOTLSPolicy(
        transportMode: SMTPTransportMode,
        capabilities: [String],
        holding permit: SMTPOperationGate.Permit,
        startTLSOverrideForTesting: (@Sendable () async throws -> TLSHandshakeErrorRecorder?)? = nil
    ) async throws {
        if Self.requiresMissingSTARTTLSError(
            transportMode: transportMode,
            capabilities: capabilities
        ) {
            let errorMessage = "STARTTLS required for \(host):\(port) but was not advertised. "
                + "Cannot continue without encryption."
            logger.error("\(errorMessage)")
            await closeAndClearChannel(holding: permit)
            throw SMTPError.tlsFailed("STARTTLS required but not advertised by server")
        }

        if Self.requiresSTARTTLSUpgrade(
            transportMode: transportMode,
            capabilities: capabilities
        ) {
            var handshake: TLSHandshakeErrorRecorder?
            do {
                if let startTLSOverrideForTesting {
                    handshake = try await startTLSOverrideForTesting()
                } else {
                    handshake = try await startTLS(holding: permit)
                }

                // RFC 3207 resets the SMTP protocol state after STARTTLS. Use
                // the same stored client identity when establishing the new
                // EHLO state and refreshing the encrypted capabilities.
                try await fetchCapabilities(holding: permit)
            } catch let error as CancellationError {
                await closeAndClearChannel(holding: permit)
                throw error
            } catch {
                // A failed handshake surfaces only as a closed channel under the
                // EHLO that follows it; report the handshake's own error instead.
                // Once the handshake completed nothing is recorded, so the
                // command's own error stands.
                var cause = await handshake?.recordedError() ?? error
                // A socket error is the connection failing, not TLS deciding
                // anything: report it as one while its type is still known.
                if let socketError = cause as? IOError {
                    cause = SMTPError.connectionFailed("\(socketError)")
                }
                let failureMessage = "STARTTLS failed for \(host):\(port): \(cause). "
                    + "Cannot continue without encryption."
                logger.error("\(failureMessage)")
                await closeAndClearChannel(holding: permit)
                // The server answered: its reply says more than a failed upgrade.
                if case SMTPError.unexpectedResponse = cause {
                    throw cause
                }
                throw SMTPError.tlsFailed("STARTTLS upgrade failed: \(cause)")
            }
        }
    }

    var hasChannelForTesting: Bool {
        channel != nil
    }

    var certificateVerificationPolicyForTesting: MailCertificateVerificationPolicy {
        certificateVerificationPolicy
    }

    func waitUntilOperationQueuedForTesting() async {
        await operationGate.waitUntilOperationQueuedForTesting()
    }

    func replaceChannelForTesting(_ channel: Channel?) {
        self.channel = channel
    }

    /**
     Disconnect from the SMTP server

     This method performs a clean disconnect from the server by:
     1. Sending the QUIT command
     2. Waiting for the server's response
     3. Closing the connection

     - Throws:
       - `SMTPError.disconnectFailed` if the quit command fails
       - `SMTPError.connectionFailed` if already disconnected
     - Note: Logs disconnection at info level
     */
    public func disconnect() async throws {
        let permit = try await operationGate.acquire()
        defer { operationGate.release(permit) }
        try await disconnect(holding: permit)
    }

    private func disconnect(holding permit: SMTPOperationGate.Permit) async throws {
        precondition(operationGate.isHeld(permit), "SMTP channel closed without owning it")
        guard let channel = channel else {
            logger.warning("Attempted to disconnect when channel was already nil")
            return
        }

        // Send QUIT as a courtesy — ignore failures since the email is already sent.
        // The channel close below will clean up regardless.
        do {
            let quitCommand = QuitCommand()
            try await executeCommand(quitCommand, holding: permit)
        } catch {
            logger.warning("QUIT command failed (non-fatal): \(error)")
        }

        // Close the channel regardless of QUIT command result
        try? await channel.close().get()
        self.channel = nil

        logger.info("Disconnected from SMTP server")
    }

    /**
     Upgrade the connection to use TLS

     This method upgrades a plain connection to use TLS encryption using the
     STARTTLS command. The caller re-fetches server capabilities after a successful
     upgrade, as they may change.

     - Throws:
       - `SMTPError.tlsFailed` if TLS negotiation fails
       - `SMTPError.unexpectedResponse` if the server refuses STARTTLS
       - `SMTPError.connectionFailed` if not connected, or if the connection closed before the handshake began
     - Returns: The recorder installed after the TLS handler, which keeps a failed handshake's error
     - Note: Logs TLS upgrade attempts at info level
     */
    private func startTLS(holding permit: SMTPOperationGate.Permit) async throws -> TLSHandshakeErrorRecorder {
        // Send STARTTLS command using the modernized command approach
        let command = StartTLSCommand()
        let success = try await executeCommand(
            command,
            holding: permit,
            responseTimeout: connectionTimeouts.startTLSResponse,
            timeoutReason: "STARTTLS timeout"
        )

        // Check if STARTTLS was accepted
        guard success else {
            throw SMTPError.tlsFailed("Server rejected STARTTLS")
        }

        guard let channel = channel else {
            throw SMTPError.connectionFailed("Not connected to SMTP server")
        }

        // Create SSL context with proper configuration for secure connection
        let tlsConfig = MailTLSConfiguration.makeClientConfiguration(
            certificateVerificationPolicy: certificateVerificationPolicy,
            minimumTLSVersion: minimumTLSVersion
        )

        // Capture the configuration before the closure to avoid concurrency issues
        let finalTlsConfig = tlsConfig
        let host = self.host

        // Add SSL handler to the pipeline using EventLoop submission to ensure correct thread.
        // Adding the TLS handler starts the handshake, which can fail at once, so the
        // recorder goes in first and the TLS handler then goes in front of it.
        let handshake = TLSHandshakeErrorRecorder(eventLoop: channel.eventLoop)
        do {
            try await channel.eventLoop.submit {
                let sslContext = try NIOSSLContext(configuration: finalTlsConfig)
                let serverHostname = MailTLSConfiguration.serverHostnameForTLSHandler(host: host)
                let sslHandler = try NIOSSLClientHandler(context: sslContext, serverHostname: serverHostname)
                try channel.pipeline.syncOperations.addHandler(handshake, position: .first)
                try channel.pipeline.syncOperations.addHandler(sslHandler, position: .first)
            }.get()
        } catch ChannelError.ioOnClosedChannel {
            // The connection closed after the server accepted STARTTLS and before the
            // handshake began, so TLS decided nothing: report the closed connection.
            throw SMTPError.connectionFailed("Connection closed before the TLS handshake started")
        }

        // Set TLS flag
        isTLSEnabled = true
        return handshake
    }
}
