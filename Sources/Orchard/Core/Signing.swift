import Foundation
import Security

/// A development team whose Apple Development certificate is in this Mac's keychain. Orchard
/// itself is signed ad hoc; a pipeline that builds Orchard can sign it with one of these
/// instead (`PipelineConfig.signingTeam`). The team ID stays in the user's settings, never in the
/// repository.
struct SigningTeam: Hashable, Sendable, Identifiable {
    /// The team ID (the certificate's organizational unit), what `DEVELOPMENT_TEAM` takes.
    var id: String
    /// The certificate's organization: the team's or the person's name.
    var name: String

    var label: String { "\(name) (\(id))" }

    /// The teams of the Apple Development identities (certificate and private key) in the
    /// keychain, by name. Reads only the certificates, so the keychain never asks for a password.
    static func installed() -> [SigningTeam] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassIdentity,
            kSecReturnRef as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let identities = result as? [SecIdentity] else { return [] }
        let certificates = identities.compactMap { identity -> Certificate? in
            var certificate: SecCertificate?
            guard SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess, let certificate,
                  let subject = subject(of: certificate) else { return nil }
            return Certificate(subject: subject, expires: expiry(of: certificate))
        }
        return teams(from: certificates)
    }

    /// What `teams(from:)` needs of a certificate: its subject (keys `CN`, `OU`, `O`) and when it
    /// expires.
    struct Certificate {
        var subject: [String: String]
        var expires: Date?
    }

    /// One team per team ID; only Apple Development certificates that haven't expired count,
    /// since those are what automatic signing uses.
    static func teams(from certificates: [Certificate], now: Date = Date()) -> [SigningTeam] {
        var teams: [String: SigningTeam] = [:]
        for certificate in certificates where certificate.expires.map({ $0 > now }) ?? true {
            let subject = certificate.subject
            guard subject["CN"]?.hasPrefix("Apple Development:") == true,
                  let id = subject["OU"], !id.isEmpty else { continue }
            teams[id] = SigningTeam(id: id, name: subject["O"] ?? id)
        }
        return teams.values.sorted { ($0.name, $0.id) < ($1.name, $1.id) }
    }

    private static func expiry(of certificate: SecCertificate) -> Date? {
        let key = kSecOIDX509V1ValidityNotAfter
        guard let values = SecCertificateCopyValues(certificate, [key] as CFArray, nil) as? [CFString: Any],
              let entry = values[key] as? [CFString: Any],
              let seconds = entry[kSecPropertyKeyValue] as? NSNumber else { return nil }
        return Date(timeIntervalSinceReferenceDate: seconds.doubleValue)
    }

    private static func subject(of certificate: SecCertificate) -> [String: String]? {
        let key = kSecOIDX509V1SubjectName
        guard let values = SecCertificateCopyValues(certificate, [key] as CFArray, nil) as? [CFString: Any],
              let entry = values[key] as? [CFString: Any],
              let fields = entry[kSecPropertyKeyValue] as? [[CFString: Any]] else { return nil }
        let names: [String: String] = [
            kSecOIDCommonName as String: "CN",
            kSecOIDOrganizationalUnitName as String: "OU",
            kSecOIDOrganizationName as String: "O",
        ]
        var subject: [String: String] = [:]
        for field in fields {
            guard let label = field[kSecPropertyKeyLabel] as? String, let name = names[label],
                  let value = field[kSecPropertyKeyValue] as? String else { continue }
            subject[name] = value
        }
        return subject
    }
}

extension Xcode {
    /// Whether the project `container` in `repo` builds the app with `bundleIdentifier`, read
    /// from its project file without running xcodebuild. A workspace or a package never does:
    /// Orchard is a plain project.
    static func builds(bundleIdentifier: String, container: String?, in repo: URL) -> Bool {
        guard let container, container.hasSuffix(".xcodeproj") else { return false }
        let file = repo.appendingPathComponent(container).appendingPathComponent("project.pbxproj")
        guard let project = try? String(contentsOf: file, encoding: .utf8) else { return false }
        return project.contains("PRODUCT_BUNDLE_IDENTIFIER = \(bundleIdentifier);")
    }

    /// Build settings that sign with `team`'s Apple Development certificate instead of the
    /// project's own signing. No provisioning profile is needed for a Mac app without
    /// capabilities, so no `-allowProvisioningUpdates`.
    static func signingOverrides(team: String) -> [String] {
        ["DEVELOPMENT_TEAM=\(team)", "CODE_SIGN_STYLE=Automatic", "CODE_SIGN_IDENTITY=Apple Development"]
    }
}
