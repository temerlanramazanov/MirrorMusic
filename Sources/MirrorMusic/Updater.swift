import AppKit
import ServiceManagement
import CryptoKit
import Foundation

/// Автообновление по локальной сети.
/// Новая сборка (zip + подпись) лежит в ~/Library/Application Support/YMSync/update.
/// Мак с более новой версией отправляет её пиру; тот проверяет подпись ключом
/// из UpdateKey.swift, ставит новую версию на место старой и перезапускается.
enum Updater {
    static let appName = "Mirror Music.app"

    static var version: Int {
        Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "") ?? 0
    }

    static var versionLabel: String {
        let s = String(version)
        guard s.count == 14 else { return s }
        let c = Array(s)
        return "\(String(c[6...7])).\(String(c[4...5])) \(String(c[8...9])):\(String(c[10...11]))"
    }

    static var dir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("YMSync/update", isDirectory: true)
    }

    /// Пакет текущей версии, если он есть (чтобы раздать его пирам).
    static func package() -> (zip: Data, sig: Data)? {
        guard let v = try? String(contentsOf: dir.appendingPathComponent("version"), encoding: .utf8),
              Int(v.trimmingCharacters(in: .whitespacesAndNewlines)) == version,
              let zip = try? Data(contentsOf: dir.appendingPathComponent("YMSync.zip")),
              let sig = try? Data(contentsOf: dir.appendingPathComponent("YMSync.sig")),
              verify(zip: zip, sig: sig, version: version) else { return nil }
        return (zip, sig)
    }

    static func verify(zip: Data, sig: Data, version: Int) -> Bool {
        guard let keyData = Data(base64Encoded: UpdateKey.publicKey),
              let key = try? P256.Signing.PublicKey(rawRepresentation: keyData),
              let s = try? P256.Signing.ECDSASignature(rawRepresentation: sig) else { return false }
        return key.isValidSignature(s, for: zip + Data(String(version).utf8))
    }

    /// Можно ли заменить приложение на месте (не из DMG и не из «карантинной» копии).
    static var canSelfUpdate: Bool {
        let path = Bundle.main.bundlePath
        guard !path.contains("/AppTranslocation/"), !path.hasPrefix("/Volumes/") else { return false }
        return FileManager.default.isWritableFile(atPath: (path as NSString).deletingLastPathComponent)
    }

    enum UpdateError: LocalizedError {
        case badSignature, notNewer, cannotReplace, badBundle
        var errorDescription: String? {
            switch self {
            case .badSignature: return "Обновление отклонено: неверная подпись"
            case .notNewer: return "Обновление не новее текущей версии"
            case .cannotReplace: return "Перенеси Mirror Music в «Программы», чтобы он мог обновляться"
            case .badBundle: return "Повреждённый пакет обновления"
            }
        }
    }

    static func install(zip: Data, sig: Data, newVersion: Int) throws {
        guard newVersion > version else { throw UpdateError.notNewer }
        guard verify(zip: zip, sig: sig, version: newVersion) else { throw UpdateError.badSignature }
        guard canSelfUpdate else { throw UpdateError.cannotReplace }

        let fm = FileManager.default
        // Сохраняем пакет, чтобы потом самим раздавать его дальше.
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try zip.write(to: dir.appendingPathComponent("YMSync.zip"), options: .atomic)
        try sig.write(to: dir.appendingPathComponent("YMSync.sig"), options: .atomic)
        try String(newVersion).write(to: dir.appendingPathComponent("version"), atomically: true, encoding: .utf8)

        let tmp = fm.temporaryDirectory.appendingPathComponent("ymsync-update-\(newVersion)", isDirectory: true)
        try? fm.removeItem(at: tmp)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        let zipURL = tmp.appendingPathComponent("YMSync.zip")
        try zip.write(to: zipURL)
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        unzip.arguments = ["-x", "-k", zipURL.path, tmp.path]
        try unzip.run()
        unzip.waitUntilExit()

        // В пакете может лежать как «Mirror Music.app», так и старое «YMSync.app».
        guard let newAppName = try? fm.contentsOfDirectory(atPath: tmp.path).first(where: { $0.hasSuffix(".app") }) else {
            throw UpdateError.badBundle
        }
        let newApp = tmp.appendingPathComponent(newAppName)
        guard unzip.terminationStatus == 0,
              let info = NSDictionary(contentsOf: newApp.appendingPathComponent("Contents/Info.plist")),
              info["CFBundleIdentifier"] as? String == Bundle.main.bundleIdentifier,
              Int(info["CFBundleVersion"] as? String ?? "") == newVersion else { throw UpdateError.badBundle }

        // После выхода приложения меняем бандл и запускаем новую версию.
        let script = """
        while kill -0 "$1" 2>/dev/null; do sleep 0.2; done
        rm -rf "$2.old"
        mv "$2" "$2.old" && mv "$3" "$5" && rm -rf "$2.old"
        xattr -dr com.apple.quarantine "$5" 2>/dev/null
        open "$5"
        rm -rf "$4"
        """
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        let dest = (Bundle.main.bundlePath as NSString).deletingLastPathComponent + "/" + appName
        p.arguments = ["-c", script, "sh", String(getpid()), Bundle.main.bundlePath, newApp.path, tmp.path, dest]
        try p.run()
        NSApp.terminate(nil)
    }

    /// Старая установка «YMSync.app» переименовывает себя в «Mirror Music.app» и перезапускается.
    /// Возвращает true, если идёт перезапуск.
    static func migrateBundleName() -> Bool {
        let fm = FileManager.default
        if SMAppService.mainApp.status == .enabled {
            UserDefaults.standard.set(true, forKey: "loginItemWanted")
        }
        let path = Bundle.main.bundlePath
        let dest = (path as NSString).deletingLastPathComponent + "/" + appName
        if (path as NSString).lastPathComponent == appName {
            if UserDefaults.standard.bool(forKey: "loginItemWanted"), SMAppService.mainApp.status != .enabled {
                try? SMAppService.mainApp.register()
            }
            return false
        }
        guard canSelfUpdate, (path as NSString).lastPathComponent == "YMSync.app", !fm.fileExists(atPath: dest) else { return false }
        do {
            try? SMAppService.mainApp.unregister()
            try fm.moveItem(atPath: path, toPath: dest)
            Log.write("renamed bundle to \(dest)")
        } catch {
            Log.write("rename failed: \(error)")
            return false
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "while kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done; open \"$2\"", "sh", String(getpid()), dest]
        try? p.run()
        return true
    }
}
