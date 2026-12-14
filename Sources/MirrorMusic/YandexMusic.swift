import AppKit
import Foundation

struct PlayerState: Codable, Equatable {
    var trackId: String?
    var title: String?
    var artist: String?
    var position: Double
    var duration: Double
    var playing: Bool
    var status: String?
    /// Ползунок громкости в Яндекс Музыке, 0…1.
    var volume: Double?
    /// Системная громкость мака, 0…1 (заполняет Mirror Music, не плеер).
    var systemVolume: Double?
    var systemMuted: Bool?
    /// Скорость воспроизведения (1 = обычная).
    var speed: Double?
    /// Какой пресет Mirror Music сейчас реально включён в плеере.
    var eq: String?
    /// Какой пресет выбран в Mirror Music (источник передаёт его зеркалу).
    var eqWanted: String?
}

enum YMError: LocalizedError {
    case noPort, noPlayer, timeout, disconnected
    case cdp(String), js(String)

    var errorDescription: String? {
        switch self {
        case .noPort: return "Яндекс Музыка запущена без порта синхронизации"
        case .noPlayer: return "Плеер в Яндекс Музыке не найден"
        case .timeout: return "Яндекс Музыка не отвечает"
        case .disconnected: return "Соединение с Яндекс Музыкой потеряно"
        case .cdp(let m): return "DevTools: \(m)"
        case .js(let m): return m
        }
    }
}

/// Минимальный клиент Chrome DevTools Protocol: одна вкладка, только Runtime.evaluate.
@MainActor
final class CDPClient {
    let port: Int
    private var ws: URLSessionWebSocketTask?
    private var seq = 0
    private var waiters: [Int: CheckedContinuation<Any?, Error>] = [:]
    private let session = URLSession(configuration: .ephemeral)

    var isConnected: Bool { ws != nil }

    init(port: Int) { self.port = port }

    func portIsOpen() async -> Bool {
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/json/version")!)
        req.timeoutInterval = 1
        return (try? await session.data(for: req)) != nil
    }

    /// Подключается к той странице приложения, где найден плеер.
    func connect(probe: String) async throws {
        disconnect()
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/json/list")!)
        req.timeoutInterval = 2
        guard let (data, _) = try? await session.data(for: req) else { throw YMError.noPort }
        let list = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] ?? []
        for page in list where (page["type"] as? String) == "page" {
            guard let s = page["webSocketDebuggerUrl"] as? String, let url = URL(string: s) else { continue }
            open(url)
            if let found = try? await eval(probe) as? Bool, found { return }
            disconnect()
        }
        throw YMError.noPlayer
    }

    func disconnect() {
        ws?.cancel(with: .goingAway, reason: nil)
        ws = nil
        let w = waiters
        waiters.removeAll()
        w.values.forEach { $0.resume(throwing: YMError.disconnected) }
    }

    func eval(_ expression: String, timeout: TimeInterval = 6) async throws -> Any? {
        guard let ws else { throw YMError.disconnected }
        seq += 1
        let id = seq
        let msg: [String: Any] = [
            "id": id,
            "method": "Runtime.evaluate",
            "params": ["expression": expression, "returnByValue": true, "awaitPromise": true],
        ]
        let text = String(data: try JSONSerialization.data(withJSONObject: msg), encoding: .utf8)!
        return try await withCheckedThrowingContinuation { cont in
            waiters[id] = cont
            ws.send(.string(text)) { [weak self] err in
                guard let err else { return }
                Task { @MainActor in self?.waiters.removeValue(forKey: id)?.resume(throwing: err) }
            }
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(timeout))
                self?.waiters.removeValue(forKey: id)?.resume(throwing: YMError.timeout)
            }
        }
    }

    private func open(_ url: URL) {
        let task = session.webSocketTask(with: url)
        task.maximumMessageSize = 16 << 20
        ws = task
        task.resume()
        receive(task)
    }

    private func receive(_ task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            Task { @MainActor in
                guard let self, self.ws === task else { return }
                switch result {
                case .failure:
                    self.disconnect()
                case .success(let message):
                    self.handle(message)
                    self.receive(task)
                }
            }
        }
    }

    private func handle(_ message: URLSessionWebSocketTask.Message) {
        let data: Data?
        switch message {
        case .string(let s): data = s.data(using: .utf8)
        case .data(let d): data = d
        @unknown default: data = nil
        }
        guard let data,
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let id = obj["id"] as? Int,
              let cont = waiters.removeValue(forKey: id) else { return }
        if let err = obj["error"] as? [String: Any] {
            cont.resume(throwing: YMError.cdp(err["message"] as? String ?? "ошибка"))
        } else if let r = obj["result"] as? [String: Any] {
            if let ex = r["exceptionDetails"] as? [String: Any] {
                let desc = (ex["exception"] as? [String: Any])?["description"] as? String
                cont.resume(throwing: YMError.js(desc ?? ex["text"] as? String ?? "ошибка JS"))
            } else {
                cont.resume(returning: (r["result"] as? [String: Any])?["value"])
            }
        } else {
            cont.resume(returning: nil)
        }
    }
}

