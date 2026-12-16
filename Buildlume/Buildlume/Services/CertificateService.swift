import AppKit
import Foundation
import Security
import UniformTypeIdentifiers

/// Discovers and imports code-signing certificates from the login keychain.
@MainActor
final class CertificateStore: ObservableObject {
    @Published private(set) var identities: [SigningIdentity] = []
    @Published private(set) var isRefreshing = false
    @Published private(set) var isImporting = false
    @Published private(set) var importMessage: String?
    @Published var lastError: String?

    func refresh() async {
        isRefreshing = true
        lastError = nil
        defer { isRefreshing = false }
        do {
            identities = try await Self.scan()
        } catch {
            lastError = error.localizedDescription
            identities = []
        }
    }

    func importCertificate() async {
        guard !isImporting else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ["p12", "pfx", "cer", "pem"].compactMap { UTType(filenameExtension: $0) }
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.prompt = "Import"
        guard panel.runModal() == .OK, let url = panel.url else { return }

        isImporting = true
        defer { isImporting = false }
        lastError = nil
        importMessage = nil
        do {
            try await Task.detached(priority: .userInitiated) {
                try Self.importIntoLoginKeychain(fileURL: url)
            }.value
            await refresh()
            if ["p12", "pfx"].contains(url.pathExtension.lowercased()) {
                importMessage = "PKCS#12 file imported. macOS manages access to the private key."
            } else {
                importMessage = "Certificate imported. A matching private key is required for signing."
            }
        } catch is CancellationError {
            return
        } catch {
            lastError = error.localizedDescription
        }
    }

    // MARK: - Static helpers

    nonisolated static func scan() async throws -> [SigningIdentity] {
        var lines: [String] = []
        for try await line in ShellRunner.stream(command: "/usr/bin/security",
                                                 arguments: ["find-identity", "-v", "-p", "codesigning"]) {
            lines.append(line)
        }
        var identities: [SigningIdentity] = []
        let pattern = #"^\s*\d+\)\s+([0-9A-Fa-f]{40})\s+"(.+)"$"#
        let regex = try? NSRegularExpression(pattern: pattern)
        for line in lines {
            let range = NSRange(line.startIndex..., in: line)
            guard let regex, let match = regex.firstMatch(in: line, range: range),
                  let hashRange = Range(match.range(at: 1), in: line),
                  let nameRange = Range(match.range(at: 2), in: line)
            else { continue }
            let hash = String(line[hashRange])
            let name = String(line[nameRange])
            let certificate = try? await certificateInfo(commonName: name, fingerprint: hash)
            identities.append(SigningIdentity(hash: hash, name: name,
                expirationDate: certificate?.expiration, certificateTeamID: certificate?.team))
        }
        return identities
    }

    nonisolated private static func certificateInfo(commonName: String, fingerprint: String) async throws -> (expiration: Date?, team: String?)? {
        let pemLines = try await ShellRunner.collect(
            command: "/usr/bin/security",
            arguments: ["find-certificate", "-c", commonName, "-p", "-a"]
        )
        let end = "-----END CERTIFICATE-----"
        let start = "-----BEGIN CERTIFICATE-----"
        let candidates = pemLines.joined(separator: "\n").components(separatedBy: end)
        guard let matching = candidates.first(where: { candidate in
            guard let body = candidate.components(separatedBy: start).last,
                  let data = Data(base64Encoded: body, options: .ignoreUnknownCharacters) else { return false }
            return SigningIdentity.fingerprint(of: data).caseInsensitiveCompare(fingerprint) == .orderedSame
        }) else { return nil }
        let pem = matching.trimmingCharacters(in: .whitespacesAndNewlines) + "\n" + end + "\n"

        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).pem")
        defer { try? FileManager.default.removeItem(at: temp) }
        try pem.write(to: temp, atomically: true, encoding: .utf8)

        let out = try await ShellRunner.collect(
            command: "/usr/bin/openssl",
            arguments: ["x509", "-in", temp.path, "-noout", "-enddate", "-subject", "-nameopt", "RFC2253"]
        )
        guard let line = out.first(where: { $0.hasPrefix("notAfter=") }) else { return nil }
        let dateString = String(line.dropFirst("notAfter=".count))
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MMM d HH:mm:ss yyyy zzz"
        let subject = out.first { $0.hasPrefix("subject=") } ?? ""
        let expression = try NSRegularExpression(pattern: #"(?:^subject=\s*|,)OU=([A-Z0-9]{10})(?:,|$)"#)
        let match = expression.firstMatch(in: subject, range: NSRange(subject.startIndex..., in: subject))
        let team = match.flatMap { Range($0.range(at: 1), in: subject) }.map { String(subject[$0]) }
        return (formatter.date(from: dateString), team)
    }

    private nonisolated static func importIntoLoginKeychain(fileURL: URL) throws {
        let path = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Keychains/login.keychain-db").path
        var keychain: SecKeychain?
        try checkImportStatus(SecKeychainOpen(path, &keychain))
        guard let keychain else { throw BuildError.generic("The login keychain is unavailable.") }
        _ = try importItems(from: fileURL, into: keychain)
    }

    /// A nil destination decodes the items in memory. Interactive imports let
    /// Security request the PKCS#12 passphrase through the system dialog.
    nonisolated static func importItems(from fileURL: URL, into keychain: SecKeychain?,
                                        passphrase: String? = nil) throws -> [AnyObject] {
        let data = try Data(contentsOf: fileURL)
        let ext = fileURL.pathExtension.lowercased()
        let isIdentity = ext == "p12" || ext == "pfx"
        guard isIdentity || ext == "cer" || ext == "pem" else {
            throw BuildError.generic("Select a PKCS#12 identity or an X.509 certificate.")
        }
        var format: SecExternalFormat = isIdentity ? .formatPKCS12 : .formatX509Cert
        var itemType: SecExternalItemType = isIdentity ? .itemTypeAggregate : .itemTypeCertificate
        var parameters = SecItemImportExportKeyParameters()
        parameters.version = UInt32(SEC_KEY_IMPORT_EXPORT_PARAMS_VERSION)
        let password = passphrase.map { $0 as CFString }
        if isIdentity, let password {
            parameters.passphrase = .passUnretained(password)
        } else if isIdentity {
            parameters.flags = .securePassphrase
        }
        var items: CFArray?
        let status = withExtendedLifetime(password) {
            SecItemImport(data as CFData, fileURL.lastPathComponent as CFString, &format, &itemType,
                          [], &parameters, keychain, &items)
        }
        try checkImportStatus(status)
        return (items as? [AnyObject]) ?? []
    }

    private nonisolated static func checkImportStatus(_ status: OSStatus) throws {
        if status == errSecUserCanceled { throw CancellationError() }
        guard status == errSecSuccess else {
            let message = SecCopyErrorMessageString(status, nil) as String? ?? "Security error \(status)."
            throw BuildError.generic(message)
        }
    }
}
