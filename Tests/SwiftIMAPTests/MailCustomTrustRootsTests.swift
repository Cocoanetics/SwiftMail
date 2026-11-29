import Testing
import Foundation
import NIO
import NIOEmbedded
import NIOSSL
@testable import SwiftMail

/// Closes both handshake channels without waiting on NIOSSL's graceful shutdown.
///
/// Same reason as in `IMAPTLSFloorEnforcementTests`: a bare `finish()` waits for a close_notify
/// exchange that nothing pumps any more, and an `EmbeddedEventLoop`'s clock never advances on
/// its own.
private func shutDown(client: EmbeddedChannel, server: EmbeddedChannel) {
    client.close(promise: nil)
    server.close(promise: nil)
    for _ in 0..<4 {
        if let bytes = ((try? client.readOutbound(as: ByteBuffer.self)) ?? nil) {
            _ = try? server.writeInbound(bytes)
        }
        if let bytes = ((try? server.readOutbound(as: ByteBuffer.self)) ?? nil) {
            _ = try? client.writeInbound(bytes)
        }
    }
    client.embeddedEventLoop.advanceTime(by: .seconds(10))
    server.embeddedEventLoop.advanceTime(by: .seconds(10))
    _ = try? client.finish(acceptAlreadyClosed: true)
    _ = try? server.finish(acceptAlreadyClosed: true)
}

/// Runs an in-memory TLS handshake and returns the error, if any.
///
/// The client handler comes from `IMAPConnection.makeTLSHandler`, the factory the connection
/// bootstrap uses, so the policy travels the same path as in a real connection. Only policies
/// that trust nothing but the given roots are exercised this way: verification against the
/// system roots is asynchronous on Apple platforms and cannot run on an `EmbeddedChannel`.
private func handshakeError(
    serverCertificatePEM: String,
    serverKeyPEM: String,
    host: String,
    policy: MailCertificateVerificationPolicy
) throws -> Error? {
    let client = EmbeddedChannel()
    let server = EmbeddedChannel()
    defer { shutDown(client: client, server: server) }

    let certificate = try NIOSSLCertificate(bytes: Array(serverCertificatePEM.utf8), format: .pem)
    let privateKey = try NIOSSLPrivateKey(bytes: Array(serverKeyPEM.utf8), format: .pem)
    let serverContext = try NIOSSLContext(configuration: .makeServerConfiguration(
        certificateChain: [.certificate(certificate)],
        privateKey: .privateKey(privateKey)
    ))
    try server.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: serverContext))

    let clientHandler = try IMAPConnection.makeTLSHandler(
        for: client,
        host: host,
        certificateVerificationPolicy: policy,
        minimumTLSVersion: .tlsv12
    )
    try client.pipeline.syncOperations.addHandler(clientHandler)

    try client.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 993)).wait()
    try server.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 993)).wait()

    do {
        var moved = true
        while moved {
            moved = false
            if let outbound = try client.readOutbound(as: ByteBuffer.self) {
                moved = true
                try server.writeInbound(outbound)
            }
            if let outbound = try server.readOutbound(as: ByteBuffer.self) {
                moved = true
                try client.writeInbound(outbound)
            }
        }
        return nil
    } catch {
        return error
    }
}

@Suite("Custom trust roots are enforced during the handshake", .timeLimit(.minutes(1)))
struct MailCustomTrustRootsHandshakeTests {

    @Test("A server certificate issued by a trusted private CA is accepted")
    func trustedPrivateCAIsAccepted() throws {
        let roots = try MailCertificate.fromPEMBytes(Array(TLSTestCertificates.caPEM.utf8))
        let error = try handshakeError(
            serverCertificatePEM: TLSTestCertificates.leafPEM,
            serverKeyPEM: TLSTestCertificates.leafKeyPEM,
            host: "localhost",
            policy: .customRoots(roots, includeSystemRoots: false)
        )
        #expect(error == nil, "Expected a clean handshake, got: \(String(describing: error))")
    }

    /// The control for the test above: the same server and host, a root that did not issue the
    /// certificate. Without it, "accepted" could also mean "nothing was checked".
    @Test("A server certificate issued by an untrusted CA is rejected")
    func untrustedCAIsRejected() throws {
        let roots = try MailCertificate.fromPEMBytes(Array(TLSTestCertificates.unrelatedCAPEM.utf8))
        let error = try handshakeError(
            serverCertificatePEM: TLSTestCertificates.leafPEM,
            serverKeyPEM: TLSTestCertificates.leafKeyPEM,
            host: "localhost",
            policy: .customRoots(roots, includeSystemRoots: false)
        )
        #expect(error != nil, "A certificate from an untrusted CA must not be accepted")
    }

