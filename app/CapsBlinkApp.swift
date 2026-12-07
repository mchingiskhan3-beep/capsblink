// CapsBlink: menu bar control for the Caps Lock session indicator.
//
// The animation engine (IOKit, delta-sigma dimming, the state machine) stays in
// the `capsled` binary; this app is only its control surface. It edits the same
// config file the daemon watches, so moving a slider changes the live LED with
// nothing to restart.
import SwiftUI
import ServiceManagement
import Combine

let home = FileManager.default.homeDirectoryForCurrentUser
let capsDir = home.appendingPathComponent(".claude/capsblink")
let configURL = capsDir.appendingPathComponent("config")
let sessionsURL = capsDir.appendingPathComponent("sessions")
let capsblinkBin = capsDir.appendingPathComponent("capsblink")

// MARK: - Presets

struct Preset: Identifiable {
    let id = UUID()
    let name: String
    let note: String
    let style: String
    let min: Double
    let max: Double

    static let all = [
        Preset(name: "Smooth", note: "Ровнее всего, дыхание неглубокое",
               style: "pulse", min: 0.35, max: 0.75),
        Preset(name: "Balanced", note: "Глубже, лёгкое дрожание по краям",
               style: "pulse", min: 0.20, max: 0.90),
        Preset(name: "Full", note: "Полное затухание, максимум контраста",
               style: "pulse", min: 0.00, max: 1.00),
        Preset(name: "Hard", note: "Чёткое вкл/выкл, дрожания нет вовсе",
               style: "blink", min: 0.00, max: 1.00),
    ]
}

struct SessionRow: Identifiable, Equatable {
    var id: String { name }
    let name: String
    let state: String
}

// MARK: - Config file

/// Reads and writes the shell-style config in place, preserving its comments:
/// the file is hand-editable and documents the hardware limits, so rewriting it
/// wholesale would throw that away.
final class Store: ObservableObject {
    @Published var enabled = true
    @Published var style = "pulse"
    @Published var period = 1.5
    @Published var minB = 0.0
    @Published var maxB = 1.0
    @Published var onS = 0.15
    @Published var offS = 0.85

    @Published var sessions: [SessionRow] = []
    @Published var daemonRunning = false

    private var loading = false
    private var timer: Timer?
    private var savePending = false

