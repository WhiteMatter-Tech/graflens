import CryptoKit
import Foundation
import Security

/// The leaf certificate a server presented when the system refused to trust it.
struct ServerCertificate: Equatable, Sendable {
    let host: String
    let subject: String
    /// SHA-256 of the DER certificate, as lowercase hex.
    let fingerprint: String
    let expires: Date?
    let isSelfSigned: Bool
    /// The system's explanation of why validation failed.
    let reason: String

    init(host: String, certificate: SecCertificate, reason: String) {
        self.host = host
        self.reason = reason
        subject = SecCertificateCopySubjectSummary(certificate) as String? ?? "Unknown"
        fingerprint = Self.fingerprint(of: certificate)
        if #available(iOS 18.0, macCatalyst 18.0, macOS 15.0, *) {
            expires = SecCertificateCopyNotValidAfterDate(certificate) as Date?
        } else {
            expires = nil
        }
        let issuer = SecCertificateCopyNormalizedIssuerSequence(certificate) as Data?
        isSelfSigned = issuer != nil && issuer == SecCertificateCopyNormalizedSubjectSequence(certificate) as Data?
    }

    static func fingerprint(of certificate: SecCertificate) -> String {
        SHA256.hash(data: SecCertificateCopyData(certificate) as Data).map { String(format: "%02x", $0) }.joined()
    }

    /// `AB:CD:…`, matching `openssl x509 -fingerprint -sha256` and browsers.
    static func display(_ fingerprint: String) -> String {
        stride(from: 0, to: fingerprint.count, by: 2).map { offset in
            let start = fingerprint.index(fingerprint.startIndex, offsetBy: offset)
            return fingerprint[start...].prefix(2).uppercased()
        }.joined(separator: ":")
    }
}

/// Accepts exactly one otherwise-untrusted certificate, for one connection's own
/// host and port. Everything else, including sign-in providers on other hosts,
/// gets the system's normal validation.
final class ServerTrustPolicy: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let baseURL: URL?
    private let host: String?
    private let port: Int
    private let acceptedFingerprint: String?
    private let lock = NSLock()
    private var presented: SecCertificate?

    init(connection: ServerConnection) {
        let url = connection.baseURL
        baseURL = url
        host = url?.scheme == "https" ? url?.host.map(Self.normalized) : nil
        port = url?.port ?? 443
        acceptedFingerprint = connection.certificateFingerprint
    }

    private static func normalized(_ host: String) -> String {
        host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    }

    // Let the sign-in sheet handle external providers. API requests stay under
    // the configured Grafana prefix, including after a same-host redirect.
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard !(task is URLSessionWebSocketTask), task.originalRequest?.httpMethod == "GET",
              let baseURL, let destination = request.url, ServerConnection.contains(destination, in: baseURL)
        else { return completionHandler(nil) }
        completionHandler(request)
    }

    func respond(to challenge: URLAuthenticationChallenge) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              Self.normalized(space.host) == host, space.port == port,
              let trust = space.serverTrust,
              let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first else {
            return (.performDefaultHandling, nil)
        }
        lock.withLock { presented = leaf }
        guard let acceptedFingerprint, ServerCertificate.fingerprint(of: leaf) == acceptedFingerprint else {
            return (.performDefaultHandling, nil)
        }
        return (.useCredential, URLCredential(trust: trust))
    }

    /// The certificate behind a validation failure, or nil for any other error.
    func rejectedCertificate(for error: Error) -> ServerCertificate? {
        guard let error = error as? URLError, let host,
              [.serverCertificateUntrusted, .serverCertificateHasBadDate,
               .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid].contains(error.code),
              // A redirect elsewhere can fail too; never offer to accept that server.
              let failed = error.failingURL, let baseURL, ServerConnection.sameOrigin(failed, baseURL),
              let leaf = lock.withLock({ presented }) else { return nil }
        return ServerCertificate(host: host, certificate: leaf, reason: error.localizedDescription)
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let (disposition, credential) = respond(to: challenge)
        completionHandler(disposition, credential)
    }
}
