import ServiceManagement
import SwiftUI

@main
struct MirrorMusicApp: App {
    @StateObject private var engine = SyncEngine()

    var body: some Scene {
        MenuBarExtra {
            MenuView().environmentObject(engine)
        } label: {
            Image(nsImage: MenuBarIcon.image(dimmed: engine.role == .off))
        }
        .menuBarExtraStyle(.window)
    }
}

struct MenuView: View {
    @EnvironmentObject var engine: SyncEngine

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Mirror Music").font(.headline)

            // Яндекс Музыка
            VStack(alignment: .leading, spacing: 4) {
                Label(engine.ymStatus, systemImage: engine.local != nil ? "checkmark.circle.fill" : "exclamationmark.circle")
                    .foregroundStyle(engine.local != nil ? .green : .orange)
                if engine.needsRelaunch {
                    Text("Яндекс Музыку нужно один раз перезапустить с портом синхронизации.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Перезапустить Яндекс Музыку") { engine.relaunchYandexMusic() }
                }
                if let s = engine.local, let title = s.title {
                    Text("\(s.playing ? "▶︎" : "❚❚") \(title)").lineLimit(1)
                    if let artist = s.artist { Text(artist).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                    Text("\(fmt(s.position)) / \(fmt(s.duration))").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }

            Divider()

            // Роль
            VStack(alignment: .leading, spacing: 4) {
                Text("Этот Mac").font(.caption).foregroundStyle(.secondary)
                Picker("Этот Mac", selection: $engine.role) {
                    ForEach(Role.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: .infinity)
            }

            VStack(alignment: .leading, spacing: 4) {
                if engine.peerNames.isEmpty {
                    Label("Второй Mac не найден в сети", systemImage: "wifi.exclamationmark").foregroundStyle(.secondary)
                } else {
                    ForEach(engine.peerNames, id: \.self) { Label($0, systemImage: "laptopcomputer") }
                }
                if engine.role == .follower, let leader = engine.leaderName {
                    Text("Источник: \(leader)").font(.caption).foregroundStyle(.secondary)
                }
                // Строка есть всегда, чтобы окно не прыгало по высоте.
                Text(driftText).font(.caption.monospacedDigit()).lineLimit(1)
                    .foregroundStyle(driftColor)
                if let e = engine.lastError {
                    Text(e).font(.caption).foregroundStyle(.red).lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("IP этого Mac: \(engine.myAddresses.joined(separator: ", "))")
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                HStack {
                    TextField("IP второго Mac", text: $engine.manualHost)
                        .textFieldStyle(.roundedBorder)
                    Button("Подключить") { engine.connectNow() }
                        .disabled(engine.manualHost.isEmpty)
                }
                Text("Если Mac не находится сам: впиши IP второго Mac на одном из них.")
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            Toggle("Управлять с любого Mac", isOn: $engine.twoWay)
                .help("Если на зеркале переключить трек или нажать паузу, оно само станет источником")
            Text("Громкость как у источника:").font(.caption)
            Toggle("Ползунок в Яндекс Музыке", isOn: $engine.syncAppVolume)
            Toggle("Системная громкость Mac", isOn: $engine.syncSystemVolume)
            VStack(alignment: .leading, spacing: 4) {
                if let id = engine.eqFromSource {
                    LabeledContent("Звучание") {
                        Text(EQPreset.byId(id)?.name ?? "Без обработки").foregroundStyle(.secondary)
                    }
                    Text("Как на источнике: выбирается там.")
                        .font(.caption2).foregroundStyle(.secondary)
                } else {
                    Picker("Звучание", selection: $engine.eqPreset) {
                        Text("Без обработки").tag("")
                        Divider()
                        ForEach(EQPreset.all) { Text($0.name).tag($0.id) }
                    }
                    .pickerStyle(.menu)
                    if let p = EQPreset.byId(engine.eqPreset) {
                        Text("В духе \(p.name). \(p.note).")
                            .font(.caption2).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            Toggle("Запускать Яндекс Музыку автоматически", isOn: $engine.autoLaunch)

            VStack(alignment: .leading, spacing: 2) {
                Text("Сдвиг этого Mac: \(Int(engine.offsetMs)) мс").font(.caption.monospacedDigit()).lineLimit(1)
                Slider(value: $engine.offsetMs, in: -500...500, step: 10)
                Text("Плюс — этот Mac играет раньше (нужно для Bluetooth-наушников и колонок).")
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("Точность: \(Int(engine.toleranceMs)) мс").font(.caption.monospacedDigit()).lineLimit(1)
                Slider(value: $engine.toleranceMs, in: 5...100, step: 5)
                Text("Меньше — точнее. Подстройка идёт плавно, ускорением или замедлением до 2%, без перемоток.")
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()
            Toggle("Запускать Mirror Music при входе", isOn: Binding(
                get: { SMAppService.mainApp.status == .enabled },
                set: { on in
                    try? on ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister()
                    UserDefaults.standard.set(on, forKey: "loginItemWanted")
                    engine.objectWillChange.send()
                }))
            if let u = engine.updateStatus {
                Text(u).font(.caption).foregroundStyle(.secondary)
            }
            if !Updater.canSelfUpdate {
                Text("Перенеси Mirror Music в «Программы», иначе он не сможет обновляться.")
                    .font(.caption).foregroundStyle(.orange)
            }
            HStack {
                Text("Версия \(Updater.versionLabel)").font(.caption2).foregroundStyle(.secondary)
                Spacer()
                Button("Выйти") { NSApp.terminate(nil) }
            }
        }
        .padding(14)
        .frame(width: 320)
    }

    private var driftText: String {
        guard engine.role == .follower, let d = engine.driftMs else { return "Расхождение: —" }
        var t = "Расхождение: \(Int(d.rounded())) мс"
        if engine.rate != 1 {
            t += String(format: " · скорость %+.1f%%", (engine.rate - 1) * 100)
        }
        return t
    }

    private var driftColor: Color {
        guard let d = engine.driftMs, engine.role == .follower else { return .secondary }
        return abs(d) <= engine.toleranceMs ? .green : .orange
    }

    private func fmt(_ t: Double) -> String {
        guard t.isFinite, t >= 0 else { return "0:00" }
        let s = Int(t)
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

/// Значок в строке меню: три полосы и их отражение (шаблонная картинка, сама красится под тему).
enum MenuBarIcon {
    static func image(dimmed: Bool) -> NSImage {
        let img = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { _ in
            let w: CGFloat = 3.4, axis: CGFloat = 9
            let bars: [(CGFloat, CGFloat)] = [(4.6, 4), (9, 6.5), (13.4, 5)]
            for (cx, h) in bars {
                NSColor.black.withAlphaComponent(dimmed ? 0.45 : 1).setFill()
                NSBezierPath(roundedRect: NSRect(x: cx - w / 2, y: axis - 0.8 - h, width: w, height: h),
                             xRadius: w / 2, yRadius: w / 2).fill()
                NSColor.black.withAlphaComponent(dimmed ? 0.2 : 0.4).setFill()
                NSBezierPath(roundedRect: NSRect(x: cx - w / 2, y: axis + 0.8, width: w, height: h),
                             xRadius: w / 2, yRadius: w / 2).fill()
            }
            return true
        }
        img.isTemplate = true
        return img
    }
}