    init() {
        load()
        // One timer, owned by the store, created once. Putting it in the View
        // meant a fresh timer on every SwiftUI re-render, each one triggering
        // state changes that caused more re-renders: a self-feeding loop that
        // pinned a core.
        let t = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in self?.refresh() }
        t.tolerance = 0.5
        RunLoop.main.add(t, forMode: .common)
        timer = t
        refresh()
    }

    deinit { timer?.invalidate() }

    func load() {
        loading = true
        defer { loading = false }
        guard let text = try? String(contentsOf: configURL, encoding: .utf8) else { return }
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let t = line.trimmingCharacters(in: .whitespaces)
            guard !t.hasPrefix("#"), let eq = t.firstIndex(of: "=") else { continue }
            let k = String(t[t.startIndex..<eq])
            let v = String(t[t.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            switch k {
            case "CAPSBLINK_ENABLED": enabled = v != "0"
            case "CAPSBLINK_STYLE": style = v
            case "CAPSBLINK_PERIOD": period = Double(v) ?? 1.5
            case "CAPSBLINK_MIN": minB = Double(v) ?? 0
            case "CAPSBLINK_MAX": maxB = Double(v) ?? 1
            case "CAPSBLINK_ON": onS = Double(v) ?? 0.15
            case "CAPSBLINK_OFF": offS = Double(v) ?? 0.85
            default: break
            }
        }
    }

    func save() {
        guard !loading else { return }
        let values: [String: String] = [
            "CAPSBLINK_ENABLED": enabled ? "1" : "0",
            "CAPSBLINK_STYLE": style,
            "CAPSBLINK_PERIOD": fmt(period),
            "CAPSBLINK_MIN": fmt(minB),
            "CAPSBLINK_MAX": fmt(maxB),
            "CAPSBLINK_ON": fmt(onS),
            "CAPSBLINK_OFF": fmt(offS),
        ]
        guard var text = try? String(contentsOf: configURL, encoding: .utf8) else { return }
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var seen = Set<String>()
        for i in lines.indices {
            let t = lines[i].trimmingCharacters(in: .whitespaces)
            guard !t.hasPrefix("#"), let eq = t.firstIndex(of: "=") else { continue }
            let k = String(t[t.startIndex..<eq])
            if let v = values[k] { lines[i] = "\(k)=\(v)"; seen.insert(k) }
        }
        for (k, v) in values where !seen.contains(k) { lines.append("\(k)=\(v)") }
        text = lines.joined(separator: "\n")
        try? text.write(to: configURL, atomically: true, encoding: .utf8)
    }

    private func fmt(_ d: Double) -> String {
        String(format: "%g", (d * 1000).rounded() / 1000)
    }

    func apply(_ p: Preset) {
        style = p.style
        minB = p.min
        maxB = p.max
        save()
    }

    // MARK: live status

    func refresh() {
        var found: [SessionRow] = []
        if let files = try? FileManager.default.contentsOfDirectory(atPath: sessionsURL.path) {
            for f in files.sorted() {
                let url = sessionsURL.appendingPathComponent(f)
                let body = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
                let parts = body.split(separator: " ")
                let state = parts.count > 1
                    ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines) : "work"
                found.append(SessionRow(name: f, state: state))
            }
        }
        var running = false
        let pidFile = capsDir.appendingPathComponent("daemon.pid")
        if let s = try? String(contentsOf: pidFile, encoding: .utf8),
           let pid = Int32(s.trimmingCharacters(in: .whitespacesAndNewlines)) {
            running = kill(pid, 0) == 0
        }
        // Only publish on an actual change: an unconditional assignment marks
        // the object dirty every tick and re-renders the whole menu bar item.
        if found != sessions { sessions = found }
        if running != daemonRunning { daemonRunning = running }
    }

    /// Coalesces the writes a slider drag produces: the daemon only needs the
    /// newest value, not one file rewrite per drag frame.
    func saveThrottled() {
        guard !savePending else { return }
        savePending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            self?.savePending = false
            self?.save()
        }
    }

    // MARK: preview

    func preview(_ state: String) {
        run([ "preview", state, String(ProcessInfo.processInfo.processIdentifier) ])
    }

    func previewOff() { run(["preview", "off"]) }

    private func run(_ args: [String]) {
        let p = Process()
        p.executableURL = capsblinkBin
        p.arguments = args
        try? p.run()
    }
}

// MARK: - UI

