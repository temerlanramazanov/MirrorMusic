import Foundation
import Network

/// Сообщение между маками. Передаётся как JSON, по одному на строку.
struct Message: Codable {
    enum Kind: String, Codable { case hello, state, ping, pong, claim, update, diag }
    var kind: Kind
    var name: String?
    var peerId: String?
    var state: PlayerState?
    /// Время по часам отправителя, к которому относится state.
    var stamp: TimeInterval?
    var t0: TimeInterval?
    var t1: TimeInterval?
    var version: Int?
    var blob: Data?
    var sig: Data?
    var diag: String?
}

@MainActor
final class Peer: Identifiable {
    let id = UUID()
    let connection: NWConnection
    var name: String = "…"
    var remoteId: String?
    var manualHost: String?
    var version = 0
    private var scanFrom = 0
    var ready = false
    private var buffer = Data()

    /// Смещение часов: часы пира = наши часы + offset.
    var clockOffset: TimeInterval = 0
    var bestRTT: TimeInterval = .infinity
    private var hasOffset = false
    private var samples: [(rtt: TimeInterval, offset: TimeInterval)] = []
    /// Лучшие пинги за ~5 минут: эталон того, какой бывает сеть в хорошие моменты.
    private var recentMins: [TimeInterval] = []

    init(connection: NWConnection) { self.connection = connection }

    func addClockSample(t0: TimeInterval, t1: TimeInterval, t2: TimeInterval) {
        let rtt = t2 - t0
        guard rtt >= 0, rtt < 1 else { return }
        samples.append((rtt, t1 - (t0 + t2) / 2))
        if samples.count > 60 { samples.removeFirst() }
        // Берём медиану по самым быстрым пингам (у них меньше всего ошибка из-за Wi-Fi)…
        let minRTT = samples.map(\.rtt).min()!
        let good = samples.filter { $0.rtt <= minRTT * 1.3 + 0.001 }.map(\.offset).sorted()
        let target = good[good.count / 2]
        bestRTT = minRTT
        recentMins.append(minRTT)
        if recentMins.count > 300 { recentMins.removeFirst() }
        // Если Wi-Fi сейчас заметно хуже обычного, пинги врут на половину своей задержки —
        // держим прежнюю поправку, пока сеть не придёт в норму.
        let normal = recentMins.min()!
        if hasOffset, minRTT > normal * 1.5 + 0.002 { return }
        // …и двигаем поправку медленно, не больше 0,5 мс за пинг: настоящие часы двух маков
        // расходятся на доли миллисекунды в минуту, всё быстрее — шум Wi-Fi.
        // Большой скачок (сон мака, перезапуск) принимаем сразу.
        if !hasOffset || abs(target - clockOffset) > 0.05 {
            clockOffset = target
            hasOffset = true
        } else {
            clockOffset += max(-0.0005, min(0.0005, target - clockOffset))
        }
    }

    func feed(_ data: Data) -> [Message] {
        buffer.append(data)
        var out: [Message] = []
        // Ищем перевод строки только в новых данных: пакет обновления весит несколько МБ.
        while let nl = buffer[(buffer.startIndex + scanFrom)...].firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<nl]
            if let m = try? JSONDecoder().decode(Message.self, from: line) { out.append(m) }
            buffer = Data(buffer[(nl + 1)...])
            scanFrom = 0
        }
        scanFrom = buffer.count
        return out
    }
}

/// Находит другие маки с Mirror Music в локальной сети (Bonjour) и держит с ними TCP-соединения.
@MainActor
final class PeerLink {
    static let serviceType = "_ymsync._tcp"
    static let port: NWEndpoint.Port = 47123

    private let myId = String(UUID().uuidString.prefix(8))
    let myName = Host.current().localizedName ?? "Mac"
    private var listener: NWListener?
    private var browser: NWBrowser?
    private(set) var peers: [Peer] = []

    var onMessage: ((Message, Peer) -> Void)?
    var onPeersChanged: (() -> Void)?

    func start() {
        startListener(fixedPort: true)
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        let b = NWBrowser(for: .bonjour(type: Self.serviceType, domain: nil), using: params)
        b.stateUpdateHandler = { state in Log.write("browser: \(state)") }
        b.browseResultsChangedHandler = { [weak self] results, _ in
            Log.write("browser results: \(results.map { "\($0.endpoint)" })")
            Task { @MainActor in self?.handle(results) }
        }
        b.start(queue: .main)
        browser = b
    }