/// Управление приложением «Яндекс Музыка».
@MainActor
final class YandexMusic {
    static let bundleId = "ru.yandex.desktop.music"
    static let port = 9229

    let cdp = CDPClient(port: YandexMusic.port)

    var isRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleId).isEmpty
    }

    var isConnected: Bool { cdp.isConnected }

    private func call(_ js: String) -> String {
        InjectJS.source + "\n" + js
    }

    func connect() async throws {
        if !(await cdp.portIsOpen()) { throw YMError.noPort }
        try await cdp.connect(probe: call("!!window.__ymSync.player()"))
    }

    /// Состояние плеера и момент (по локальным часам), к которому оно относится.
    func state() async throws -> (PlayerState, TimeInterval, TimeInterval) {
        let t0 = Clock.now
        guard let json = try await cdp.eval(call("window.__ymSync.state()")) as? String else { throw YMError.noPlayer }
        let t1 = Clock.now
        struct Raw: Decodable { var ok: Bool }
        let data = Data(json.utf8)
        guard try JSONDecoder().decode(Raw.self, from: data).ok else { throw YMError.noPlayer }
        return (try JSONDecoder().decode(PlayerState.self, from: data), (t0 + t1) / 2, t1 - t0)
    }

    func playTrack(id: String, play: Bool) async throws {
        let idJS = String(data: try JSONEncoder().encode(id), encoding: .utf8)!
        _ = try await cdp.eval(call("window.__ymSync.playTrack(\(idJS), \(play))"), timeout: 15)
    }

    func seek(_ seconds: Double) async throws {
        _ = try await cdp.eval(call("window.__ymSync.seek(\(seconds))"))
    }

    func resume() async throws { _ = try await cdp.eval(call("window.__ymSync.resume()")) }
    func pause() async throws { _ = try await cdp.eval(call("window.__ymSync.pause()")) }
    func setSpeed(_ v: Double) async throws { _ = try await cdp.eval(call("window.__ymSync.setSpeed(\(v))")) }
    func setVolume(_ v: Double) async throws { _ = try await cdp.eval(call("window.__ymSync.setVolume(\(v))")) }

    /// Включает пресет (или nil — вернуть эквалайзер Яндекс Музыки как был). false — звуковой тракт ещё не готов.
    func setEQ(_ preset: EQPreset?) async throws -> Bool {
        let idJS = String(data: try JSONEncoder().encode(preset?.id ?? ""), encoding: .utf8)!
        let gains = preset.map { "[" + $0.gains.map { String($0) }.joined(separator: ",") + "]" } ?? "null"
        return (try await cdp.eval(call("window.__ymSync.setEQ(\(idJS), \(gains))"))) as? Bool ?? false
    }

    /// Запускает (или перезапускает) Яндекс Музыку с открытым локальным портом DevTools.
    func launchWithSync() async throws {
        cdp.disconnect()
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleId)
        running.forEach { $0.terminate() }
        for _ in 0..<40 where running.contains(where: { !$0.isTerminated }) {
            try await Task.sleep(for: .milliseconds(250))
        }
        running.filter { !$0.isTerminated }.forEach { $0.forceTerminate() }
        try await Task.sleep(for: .milliseconds(500))

        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.bundleId) else {
            throw YMError.js("Приложение «Яндекс Музыка» не найдено")
        }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.arguments = ["--remote-debugging-port=\(Self.port)"]
        cfg.activates = false
        _ = try await NSWorkspace.shared.openApplication(at: url, configuration: cfg)
    }
}

enum Clock {
    /// Монотонные часы без подкрутки NTP: системные часы macOS время от времени
    /// подгоняет на десятки миллисекунд, и расхождение из-за этого «прыгало».
    /// Сравниваются они между маками только через поправку из пингов.
    static var now: TimeInterval { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9 }
}
