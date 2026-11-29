import Foundation
import NIOSSL

/// An X.509 certificate a TLS connection may trust as a root.
///
/// Pass these to ``MailCertificateVerificationPolicy/customRoots(_:includeSystemRoots:)`` to
/// verify a server whose certificate chains to a private certificate authority, or that presents
/// a self-signed certificate, without turning verification off.
///
/// A value is created from the certificate's encoded bytes and is validated on creation, so a
/// malformed certificate is reported where it is loaded and not later, when a connection is
/// attempted.
///
/// ```swift
/// let roots = try MailCertificate.certificates(pemEncoded: Data(contentsOf: caFileURL))
/// let server = IMAPServer(
///     host: "mail.internal.example",
///     port: 993,
///     certificateVerificationPolicy: .customRoots(roots, includeSystemRoots: false)
/// )
/// ```
public struct MailCertificate: Sendable, Hashable {
    let nioCertificate: NIOSSLCertificate

    /// Creates a certificate from its DER encoding.
    ///
    /// - Parameter derEncoded: The DER bytes of exactly one certificate.
    /// - Throws: ``MailCertificateError/invalidDER`` if the bytes are not a DER-encoded certificate.
    public init(derEncoded: Data) throws {
        do {
            nioCertificate = try NIOSSLCertificate(bytes: Array(derEncoded), format: .der)
        } catch {
            throw MailCertificateError.invalidDER
        }
    }

    /// Reads every certificate in a PEM document.
    ///
    /// A PEM file can hold several certificates, for example a root and its intermediates, so
    /// this returns all of them in the order they appear.
    ///
    /// - Parameter pemEncoded: The bytes of a PEM document holding one or more
    ///   `-----BEGIN CERTIFICATE-----` blocks.
    /// - Returns: The certificates, never empty.
    /// - Throws: ``MailCertificateError/invalidPEM`` if the document cannot be parsed or holds
    ///   no certificate.
    public static func certificates(pemEncoded: Data) throws -> [MailCertificate] {
        let certificates: [NIOSSLCertificate]
        do {
            certificates = try NIOSSLCertificate.fromPEMBytes(Array(pemEncoded))
        } catch {
            throw MailCertificateError.invalidPEM
        }
        guard !certificates.isEmpty else {
            throw MailCertificateError.invalidPEM
        }
        return certificates.map(MailCertificate.init(nioCertificate:))
    }

    /// Reads every certificate in a PEM document given as text.
    ///
    /// - Parameter pemEncoded: A PEM document holding one or more
    ///   `-----BEGIN CERTIFICATE-----` blocks.
    /// - Returns: The certificates, never empty.
    /// - Throws: ``MailCertificateError/invalidPEM`` if the document cannot be parsed or holds
    ///   no certificate.
    public static func certificates(pemEncoded: String) throws -> [MailCertificate] {
        try certificates(pemEncoded: Data(pemEncoded.utf8))
    }

    private init(nioCertificate: NIOSSLCertificate) {
        self.nioCertificate = nioCertificate
    }
}

/// Why certificate bytes could not be turned into a ``MailCertificate``.
public enum MailCertificateError: Error, Sendable, Equatable, CustomStringConvertible {
    /// The bytes are not the DER encoding of a certificate.
    case invalidDER

    /// The PEM document could not be parsed, or holds no certificate.
    case invalidPEM

    public var description: String {
        switch self {
            case .invalidDER:
                return "The data is not a DER-encoded X.509 certificate."
            case .invalidPEM:
                return "The data is not a PEM document containing at least one X.509 certificate."
        }
    }
}