    /// Слушаем порт 47123 (для подключения по IP); если он занят — любой свободный.
    private func startListener(fixedPort: Bool) {
        listener?.cancel()
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        let made = fixedPort ? try? NWListener(using: params, on: Self.port) : try? NWListener(using: params)
        guard let l = made else {
            if fixedPort { startListener(fixedPort: false) }
            return
        }
        l.service = NWListener.Service(name: myId, type: Self.serviceType)
        l.newConnectionHandler = { [weak self] conn in
            Task { @MainActor in self?.adopt(conn) }
        }
        l.stateUpdateHandler = { state in
            Log.write("listener: \(state) port=\(String(describing: l.port))")
            if case .failed = state {
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(1))
                    self?.startListener(fixedPort: false)
                }
            }
        }
        l.start(queue: .main)
        listener = l
    }

    /// Подключение напрямую по IP (если Bonjour не работает в этой сети).
    func connectManually(host: String) {
        let host = host.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty, !peers.contains(where: { $0.manualHost == host }) else { return }
        let conn = NWConnection(host: NWEndpoint.Host(host), port: Self.port, using: .tcp)
        adopt(conn, manualHost: host)
    }

    var connectedReady: Bool { peers.contains { $0.ready && $0.remoteId != nil } }

    private var dialed: Set<String> = []

    private var lastResults: Set<NWBrowser.Result> = []

    /// Повторная попытка подключиться к найденным через Bonjour макам, если связи нет.
    func retryIfDisconnected() {
        handle(lastResults) // подключается только к тем, с кем ещё нет связи
    }

    private func handle(_ results: Set<NWBrowser.Result>) {
        lastResults = results
        for r in results {
            guard case let .service(name, _, _, _) = r.endpoint else { continue }
            // Соединение открывает тот, у кого id меньше, — чтобы не было двух дублей.
            guard name != myId, myId < name, !dialed.contains(name),
                  !peers.contains(where: { $0.remoteId == name }) else { continue }
            dialed.insert(name)
            let conn = NWConnection(to: r.endpoint, using: .tcp)
            adopt(conn, remoteId: name)
        }
    }

    private func adopt(_ conn: NWConnection, remoteId: String? = nil, manualHost: String? = nil) {
        let peer = Peer(connection: conn)
        peer.manualHost = manualHost
        peers.append(peer)
        conn.stateUpdateHandler = { [weak self, weak peer] state in
            Log.write("conn \(conn.endpoint): \(state)")
            Task { @MainActor in
                guard let self, let peer else { return }
                switch state {
                case .ready:
                    peer.ready = true
                    self.send(Message(kind: .hello, name: self.myName, peerId: self.myId, version: Updater.version), to: peer)
                    self.onPeersChanged?()
                case .waiting where manualHost != nil, .failed, .cancelled:
                    self.drop(peer, remoteId: remoteId)
                default: break
                }
            }
        }
        receive(peer)
        conn.start(queue: .main)
        // Соединение, которое не поднялось за 5 секунд, закрываем, чтобы попробовать снова.
        Task { @MainActor [weak self, weak peer] in
            try? await Task.sleep(for: .seconds(5))
            guard let self, let peer, !peer.ready, self.peers.contains(where: { $0 === peer }) else { return }
            self.drop(peer, remoteId: remoteId)
        }
    }

    private func drop(_ peer: Peer, remoteId: String?) {
        Log.write("drop \(peer.connection.endpoint) remote=\(peer.remoteId ?? "?")")
        peer.connection.cancel()
        peers.removeAll { $0 === peer }
        if let r = remoteId ?? peer.remoteId { dialed.remove(r) }
        onPeersChanged?()
    }

    private func receive(_ peer: Peer) {
        peer.connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self, weak peer] data, _, done, error in
            Task { @MainActor in
                guard let self, let peer else { return }
                if let data { for m in peer.feed(data) { self.dispatch(m, from: peer) } }
                if done || error != nil {
                    peer.connection.cancel()
                    self.drop(peer, remoteId: nil)
                } else {
                    self.receive(peer)
                }
            }
        }
    }

    private func dispatch(_ m: Message, from peer: Peer) {
        switch m.kind {
        case .hello:
            Log.write("hello from \(m.name ?? "?") id=\(m.peerId ?? "?") version=\(m.version ?? 0)")
            if m.peerId == myId { peer.connection.cancel(); return } // подключились сами к себе
            // Одно и то же устройство могло подключиться и через Bonjour, и по IP — лишнее соединение закрываем.
            if let rid = m.peerId, peers.contains(where: { $0 !== peer && $0.remoteId == rid }) {
                peer.connection.cancel(); return
            }
            peer.remoteId = m.peerId
            peer.name = m.name ?? "Mac"
            peer.version = m.version ?? 0
            onPeersChanged?()
            onMessage?(m, peer)
        case .ping:
            send(Message(kind: .pong, t0: m.t0, t1: Clock.now), to: peer)
        case .pong:
            if let t0 = m.t0, let t1 = m.t1 { peer.addClockSample(t0: t0, t1: t1, t2: Clock.now) }
        default:
            onMessage?(m, peer)
        }
    }

    func send(_ m: Message, to peer: Peer) {
        guard peer.ready, var data = try? JSONEncoder().encode(m) else { return }
        data.append(0x0A)
        peer.connection.send(content: data, completion: .contentProcessed { _ in })
    }

    func broadcast(_ m: Message) {
        peers.forEach { send(m, to: $0) }
    }

    func pingAll() {
        broadcast(Message(kind: .ping, t0: Clock.now))
    }
}
