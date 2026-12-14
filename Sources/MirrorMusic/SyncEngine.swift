import AppKit
import Foundation
import SwiftUI

enum Role: String, CaseIterable, Identifiable {
    case off, leader, follower
    var id: String { rawValue }
    var title: String {
        switch self {
        case .off: return "Выкл"
        case .leader: return "Источник"
        case .follower: return "Зеркало"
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
    @Published var toleranceMs = SyncEngine.load("toleranceMs", 10.0) { didSet { save("toleranceMs", toleranceMs) } }
    @Published var manualHost = SyncEngine.load("manualHost", "") { didSet { save("manualHost", manualHost) } }
    @Published var syncAppVolume = SyncEngine.load("syncAppVolume", true) { didSet { save("syncAppVolume", syncAppVolume) } }
    @Published var syncSystemVolume = SyncEngine.load("syncSystemVolume", true) { didSet { save("syncSystemVolume", syncSystemVolume) } }
    @Published var autoLaunch = SyncEngine.load("autoLaunch", true) { didSet { save("autoLaunch", autoLaunch) } }
    /// Выбранный пресет эквалайзера ("" — без обработки).
    @Published var eqPreset = SyncEngine.load("eqPreset", "") { didSet { save("eqPreset", eqPreset) } }
    /// Пресет источника, когда этот Mac — зеркало (тогда звучание берётся с источника).
    @Published var eqFromSource: String?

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
    private let seekThreshold = 0.08
    /// Максимальное отклонение скорости при подстройке (±2%).
    private let maxRateDelta = 0.02
    /// Замеры расхождения за последние ~1,5 с (решения принимаются по медиане).
    private var driftWindow: [(t: TimeInterval, d: Double)] = []
    private var rateChangedAt: TimeInterval = 0
    private var correctionEndsAt: TimeInterval = 0
    /// Сколько позиция «теряет» в момент смены скорости (плеер перестраивает звук).
    /// Начальная оценка по замерам — около −20 мс; дальше уточняется после каждой поправки.
    private var rateShift = UserDefaults.standard.object(forKey: "rateShift") as? Double ?? -0.02
    private var checkCorrection = false
    private var diagRaw: [Double] = []
    private var slowReads = 0
    private var lastEQAttempt: TimeInterval = 0
    /// Звук заглушён через плеер, потому что у устройства нет системного «без звука».
    private var mutedViaApp = false
    private var volumeBeforeMute: Double?
    private var seeks = 0
    private var lastDiag: TimeInterval = 0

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
        case .diag:
            if let d = m.diag { Log.write("diag \(peer.name): \(d)") }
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

        var local: PlayerState, stamp: TimeInterval, readTime: TimeInterval
        do {
            (local, stamp, readTime) = try await ym.state()
            local.systemVolume = SystemVolume.get()
            local.systemMuted = SystemVolume.muted()
            local.eqWanted = eqPreset
        } catch {
            ym.cdp.disconnect()
            self.local = nil
            ymStatus = "Ищу плеер…"
            return
        }
        self.local = local
        ymStatus = "Подключено"
        // Обычно ответ плеера приходит за 3 мс. Если он завис (плеер был занят),
        // неизвестно, в какой момент взята позиция, — такой замер пропускаем.
        if readTime > 0.03 { slowReads += 1; return }
        defer { lastLocal = local }

        // Скорость, оставшаяся от прошлой подстройки (например, после вылета), возвращаем к обычной.
        if role != .follower || UserDefaults.standard.bool(forKey: "rateTouched") && rate == 1,
           let sp = local.speed, sp != 1, abs(sp - 1) <= maxRateDelta + 0.001 {
            rate = sp
            await resetRate()
        }

        await applyEQ(local: local)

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

    /// Включает в плеере нужный пресет: свой, а на зеркале — тот, что выбран на источнике.
    private func applyEQ(local: PlayerState) async {
        var wanted = eqPreset
        if role == .follower, let L = leader, Clock.now - leaderReceivedAt < 3, let w = L.eqWanted {
            wanted = w
            if eqFromSource != w { eqFromSource = w }
        } else if eqFromSource != nil {
            eqFromSource = nil
        }
        let preset = EQPreset.byId(wanted)
        guard local.eq != preset?.id else { return }
        // Плеер может быть ещё не готов (звуковой тракт создаётся при первом запуске трека) — пробуем не чаще раза в 2 с.
        let now = Clock.now
        guard now - lastEQAttempt > 2 else { return }
        lastEQAttempt = now
        do {
            if try await ym.setEQ(preset) { Log.write("eq: \(preset?.id ?? "off")") }
        } catch {
            Log.write("eq error: \(error)")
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

        sendDiag(peer: peer, now: now)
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
                diagRaw.append(drift)
                sendDiag(peer: peer, now: now)

                // Сразу после смены скорости или перемотки позиция в плеере на мгновение сбивается
                // (до ~20 мс) — такие замеры не учитываем.
                let settling = now - rateChangedAt < 1.5 || now - lastSeekAt < 1.5
                if !settling { driftWindow.append((now, drift)) }
                driftWindow.removeAll { now - $0.t > 1.6 }
                let smooth = driftWindow.count >= 5 ? median(driftWindow.map(\.d)) : nil
                if let smooth { driftMs = smooth * 1000 }

                if checkCorrection, rate == 1, let smooth {
                    // Поправка закончилась: всё, что осталось, — ошибка оценки потери при смене скорости.
                    checkCorrection = false
                    if abs(smooth) < 0.1 {
                        rateShift = min(0.03, max(-0.06, rateShift + smooth * 0.7))
                        UserDefaults.standard.set(rateShift, forKey: "rateShift")
                    }
                }
                if checkSeek, let smooth {
                    // Учимся, насколько перемотка «опаздывает», чтобы следующая попадала точнее.
                    checkSeek = false
                    if abs(smooth) < 0.3 { seekLead = min(1.0, max(-0.3, seekLead - smooth * 0.7)) }
                }

                let bigGap = smooth.map { abs($0) > seekThreshold } ?? (abs(drift) > 1 && !settling)
                if bigGap {
                    // Большой разрыв (старт трека, сбой сети) — прыгаем перемоткой.
                    if now - lastSeekAt > 2 {
                        await resetRate()
                        try await ym.seek(expected + seekLead)
                        lastSeekAt = Clock.now
                        seeks += 1
                        driftWindow.removeAll()
                        checkSeek = true
                    }
                } else if rate != 1 {
                    // Идёт поправка: держим скорость, пока расчётное время не выйдет.
                    // Но если уже догнали (или проскочили) — сразу возвращаем обычную скорость.
                    let reached = smooth.map { s in
                        abs(s) * 1000 < toleranceMs / 2 || (rate > 1 ? s > 0 : s < 0)
                    } ?? false
                    if now >= correctionEndsAt || reached { try await setRate(1) }
                } else if let smooth, abs(smooth) * 1000 > toleranceMs, now - rateChangedAt > 2 {
                    // Одна поправка = две смены скорости: выбрали скорость и время, потом вернули 1.
                    // Сколько нужно наверстать: само расхождение плюс потеря в момент смены скорости.
                    let needed = -smooth - rateShift
                    if abs(needed) >= 0.003 {
                        let delta = min(maxRateDelta, max(0.005, abs(needed) / 3))
                        correctionEndsAt = now + abs(needed) / delta
                        try await setRate(needed > 0 ? 1 + delta : 1 - delta)
                        checkCorrection = true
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
        rateChangedAt = Clock.now
        driftWindow.removeAll()
        UserDefaults.standard.set(r != 1, forKey: "rateTouched")
    }

    private func median(_ a: [Double]) -> Double {
        let s = a.sorted()
        return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
    }

    /// Раз в секунду отправляем ведущему сводку замеров (он пишет её в журнал).
    private func sendDiag(peer: Peer, now: TimeInterval) {
        guard now - lastDiag >= 1 else { return }
        lastDiag = now
        let ms = diagRaw.isEmpty ? [0.0] : diagRaw.map { $0 * 1000 }
        let line = String(format: "raw %.0f…%.0f smooth %@ rate %.3f shift %.0f rtt %.1f off %.1f seeks %d slow %d muted %@ eq %@",
                          ms.min()!, ms.max()!, driftMs.map { String(format: "%.0f", $0) } ?? "-",
                          rate, rateShift * 1000, peer.bestRTT * 1000, peer.clockOffset * 1000, seeks, slowReads, SystemVolume.muted().map { $0 ? "yes" : "no" } ?? "n/a", local?.eq ?? "off")
        diagRaw.removeAll()
        link.send(Message(kind: .diag, diag: line), to: peer)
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
        // «Без звука» на клавиатуре — отдельный флаг, громкость при нём не меняется.
        if syncSystemVolume, let target = L.systemMuted, target != (local.systemMuted ?? false) {
            if !SystemVolume.setMuted(target) {
                // У этого устройства (например, некоторых колонок) нет флага — глушим плеер.
                mutedViaApp = target
            }
        }
        if let m = L.systemMuted, !m, mutedViaApp { mutedViaApp = false }
        let appTarget = mutedViaApp ? 0 : (syncAppVolume ? L.volume : nil)
        if let target = appTarget, let mine = local.volume, abs(target - mine) > 0.005 {
            try? await ym.setVolume(target)
        } else if !mutedViaApp, !syncAppVolume, let restore = volumeBeforeMute, let mine = local.volume, mine == 0 {
            try? await ym.setVolume(restore)
        }
        if mutedViaApp, volumeBeforeMute == nil { volumeBeforeMute = local.volume }
        if !mutedViaApp, local.volume ?? 0 > 0 { volumeBeforeMute = nil }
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
