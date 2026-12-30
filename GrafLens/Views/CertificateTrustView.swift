import SwiftUI

/// A connection attempt stopped by a certificate the user may choose to accept.
struct CertificateTrustRequest: Identifiable {
    let id = UUID()
    let connection: ServerConnection
    let certificate: ServerCertificate

    var replacesAcceptedCertificate: Bool { connection.certificateFingerprint != nil }
    var acceptedConnection: ServerConnection {
        var accepted = connection
        accepted.certificateFingerprint = certificate.fingerprint
        return accepted
    }
}

struct CertificateTrustView: View {
    let request: CertificateTrustRequest
    let onTrust: (ServerConnection) -> Void
    @Environment(\.dismiss) private var dismiss

    private var certificate: ServerCertificate { request.certificate }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Label {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(request.replacesAcceptedCertificate ? "The certificate has changed" : "This server can’t be verified")
                                .font(.headline)
                            Text(request.replacesAcceptedCertificate
                                 ? "\(certificate.host) is not using the certificate you accepted before. Continue only if you know it was replaced; otherwise someone may be intercepting the connection."
                                 : "Someone could be impersonating \(certificate.host) to read your token and data. Continue only if you recognize this certificate.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: "exclamationmark.shield.fill").foregroundStyle(.red)
                    }
                    .padding(.vertical, 4)
                }

                Section("Certificate") {
                    LabeledContent("Server", value: certificate.host)
                    LabeledContent("Issued to", value: certificate.subject)
                    LabeledContent("Self-signed", value: certificate.isSelfSigned ? "Yes" : "No")
                    if let expires = certificate.expires {
                        LabeledContent(expires < Date() ? "Expired" : "Expires", value: expires.formatted(date: .abbreviated, time: .shortened))
                    }
                }

                Section {
                    Text(ServerCertificate.display(certificate.fingerprint))
                        .font(.footnote.monospaced())
                        .textSelection(.enabled)
                } header: {
                    Text("SHA-256 fingerprint")
                } footer: {
                    Text("Compare this with the fingerprint shown on the server. GrafLens will accept only this certificate, only for this connection.")
                }

                Section("Validation error") {
                    Text(certificate.reason).font(.callout).foregroundStyle(.secondary)
                }

                Section {
                    Button("Trust This Certificate", role: .destructive) {
                        dismiss()
                        onTrust(request.acceptedConnection)
                    }
                }
            }
            .navigationTitle("Untrusted Certificate")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }
}
