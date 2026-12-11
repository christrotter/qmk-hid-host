// Exports one signing identity (certificate and private key) from the keychain as a password-protected .p12, for
// export-signing-cert.sh. Only the identity whose certificate has the given SHA-1 is exported, unlike
// `security export -t identities`, which exports every identity in the keychain.
//
//   export-signing-cert <sha1> <out.p12>     reads the .p12's password from the first line of stdin
//
// macOS asks for the login keychain's password to allow the key's export.
import Foundation
import Security
import CommonCrypto

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
    exit(1)
}

let args = CommandLine.arguments
guard args.count == 3 else { fail("usage: export-signing-cert <sha1> <out.p12>") }
let wanted = args[1].uppercased()
let out = URL(fileURLWithPath: args[2])
guard let password = readLine(strippingNewline: true), !password.isEmpty else { fail("no password on stdin") }

func sha1(_ data: Data) -> String {
    var digest = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
    data.withUnsafeBytes { _ = CC_SHA1($0.baseAddress, CC_LONG(data.count), &digest) }
    return digest.map { String(format: "%02X", $0) }.joined()
}

let query: [String: Any] = [
    kSecClass as String: kSecClassIdentity,
    kSecMatchLimit as String: kSecMatchLimitAll,
    kSecReturnRef as String: true,
]
var found: CFTypeRef?
guard SecItemCopyMatching(query as CFDictionary, &found) == errSecSuccess, let identities = found as? [SecIdentity] else {
    fail("no identities in the keychain")
}
let identity = identities.first { identity in
    var cert: SecCertificate?
    guard SecIdentityCopyCertificate(identity, &cert) == errSecSuccess, let cert else { return false }
    return sha1(SecCertificateCopyData(cert) as Data) == wanted
}
guard let identity else { fail("no identity with SHA-1 \(wanted) in the keychain") }

var params = SecItemImportExportKeyParameters()
params.version = UInt32(SEC_KEY_IMPORT_EXPORT_PARAMS_VERSION)
params.passphrase = Unmanaged.passRetained(password as CFString)
defer { params.passphrase?.release() }
var exported: CFData?
let status = SecItemExport(identity, .formatPKCS12, [], &params, &exported)
guard status == errSecSuccess, let exported else {
    fail("export failed: \(SecCopyErrorMessageString(status, nil) as String? ?? "status \(status)")")
}
do {
    try (exported as Data).write(to: out, options: .withoutOverwriting)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: out.path)
} catch {
    fail("couldn't write \(out.path): \(error.localizedDescription)")
}
