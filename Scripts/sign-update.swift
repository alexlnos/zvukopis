import CryptoKit
import Darwin
import Foundation

// Release tooling only. Nothing under the signing directory is packaged.
let directory = URL.applicationSupportDirectory.appending(path: "Zvukopis Release Signing")
let secret = directory.appending(path: "ed25519.key")
let fm = FileManager.default

func fail(_ reason: String) -> Never {
    FileHandle.standardError.write(Data("Signing failed: \(reason)\n".utf8))
    exit(1)
}

func run() throws {
    let args = CommandLine.arguments
    guard args.count == 2 else { fail("Use --create-key once or pass the release ZIP path.") }
    if args[1] == "--create-key" {
        try fm.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let key = Curve25519.Signing.PrivateKey()
        let fd = open(secret.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { fail("Cannot create the private key. Existing keys are never overwritten.") }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try file.write(contentsOf: key.rawRepresentation)
        try file.synchronize()
        try file.close()
        print("Public key:", key.publicKey.rawRepresentation.base64EncodedString())
        return
    }
    guard let attributes = try? fm.attributesOfItem(atPath: secret.path),
        attributes[.type] as? FileAttributeType == .typeRegular,
        (attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600
    else { fail("A private release key with permissions 0600 is required.") }
    let key = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(contentsOf: secret))
    let zip = URL(fileURLWithPath: args[1])
    let plist = try Data(contentsOf: URL(fileURLWithPath: "Resources/Info.plist"))
    guard let info = try PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any],
        let version = info["CFBundleShortVersionString"] as? String,
        let build = Int(info["CFBundleVersion"] as? String ?? ""),
        let system = info["LSMinimumSystemVersion"] as? String,
        info["CFBundleIdentifier"] as? String == "ru.zvukopis.mac",
        zip.lastPathComponent == "Zvukopis-\(version)-arm64.zip",
        info["ZvukopisUpdatePublicKey"] as? String == key.publicKey.rawRepresentation.base64EncodedString()
    else { fail("The ZIP, app metadata and release key must match.") }
    let archive = try Data(contentsOf: zip, options: .mappedIfSafe)
    let body: [String: Any] = [
        "version": version, "build": build, "minimumSystem": system, "size": archive.count,
        "sha256": SHA256.hash(data: archive).map { String(format: "%02x", $0) }.joined(),
    ]
    let payload = try JSONSerialization.data(withJSONObject: body, options: .sortedKeys)
    let envelope = [
        "payload": payload.base64EncodedString(),
        "signature": try key.signature(for: payload).base64EncodedString(),
    ]
    let url = zip.deletingLastPathComponent().appending(path: "Zvukopis-update.json")
    try JSONSerialization.data(withJSONObject: envelope, options: .sortedKeys).write(to: url, options: .atomic)
    print("Signed update manifest:", url.lastPathComponent)
}

do { try run() } catch { fail("Check the release files, signing key and disk permissions.") }
