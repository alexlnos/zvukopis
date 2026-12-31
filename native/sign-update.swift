// Run on the private release Mac only, after signing and testing the installer.
// Does not create a key, upload a file or create a tag.
import CryptoKit
import Darwin
import Foundation

func stop(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

func sign() throws {
    let args = CommandLine.arguments
    guard args.count == 5, let build = Int(args[2]), (1...10_000_000).contains(build),
          let ext = ["linux-appimage-x64": "AppImage", "linux-deb-x64": "deb",
                     "linux-x64": "flatpak", "windows-x64": "exe"][args[3]],
          args[1].wholeMatch(of: #/(0|[1-9][0-9]{0,4})\.(0|[1-9][0-9]{0,4})\.(0|[1-9][0-9]{0,4})/#) != nil
    else { stop("Usage: swift native/sign-update.swift VERSION BUILD TARGET INSTALLER") }
    let version = args[1], target = args[3]
    let file = URL(fileURLWithPath: args[4])
    let metadata = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
    guard file.lastPathComponent == "Zvukopis-\(version)-\(target).\(ext)",
          metadata.isRegularFile == true, metadata.isSymbolicLink == false,
          let size = metadata.fileSize, (1...1_073_741_824).contains(size)
    else { stop("Invalid installer filename or size.") }
    let secret = URL.applicationSupportDirectory.appending(path: "Zvukopis Release Signing/ed25519.key")
    let descriptor = open(secret.path, O_RDONLY | O_NOFOLLOW)
    guard descriptor >= 0 else { stop("Private signing key unavailable.") }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    var statInfo = stat()
    guard fstat(descriptor, &statInfo) == 0, statInfo.st_uid == getuid(),
          statInfo.st_mode & 0o170777 == 0o100600, statInfo.st_size == 32,
          let raw = try handle.readToEnd() else { stop("Invalid key owner, mode or length.") }
    let key = try Curve25519.Signing.PrivateKey(rawRepresentation: raw)
    guard key.publicKey.rawRepresentation.base64EncodedString() == "lt7wpyeT6GRjJj81KV2N6rWLQL/1eoL5MZtfnOeaIxI="
    else { stop("Key does not match the public key in the desktop updater.") }
    let bytes = try Data(contentsOf: file, options: .mappedIfSafe)
    guard bytes.count == size else { stop("The package changed during signing.") }
    let body: [String: Any] = [
        "target": target, "version": version, "build": build, "size": size,
        "sha256": SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    ]
    let payload = try JSONSerialization.data(withJSONObject: body, options: .sortedKeys)
    let signature = try key.signature(for: payload)
    guard key.publicKey.isValidSignature(signature, for: payload) else { stop("Signature verification failed.") }
    let envelope = ["payload": payload.base64EncodedString(), "signature": signature.base64EncodedString()]
    let manifest = file.deletingLastPathComponent().appending(path: "Zvukopis-\(target).json")
    try JSONSerialization.data(withJSONObject: envelope, options: .sortedKeys).write(to: manifest, options: .atomic)
    print(manifest.lastPathComponent)
}

do { try sign() } catch { stop("Signing failed. Check input and permissions.") }