    /// What separates this policy from `.noVerification`: trusting the root does not waive the
    /// hostname check.
    @Test("A trusted certificate for a different hostname is rejected")
    func hostnameIsStillVerified() throws {
        let roots = try MailCertificate.fromPEMBytes(Array(TLSTestCertificates.caPEM.utf8))
        let error = try handshakeError(
            serverCertificatePEM: TLSTestCertificates.leafPEM,
            serverKeyPEM: TLSTestCertificates.leafKeyPEM,
            host: "mail.example.com",
            policy: .customRoots(roots, includeSystemRoots: false)
        )
        #expect(error != nil, "A certificate for localhost must not be accepted for another host")
    }

    @Test("A self-signed server certificate is accepted when it is the trusted root")
    func pinnedSelfSignedCertificateIsAccepted() throws {
        let roots = try MailCertificate.fromPEMBytes(Array(TLSTestCertificates.selfSignedPEM.utf8))
        let error = try handshakeError(
            serverCertificatePEM: TLSTestCertificates.selfSignedPEM,
            serverKeyPEM: TLSTestCertificates.selfSignedKeyPEM,
            host: "localhost",
            policy: .customRoots(roots, includeSystemRoots: false)
        )
        #expect(error == nil, "Expected a clean handshake, got: \(String(describing: error))")
    }

    @Test("A self-signed server certificate is rejected when another root is trusted")
    func unpinnedSelfSignedCertificateIsRejected() throws {
        let roots = try MailCertificate.fromPEMBytes(Array(TLSTestCertificates.caPEM.utf8))
        let error = try handshakeError(
            serverCertificatePEM: TLSTestCertificates.selfSignedPEM,
            serverKeyPEM: TLSTestCertificates.selfSignedKeyPEM,
            host: "localhost",
            policy: .customRoots(roots, includeSystemRoots: false)
        )
        #expect(error != nil, "A self-signed certificate that is not a trusted root must not be accepted")
    }

    @Test("No roots and no system roots trusts nothing")
    func emptyRootsRejectEverything() throws {
        let error = try handshakeError(
            serverCertificatePEM: TLSTestCertificates.leafPEM,
            serverKeyPEM: TLSTestCertificates.leafKeyPEM,
            host: "localhost",
            policy: .customRoots([], includeSystemRoots: false)
        )
        #expect(error != nil)
    }
}

@Suite("Custom trust roots configuration")
struct MailCustomTrustRootsConfigurationTests {

    @Test("Without system roots, only the given roots are trusted")
    func customRootsOnly() throws {
        let roots = try MailCertificate.fromPEMBytes(Array(TLSTestCertificates.caPEM.utf8))
        let configuration = MailTLSConfiguration.makeClientConfiguration(
            certificateVerificationPolicy: .customRoots(roots, includeSystemRoots: false),
            minimumTLSVersion: .tlsv12
        )
        #expect(configuration.certificateVerification == .fullVerification)
        #expect(configuration.trustRoots == .certificates(roots.map(\.nioCertificate)))
        #expect(configuration.additionalTrustRoots.isEmpty)
    }

    @Test("With system roots, the given roots are added to the defaults")
    func customRootsAndSystemRoots() throws {
        let roots = try MailCertificate.fromPEMBytes(Array(TLSTestCertificates.caPEM.utf8))
        let configuration = MailTLSConfiguration.makeClientConfiguration(
            certificateVerificationPolicy: .customRoots(roots, includeSystemRoots: true),
            minimumTLSVersion: .tlsv12
        )
        #expect(configuration.certificateVerification == .fullVerification)
        #expect(configuration.trustRoots == .default)
        #expect(configuration.additionalTrustRoots == [.certificates(roots.map(\.nioCertificate))])
    }

    @Test("The TLS floor still applies with custom roots")
    func floorUnaffected() throws {
        let configuration = MailTLSConfiguration.makeClientConfiguration(
            certificateVerificationPolicy: .customRoots([], includeSystemRoots: true),
            minimumTLSVersion: .tlsv13
        )
        #expect(configuration.minimumTLSVersion == .tlsv13)
    }

    @Test("Policies compare by their roots and the system-roots choice")
    func policyEquality() throws {
        let trusted = try MailCertificate.fromPEMBytes(Array(TLSTestCertificates.caPEM.utf8))
        let other = try MailCertificate.fromPEMBytes(Array(TLSTestCertificates.unrelatedCAPEM.utf8))
        #expect(
            MailCertificateVerificationPolicy.customRoots(trusted, includeSystemRoots: false)
                == .customRoots(trusted, includeSystemRoots: false)
        )
        #expect(
            MailCertificateVerificationPolicy.customRoots(trusted, includeSystemRoots: false)
                != .customRoots(trusted, includeSystemRoots: true)
        )
        #expect(
            MailCertificateVerificationPolicy.customRoots(trusted, includeSystemRoots: false)
                != .customRoots(other, includeSystemRoots: false)
        )
    }
}