struct PanelView: View {
    @ObservedObject var store: Store
    // Read once when the panel opens, never in the initialiser: this is a
    // synchronous XPC query to the login-item service, and a View struct is
    // rebuilt far too often to pay for that each time.
    @State private var launchAtLogin = false
    @State private var previewState = "work"

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            Divider()
            sessionList
            Divider()
            workingStyle
            presets
            Divider()
            previewRow
            Divider()
            footer
        }
        .padding(14)
        .frame(width: 330)
        .onAppear {
            store.refresh()
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
        .onDisappear { store.previewOff() }
    }

    private var header: some View {
        HStack {
            Text("CapsBlink").font(.headline)
            Spacer()
            Toggle("", isOn: Binding(
                get: { store.enabled },
                set: { store.enabled = $0; store.save() }
            ))
            .toggleStyle(.switch)
            .controlSize(.mini)
        }
    }

    private var sessionList: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Circle()
                    .fill(store.daemonRunning ? Color.green : Color.secondary.opacity(0.4))
                    .frame(width: 7, height: 7)
                Text(store.daemonRunning ? "анимация идёт" : "лампочка погашена")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if store.sessions.isEmpty {
                Text("сессий нет").font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(store.sessions) { s in
                    HStack {
                        Text(String(s.name.prefix(8)))
                            .font(.system(.caption, design: .monospaced))
                        Spacer()
                        Text(label(for: s.state))
                            .font(.caption)
                            .foregroundStyle(color(for: s.state))
                    }
                }
            }
        }
    }

    private func label(for state: String) -> String {
        switch state {
        case "work": return "работает"
        case "ask": return "ждёт ответа"
        default: return "простой"
        }
    }

    private func color(for state: String) -> Color {
        switch state {
        case "work": return .blue
        case "ask": return .orange
        default: return .secondary
        }
    }

    private var workingStyle: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Состояние «работает»").font(.subheadline).bold()
            Picker("", selection: Binding(
                get: { store.style },
                set: { store.style = $0; store.save() }
            )) {
                Text("Пульсация").tag("pulse")
                Text("Мигание").tag("blink")
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if store.style == "pulse" {
                slider("Период", value: $store.period, range: 0.4...4.0, unit: "с")
                slider("Минимум", value: $store.minB, range: 0.0...1.0, unit: "")
                slider("Максимум", value: $store.maxB, range: 0.0...1.0, unit: "")
                Text("Ниже 0.2 и выше 0.9 лампочка начинает дрожать: это предел железа, а не настройки.")
                    .font(.caption2).foregroundStyle(.secondary)
            } else {
                slider("Горит", value: $store.onS, range: 0.02...1.0, unit: "с")
                slider("Тёмно", value: $store.offS, range: 0.02...2.0, unit: "с")
            }
        }
    }

    private func slider(_ title: String, value: Binding<Double>,
                        range: ClosedRange<Double>, unit: String) -> some View {
        HStack(spacing: 8) {
            Text(title).font(.caption).frame(width: 64, alignment: .leading)
            Slider(value: value, in: range) { editing in
                if !editing { store.save() }
            }
            .controlSize(.small)
            Text(String(format: unit.isEmpty ? "%.2f" : "%.2f \(unit)", value.wrappedValue))
                .font(.system(.caption2, design: .monospaced))
                .frame(width: 52, alignment: .trailing)
        }
        .onChange(of: value.wrappedValue) { _, _ in store.saveThrottled() }
    }

    private var presets: some View {
        HStack(spacing: 6) {
            ForEach(Preset.all) { p in
                Button(p.name) { store.apply(p) }
                    .controlSize(.small)
                    .help(p.note)
            }
        }
    }

    private var previewRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Превью на лампочке").font(.subheadline).bold()
            Picker("", selection: $previewState) {
                Text("работает").tag("work")
                Text("вопрос").tag("ask")
                Text("простой").tag("idle")
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .onChange(of: previewState) { _, v in store.preview(v) }

            HStack {
                Button("Показать") { store.preview(previewState) }
                    .controlSize(.small)
                Button("Стоп") { store.previewOff() }
                    .controlSize(.small)
            }
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Запускать при входе", isOn: $launchAtLogin)
                .controlSize(.small)
                .onChange(of: launchAtLogin) { _, on in
                    do {
                        if on { try SMAppService.mainApp.register() }
                        else { try SMAppService.mainApp.unregister() }
                    } catch {
                        launchAtLogin = SMAppService.mainApp.status == .enabled
                    }
                }
            HStack {
                Button("Открыть конфиг") {
                    NSWorkspace.shared.open(configURL)
                }
                .controlSize(.small)
                Spacer()
                Button("Выход") { NSApplication.shared.terminate(nil) }
                    .controlSize(.small)
            }
        }
    }
}

/// A second copy would put a second, identical icon in the menu bar, which is
/// indistinguishable from the first and makes the app look broken. Launching
/// again just hands over to the copy already running.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ note: Notification) {
        // Headless flags so login-item registration can be driven and verified
        // from a script instead of relying on someone flipping the toggle.
        let args = CommandLine.arguments
        if args.contains("--login-status") || args.contains("--register-login")
            || args.contains("--unregister-login") {
            do {
                if args.contains("--register-login") { try SMAppService.mainApp.register() }
                if args.contains("--unregister-login") { try SMAppService.mainApp.unregister() }
            } catch {
                FileHandle.standardError.write("login item failed: \(error)\n".data(using: .utf8)!)
                exit(1)
            }
            let st = SMAppService.mainApp.status
            let name: String
            switch st {
            case .enabled: name = "enabled"
            case .notRegistered: name = "notRegistered"
            case .requiresApproval: name = "requiresApproval"
            case .notFound: name = "notFound"
            @unknown default: name = "unknown"
            }
            print(name)
            exit(st == .enabled ? 0 : 2)
        }

        let me = NSRunningApplication.current
        guard let id = me.bundleIdentifier else { return }
        let others = NSWorkspace.shared.runningApplications.filter {
            $0.bundleIdentifier == id && $0.processIdentifier != me.processIdentifier
        }
        if !others.isEmpty { NSApp.terminate(nil) }
    }
}

@main
struct CapsBlinkApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var store = Store()

    var body: some Scene {
        MenuBarExtra {
            PanelView(store: store)
        } label: {
            Image(systemName: store.daemonRunning
                  ? "capslock.fill" : "capslock")
        }
        .menuBarExtraStyle(.window)
    }
}
