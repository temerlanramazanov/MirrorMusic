// Ключ для подписи обновлений Mirror Music (ECDSA P-256).
//   keytool genkey <key>                  — создать приватный ключ
//   keytool pub <key>                     — публичный ключ в base64
//   keytool sign <key> <zip> <version>    — подпись (raw) в stdout
import CryptoKit
import Foundation

func die(_ s: String) -> Never {
    FileHandle.standardError.write(Data((s + "\n").utf8))
    exit(1)
}

let a = CommandLine.arguments
guard a.count >= 3 else { die("usage: keytool genkey|pub|sign <key> [zip version]") }
let keyURL = URL(fileURLWithPath: a[2])

func loadKey() -> P256.Signing.PrivateKey {
    guard let d = try? Data(contentsOf: keyURL), let k = try? P256.Signing.PrivateKey(rawRepresentation: d) else {
        die("не удалось прочитать ключ \(keyURL.path)")
    }
    return k
}

switch a[1] {
case "genkey":
    let k = P256.Signing.PrivateKey()
    try FileManager.default.createDirectory(at: keyURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try k.rawRepresentation.write(to: keyURL, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyURL.path)
case "pub":
    print(loadKey().publicKey.rawRepresentation.base64EncodedString())
case "sign":
    guard a.count == 5, let zip = try? Data(contentsOf: URL(fileURLWithPath: a[3])) else { die("sign <key> <zip> <version>") }
    let sig = try loadKey().signature(for: zip + Data(a[4].utf8))
    FileHandle.standardOutput.write(sig.rawRepresentation)
default:
    die("неизвестная команда \(a[1])")
}