@Suite("MailCertificate")
struct MailCertificateTests {

    private static func pem(_ document: String) throws -> [MailCertificate] {
        try MailCertificate.fromPEMBytes(Array(document.utf8))
    }

    /// Writes bytes to a new temporary file, runs `body` with its path, then removes it.
    private static func withTemporaryFile<T>(_ bytes: [UInt8], _ body: (String) throws -> T) throws -> T {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("swiftmail-certificate-\(UUID().uuidString)")
        try Data(bytes).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        return try body(url.path)
    }

    @Test("A PEM buffer yields every certificate it holds, in order")
    func pemBundle() throws {
        let bundle = TLSTestCertificates.caPEM + "\n" + TLSTestCertificates.unrelatedCAPEM + "\n"
        let certificates = try Self.pem(bundle)
        #expect(certificates.count == 2)
        #expect(try certificates[0] == Self.pem(TLSTestCertificates.caPEM)[0])
        #expect(try certificates[1] == Self.pem(TLSTestCertificates.unrelatedCAPEM)[0])
    }

    @Test("init(bytes:format:) reads the first certificate of a PEM buffer")
    func pemInitializerReadsFirstCertificate() throws {
        let bundle = TLSTestCertificates.caPEM + "\n" + TLSTestCertificates.unrelatedCAPEM + "\n"
        let certificate = try MailCertificate(bytes: Array(bundle.utf8), format: .pem)
        #expect(try certificate == Self.pem(TLSTestCertificates.caPEM)[0])
    }

    @Test("DER and PEM encodings of one certificate are equal")
    func derMatchesPEM() throws {
        let der = try #require(Data(base64Encoded: TLSTestCertificates.caDERBase64))
        let fromDER = try MailCertificate(bytes: Array(der), format: .der)
        #expect(try [fromDER] == Self.pem(TLSTestCertificates.caPEM))
    }

    @Test("A PEM file yields the same certificates as its bytes")
    func pemFile() throws {
        let bundle = TLSTestCertificates.caPEM + "\n" + TLSTestCertificates.unrelatedCAPEM + "\n"
        let fromFile = try Self.withTemporaryFile(Array(bundle.utf8)) { try MailCertificate.fromPEMFile($0) }
        #expect(try fromFile == Self.pem(bundle))
    }

    @Test("A DER file yields the same certificate as its bytes")
    func derFile() throws {
        let der = try #require(Data(base64Encoded: TLSTestCertificates.caDERBase64))
        let fromFile = try Self.withTemporaryFile(Array(der)) { try MailCertificate.fromDERFile($0) }
        #expect(try fromFile == MailCertificate(bytes: Array(der), format: .der))
    }

    @Test("Bytes that are not a certificate in the given format are rejected")
    func invalidBytes() throws {
        let der = try #require(Data(base64Encoded: TLSTestCertificates.caDERBase64))
        #expect(throws: MailCertificateError.failedToLoadCertificate) {
            try MailCertificate(bytes: Array("not a certificate".utf8), format: .der)
        }
        #expect(throws: MailCertificateError.failedToLoadCertificate) {
            try MailCertificate(bytes: [], format: .der)
        }
        #expect(throws: MailCertificateError.failedToLoadCertificate) {
            try MailCertificate(bytes: Array(der), format: .pem)
        }
        #expect(throws: MailCertificateError.failedToLoadCertificate) {
            try MailCertificate(bytes: Array(TLSTestCertificates.caPEM.utf8), format: .der)
        }
    }

    @Test("A PEM buffer without a certificate is rejected", arguments: [
        "",
        "not a certificate",
        "-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----\n",
        TLSTestCertificates.leafKeyPEM
    ])
    func invalidPEM(_ document: String) {
        #expect(throws: MailCertificateError.failedToLoadCertificate) {
            try Self.pem(document)
        }
    }

    @Test("A missing file is rejected")
    func missingFile() {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("swiftmail-missing-\(UUID().uuidString)").path
        #expect(throws: MailCertificateError.failedToLoadCertificate) {
            try MailCertificate.fromPEMFile(path)
        }
        #expect(throws: MailCertificateError.failedToLoadCertificate) {
            try MailCertificate.fromDERFile(path)
        }
    }
}
