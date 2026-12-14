import AppKit
import Foundation
import SwiftUI

enum Role: String, CaseIterable, Identifiable {
    case off, leader, follower
    var id: String { rawValue }
    var title: String {
        switch self {
        case .off: return "Выкл"
        case .leader: return "Ведущий"
        case .follower: return "Ведомый"
        }
    }
}

@MainActor
final class SyncEngine: ObservableObject {
    // Настройки
    @Published var role: Role { didSet { roleChanged(from: oldValue) } }
    @Published var twoWay = SyncEngine.load("twoWay", true) { didSet { save("twoWay", twoWay) } }
    @Published var offsetMs = SyncEngine.load("offsetMs", 0.0) { didSet { save("offsetMs", offsetMs) } }
    /// Допуск: пока расхождение меньше, скорость не трогаем.
    @Published var toleranceMs = SyncEngine.load("toleranceMs", 20.0) { didSet { save("toleranceMs", toleranceMs) } }
    @Published var manualHost = SyncEngine.load("manualHost", "") { didSet { save("manualHost", manualHost) } }
    @Published var syncAppVolume = SyncEngine.load("syncAppVolume", true) { didSet { save("syncAppVolume", syncAppVolume) } }
    @Published var syncSystemVolume = SyncEngine.load("syncSystemVolume", true) { didSet { save("syncSystemVolume", syncSystemVolume) } }
    @Published var autoLaunch = SyncEngine.load("autoLaunch", true) { didSet { save("autoLaunch", autoLaunch) } }

    private static func load<T>(_ key: String, _ def: T) -> T {
        UserDefaults.standard.object(forKey: key) as? T ?? def
    }
    private func save(_ key: String, _ value: Any) { UserDefaults.standard.set(value, forKey: key) }

    // Состояние для интерфейса
    @Published private(set) var ymStatus = "Подключение…"
    @Published private(set) var needsRelaunch = false
    @Published private(set) var local: PlayerState?
    @Published private(set) var peerNames: [String] = []
    @Published private(set) var leaderName: String?
    @Published private(set) var driftMs: Double?
    /// Текущая подстройка скорости ведомого (1 = без подстройки).
    @Published private(set) var rate: Double = 1
    @Published private(set) var lastError: String?
    @Published private(set) var updateStatus: String?

    let ym = YandexMusic()
    let link = PeerLink()

    private var busy = false
    private var lastConnectAttempt: TimeInterval = 0
    private var lastPing: TimeInterval = 0
    private var lastManualDial: TimeInterval = 0
    private var launchedOnce = false
    private let debug = ProcessInfo.processInfo.environment["MIRROR_DEBUG"] != nil
    private var lastDebug: TimeInterval = 0

    // Данные ведущего
    private var leader: PlayerState?
    private var leaderStamp: TimeInterval = 0      // по часам ведущего
    private var leaderReceivedAt: TimeInterval = 0 // по нашим часам
    private weak var leaderPeer: Peer?

    // Синхронизация ведомого
    private var syncedTrack: String?
    private var syncedPlaying: Bool?
    private var lastLocal: PlayerState?
    private var lastCommandAt: TimeInterval = 0
    private var lastSeekAt: TimeInterval = 0
    private var checkSeek = false
    private var seekLead: Double = 0.05
    /// Расхождение больше этого исправляем перемоткой, меньше — плавно скоростью.
    private let seekThreshold = 0.25
    /// Максимальное отклонение скорости при подстройке (±2%).
    private let maxRateDelta = 0.02

