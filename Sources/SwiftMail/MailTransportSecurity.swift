import NIO
import NIOSSL

/// Transport-security policy for IMAP and SMTP connections.
public enum MailTransportSecurity: Sendable, Equatable {
    /// Infer transport security from the server port, preserving SwiftMail's legacy defaults.
    case automatic

    /// Start the connection inside TLS from the first byte.
    case implicitTLS

    /// Require STARTTLS after the plaintext greeting or EHLO capability exchange.
    case startTLS

    /// Use plaintext transport without TLS.
    case plainText
}

/// Certificate-verification policy for TLS connections.
public enum MailCertificateVerificationPolicy: Sendable, Equatable {
    /// Validate the server certificate against trusted roots and the requested hostname.
    case fullVerification

    /// Do not validate the server certificate.
    ///
    /// Use only when the caller has explicitly chosen to trust an endpoint that presents a
    /// self-signed or otherwise locally untrusted certificate.
    case noVerification

    /// Validate the server certificate against the given roots and the requested hostname.
    ///
    /// Use this for a server whose certificate is issued by a private certificate authority, or
    /// that presents a self-signed certificate. Unlike ``noVerification``, the chain and the
    /// hostname are still checked, so only a server holding a certificate that leads to one of
    /// these roots, issued for the host being connected to, is accepted.
    ///
    /// Each root should be a certificate authority's certificate or a self-signed server
    /// certificate. A server certificate that was issued by a certificate authority is not
    /// reliably accepted as a root on its own; pass the issuing authority's certificate.
    ///
    /// - Parameters:
    ///   - roots: The certificates to trust as roots.
    ///   - includeSystemRoots: `true` trusts these roots in addition to the system's trusted
    ///     roots. `false` trusts only these roots, so a certificate issued by a public
    ///     certificate authority is rejected. With `false` and no roots, nothing is trusted and
    ///     every connection fails.
    case customRoots([MailCertificate], includeSystemRoots: Bool)
}

/// The lowest TLS protocol version a connection is allowed to negotiate.
///
/// Without this, connections inherit NIOSSL's `TLSConfiguration.makeClientConfiguration()`
/// default, which is TLS 1.0 — deprecated by
/// [RFC 8996](https://datatracker.ietf.org/doc/html/rfc8996) since March 2021.
///
/// Callers who know every server they talk to speaks TLS 1.3 can raise the floor and make
/// downgrades impossible regardless of what the server offers.
public enum MailTLSMinimumVersion: Sendable, Equatable {
    /// TLS 1.0. Deprecated by RFC 8996 — only for legacy servers that offer nothing newer.
    case tlsv1

    /// TLS 1.1. Deprecated by RFC 8996.
    case tlsv11

    /// TLS 1.2. The default, and the lowest version RFC 8996 still permits.
    case tlsv12

    /// TLS 1.3. The strongest floor; refuses to negotiate anything older.
    case tlsv13

    var nioTLSVersion: TLSVersion {
        switch self {
            case .tlsv1: return .tlsv1
            case .tlsv11: return .tlsv11
            case .tlsv12: return .tlsv12
            case .tlsv13: return .tlsv13
        }
    }
}

enum MailTLSConfiguration {
    /// - Note: `minimumTLSVersion` has no default for the same reason
    ///   `IMAPConnection.makeTLSHandler` has none: a default here turns "forgot to thread the
    ///   configured floor through" into "silently chose TLS 1.2", which is exactly the shape of
    ///   the implicit-TLS defect this change fixed. The *library-wide* default lives on the
    ///   public `IMAPServer`/`SMTPServer` initializers, where choosing it is visible.
    static func makeClientConfiguration(
        certificateVerificationPolicy: MailCertificateVerificationPolicy,
        minimumTLSVersion: MailTLSMinimumVersion
    ) -> TLSConfiguration {
        var configuration = TLSConfiguration.makeClientConfiguration()
        configuration.minimumTLSVersion = minimumTLSVersion.nioTLSVersion
        switch certificateVerificationPolicy {
            case .fullVerification:
                configuration.certificateVerification = .fullVerification
                configuration.trustRoots = .default
            case .noVerification:
                configuration.certificateVerification = .none
            case .customRoots(let roots, let includeSystemRoots):
                let certificates = roots.map(\.nioCertificate)
                configuration.certificateVerification = .fullVerification
                if includeSystemRoots {
                    configuration.trustRoots = .default
                    configuration.additionalTrustRoots = [.certificates(certificates)]
                } else {
                    configuration.trustRoots = .certificates(certificates)
                }
        }
        return configuration
    }

    static func serverHostnameForTLSHandler(host: String) -> String? {
        let normalizedHost = if host.hasPrefix("[") && host.hasSuffix("]") {
            String(host.dropFirst().dropLast())
        } else {
            host
        }

        if (try? SocketAddress(ipAddress: normalizedHost, port: 0)) != nil {
            return nil
        }
        return host
    }
}
