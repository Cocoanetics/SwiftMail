import NIOSSL

/// An X.509 certificate a TLS connection may trust as a root.
///
/// Pass these to ``MailCertificateVerificationPolicy/customRoots(_:includeSystemRoots:)`` to
/// verify a server whose certificate chains to a private certificate authority, or that presents
/// a self-signed certificate, without turning verification off.
///
/// A value is created from the certificate's encoded bytes or from a file and is validated on
/// creation, so a malformed certificate is reported where it is loaded and not later, when a
/// connection is attempted.
///
/// ```swift
/// let roots = try MailCertificate.fromPEMFile("/etc/ssl/private-ca.pem")
/// let server = IMAPServer(
///     host: "mail.internal.example",
///     port: 993,
///     certificateVerificationPolicy: .customRoots(roots, includeSystemRoots: false)
/// )
/// ```
public struct MailCertificate: Sendable, Hashable {
    /// The encodings a certificate can be read from.
    public enum SerializationFormat: Sendable, Hashable {
        /// Base64 text between `-----BEGIN CERTIFICATE-----` and `-----END CERTIFICATE-----`.
        case pem

        /// The binary encoding.
        case der

        var nioFormat: NIOSSLSerializationFormats {
            switch self {
                case .pem: return .pem
                case .der: return .der
            }
        }
    }

    let nioCertificate: NIOSSLCertificate

    /// Creates a certificate from a buffer of bytes in either PEM or DER format.
    ///
    /// With ``SerializationFormat/pem`` this reads the first certificate only. Use
    /// ``fromPEMBytes(_:)`` to read every certificate in a PEM document.
    ///
    /// - Parameters:
    ///   - bytes: The raw bytes containing the certificate.
    ///   - format: The format to use to parse the bytes.
    /// - Throws: ``MailCertificateError/failedToLoadCertificate`` if the bytes do not hold a
    ///   certificate in that format.
    public init(bytes: [UInt8], format: SerializationFormat) throws {
        do {
            nioCertificate = try NIOSSLCertificate(bytes: bytes, format: format.nioFormat)
        } catch {
            throw MailCertificateError.failedToLoadCertificate
        }
    }

    /// Creates an array of certificates from a buffer of bytes in PEM format.
    ///
    /// A PEM document can hold several certificates, for example a root and its intermediates,
    /// so this returns all of them in the order they appear.
    ///
    /// - Parameter bytes: The PEM buffer to read certificates from.
    /// - Returns: The certificates, never empty.
    /// - Throws: ``MailCertificateError/failedToLoadCertificate`` if the buffer cannot be parsed
    ///   or holds no certificate.
    public static func fromPEMBytes(_ bytes: [UInt8]) throws -> [MailCertificate] {
        try wrap { try NIOSSLCertificate.fromPEMBytes(bytes) }
    }

    /// Creates an array of certificates from a file at a given path in PEM format.
    ///
    /// - Parameter path: The PEM file to read certificates from.
    /// - Returns: The certificates, never empty.
    /// - Throws: ``MailCertificateError/failedToLoadCertificate`` if the file cannot be read or
    ///   parsed, or holds no certificate.
    public static func fromPEMFile(_ path: String) throws -> [MailCertificate] {
        try wrap { try NIOSSLCertificate.fromPEMFile(path) }
    }

    /// Creates a certificate from a DER file at a given path.
    ///
    /// - Parameter path: The path to the file to load the certificate from.
    /// - Throws: ``MailCertificateError/failedToLoadCertificate`` if the file cannot be read or
    ///   is not a DER-encoded certificate.
    public static func fromDERFile(_ path: String) throws -> MailCertificate {
        do {
            return MailCertificate(nioCertificate: try NIOSSLCertificate.fromDERFile(path))
        } catch {
            throw MailCertificateError.failedToLoadCertificate
        }
    }

    private init(nioCertificate: NIOSSLCertificate) {
        self.nioCertificate = nioCertificate
    }

    private static func wrap(_ load: () throws -> [NIOSSLCertificate]) throws -> [MailCertificate] {
        let certificates: [NIOSSLCertificate]
        do {
            certificates = try load()
        } catch {
            throw MailCertificateError.failedToLoadCertificate
        }
        guard !certificates.isEmpty else {
            throw MailCertificateError.failedToLoadCertificate
        }
        return certificates.map(MailCertificate.init(nioCertificate:))
    }
}

/// Why a ``MailCertificate`` could not be created.
public enum MailCertificateError: Error, Sendable, Equatable, CustomStringConvertible {
    /// The bytes or the file could not be read as a certificate in the requested format.
    case failedToLoadCertificate

    public var description: String {
        switch self {
            case .failedToLoadCertificate:
                return "The data could not be loaded as an X.509 certificate in the requested format."
        }
    }
}