    init() {
        if Updater.migrateBundleName() {
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
        role = Role(rawValue: UserDefaults.standard.string(forKey: "role") ?? "") ?? .follower
        link.onMessage = { [weak self] m, p in self?.handle(m, from: p) }
        link.onPeersChanged = { [weak self] in self?.peersChanged() }
        Log.write("start version=\(Updater.version) path=\(Bundle.main.bundlePath)")
        link.start()
        Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.tick() }
        }
    }

    // MARK: - Действия из интерфейса

    func connectNow() {
        lastManualDial = Clock.now
        link.connectManually(host: manualHost)
    }

    var myAddresses: [String] {
        var out: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return out }
        defer { freeifaddrs(ifaddr) }
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let a = p.pointee
            guard let sa = a.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: a.ifa_name)
            guard name.hasPrefix("en") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                out.append(String(cString: host))
            }
        }
        return out
    }

    func relaunchYandexMusic() {
        Task {
            ymStatus = "Перезапуск Яндекс Музыки…"
            do { try await ym.launchWithSync() } catch { lastError = error.localizedDescription }
            lastConnectAttempt = 0
        }
    }

    private func roleChanged(from old: Role) {
        UserDefaults.standard.set(role.rawValue, forKey: "role")
        resetFollower()
        Task { await self.resetRate() }
        if role == .leader {
            link.broadcast(Message(kind: .claim, name: link.myName))
            leaderName = link.myName
        } else if role == .off {
            leaderName = nil
        }
    }

    private func resetFollower() {
        leader = nil
        leaderPeer = nil
        syncedTrack = nil
        syncedPlaying = nil
        driftMs = nil
        checkSeek = false
    }

    // MARK: - Сеть

    private func peersChanged() {
        peerNames = link.peers.filter { $0.ready && $0.remoteId != nil }.map(\.name)
        if role == .leader { link.broadcast(Message(kind: .claim, name: link.myName)) }
    }

    private func handle(_ m: Message, from peer: Peer) {
        switch m.kind {
        case .claim:
            if role != .off {
                if role != .follower { role = .follower }
                leaderPeer = peer
                leaderName = m.name ?? peer.name
                syncedTrack = nil
                syncedPlaying = nil
            }
        case .hello:
            // У пира старая версия — отправляем ему свою.
            if peer.version < Updater.version, let pkg = Updater.package() {
                updateStatus = "Отправляю обновление на «\(peer.name)»…"
                Log.write("sending update to \(peer.name)")
                link.send(Message(kind: .update, version: Updater.version, blob: pkg.zip, sig: pkg.sig), to: peer)
            }
        case .update:
            guard let v = m.version, let zip = m.blob, let sig = m.sig, v > Updater.version else { return }
            updateStatus = "Устанавливаю обновление…"
            do { try Updater.install(zip: zip, sig: sig, newVersion: v) } catch {
                updateStatus = error.localizedDescription
            }
        case .state:
            guard role == .follower, let s = m.state, let stamp = m.stamp else { return }
            leader = s
            leaderStamp = stamp
            leaderReceivedAt = Clock.now
            leaderPeer = peer
            leaderName = peer.name
        default:
            break
        }
    }

    // MARK: - Основной цикл (5 раз в секунду)

    private func tick() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }

        let now = Clock.now
        if now - lastPing > 1 {
            lastPing = now
            link.pingAll()
        }
        if now - lastManualDial > 5 {
            lastManualDial = now
            if !manualHost.isEmpty, !link.connectedReady { link.connectManually(host: manualHost) }
            link.retryIfDisconnected()
        }

        if debug, now - lastDebug > 2 {
            lastDebug = now
            fputs("[\(role.rawValue)] ym=\(ymStatus) peers=\(peerNames) leader=\(leaderName ?? "-") track=\(local?.title ?? "-") pos=\(local.map { String(format: "%.1f", $0.position) } ?? "-") drift=\(driftMs.map { String(format: "%.0fms", $0) } ?? "-") rate=\(rate) err=\(lastError ?? "-")\n", stderr)
        }

        guard await ensureConnected() else { return }

        var local: PlayerState, stamp: TimeInterval
        do {
            (local, stamp) = try await ym.state()
            local.systemVolume = SystemVolume.get()
        } catch {
            ym.cdp.disconnect()
            self.local = nil
            ymStatus = "Ищу плеер…"
            return
        }
        self.local = local
        ymStatus = "Подключено"
        defer { lastLocal = local }

        // Скорость, оставшаяся от прошлой подстройки (например, после вылета), возвращаем к обычной.
        if role != .follower || UserDefaults.standard.bool(forKey: "rateTouched") && rate == 1,
           let sp = local.speed, sp != 1, abs(sp - 1) <= maxRateDelta + 0.001 {
            rate = sp
            await resetRate()
        }

        switch role {
        case .off:
            driftMs = nil
        case .leader:
            driftMs = nil
            link.broadcast(Message(kind: .state, state: local, stamp: stamp))
        case .follower:
            await followVolume(local: local)
            await follow(local: local, stamp: stamp)
        }
    }

    private func ensureConnected() async -> Bool {
        if ym.isConnected { return true }
        let now = Clock.now
        guard now - lastConnectAttempt > 2 else { return false }
        lastConnectAttempt = now
        local = nil
        if !ym.isRunning {
            needsRelaunch = false
            if autoLaunch && !launchedOnce {
                launchedOnce = true
                ymStatus = "Запускаю Яндекс Музыку…"
                try? await ym.launchWithSync()
            } else {
                ymStatus = "Яндекс Музыка не запущена"
            }
            return false
        }
        do {
            try await ym.connect()
            needsRelaunch = false
            lastError = nil
            ymStatus = "Подключено"
            return true
        } catch YMError.noPort {
            needsRelaunch = true
            ymStatus = "Нужен перезапуск Яндекс Музыки"
        } catch {
            needsRelaunch = false
            ymStatus = "Ищу плеер…"
        }
        return false
    }

    // MARK: - Логика ведомого

    private func follow(local: PlayerState, stamp: TimeInterval) async {
        let now = Clock.now
        guard let L = leader, let peer = leaderPeer, link.peers.contains(where: { $0 === peer }),
              now - leaderReceivedAt < 3, let trackId = L.trackId else {
            driftMs = nil
            await resetRate()
            return
        }

        // Где сейчас ведущий (с учётом разницы часов и ручной поправки).
        let leaderNow = now + peer.clockOffset
        var expected = L.position
        if L.playing && L.status == "playing" { expected += max(0, leaderNow - leaderStamp) }
        expected += offsetMs / 1000

        let inSync = local.trackId == L.trackId && local.playing == L.playing
        if inSync {
            syncedTrack = local.trackId
            syncedPlaying = local.playing
        } else if twoWay, now - lastCommandAt > 3, userChangedLocally(local) {
            // На этом маке переключили трек или нажали паузу — теперь ведущий он.
            role = .leader
            return
        }

        do {
            if local.trackId != trackId {
                driftMs = nil
                await resetRate()
                guard now - lastCommandAt > 3 else { return }
                lastCommandAt = now
                try await ym.playTrack(id: trackId, play: L.playing)
                lastSeekAt = 0
                checkSeek = false
            } else if local.playing != L.playing {
                driftMs = nil
                await resetRate()
                if local.status == "ended" { return } // трек доиграл, ждём ведущего
                guard now - lastCommandAt > 1 else { return }
                lastCommandAt = now
                if L.playing {
                    try await ym.seek(expected + seekLead)
                    try await ym.resume()
                    lastSeekAt = now
                } else {
                    try await ym.pause()
                }
            } else if L.playing {
                guard local.status == "playing", L.status == "playing" else { driftMs = nil; return }
                let localNow = local.position + (now - stamp) * rate
                let drift = localNow - expected
                driftMs = drift * 1000
                if checkSeek, now - lastSeekAt > 1 {
                    // Учимся, насколько перемотка «опаздывает», чтобы следующая попадала точнее.
                    checkSeek = false
                    if abs(drift) < 1.5 { seekLead = min(1.0, max(-0.3, seekLead - drift * 0.7)) }
                }
                if abs(drift) > seekThreshold {
                    // Большой разрыв (старт трека, сбой сети) — прыгаем перемоткой.
                    if now - lastSeekAt > 2 {
                        await resetRate()
                        try await ym.seek(expected + seekLead)
                        lastSeekAt = Clock.now
                        checkSeek = true
                    }
                } else {
                    // Малый разрыв — чуть ускоряемся или замедляемся, чтобы догнать за ~3 секунды.
                    let tolerance = toleranceMs / 1000
                    var target = rate
                    if abs(drift) > tolerance {
                        target = 1 - min(maxRateDelta, max(-maxRateDelta, drift / 3))
                    } else if abs(drift) < tolerance / 2 {
                        target = 1
                    }
                    if abs(target - rate) >= 0.002 || (target == 1 && rate != 1) {
                        try await setRate(target)
                    }
                }
            } else {
                driftMs = nil
                await resetRate()
                if abs(local.position - L.position) > 1, now - lastSeekAt > 2 {
                    try await ym.seek(L.position)
                    lastSeekAt = now
                }
            }
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func setRate(_ r: Double) async throws {
        let r = (r * 1000).rounded() / 1000
        try await ym.setSpeed(r)
        rate = r
        UserDefaults.standard.set(r != 1, forKey: "rateTouched")
    }

    private func resetRate() async {
        guard rate != 1 else { return }
        try? await setRate(1)
    }

    /// Громкость повторяем за ведущим (ползунок Яндекс Музыки и системную).
    private func followVolume(local: PlayerState) async {
        guard let L = leader, Clock.now - leaderReceivedAt < 3 else { return }
        if syncSystemVolume, let target = L.systemVolume, let mine = local.systemVolume, abs(target - mine) > 0.005 {
            SystemVolume.set(target)
        }
        if syncAppVolume, let target = L.volume, let mine = local.volume, abs(target - mine) > 0.005 {
            try? await ym.setVolume(target)
        }
    }

    /// Изменение пришло от пользователя на этом маке, а не от ведущего и не от автоперехода.
    private func userChangedLocally(_ local: PlayerState) -> Bool {
        guard let L = leader, syncedTrack != nil, local.trackId != nil else { return false }
        let leaderChanged = L.trackId != syncedTrack || L.playing != syncedPlaying
        let localChanged = local.trackId != syncedTrack || local.playing != syncedPlaying
        guard !leaderChanged, localChanged else { return false }
        if local.status == "ended" { return false }
        if let prev = lastLocal, prev.duration > 0, prev.duration - prev.position < 3 { return false }
        return true
    }
}
