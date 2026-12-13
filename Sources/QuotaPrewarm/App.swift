import SwiftUI
import AppKit

@main
struct Main {
    static func main() {
        if CommandLine.arguments.contains("--cli") {
            CLI.run(Array(CommandLine.arguments.drop { $0 != "--cli" }.dropFirst()))
            EventLog.flush()
            exit(0)
        }
        if let i = CommandLine.arguments.firstIndex(of: "--snapshot"), i + 1 < CommandLine.arguments.count {
            Snapshot.run(path: CommandLine.arguments[i + 1], showSettings: CommandLine.arguments.contains("--with-settings"))
        }
        QuotaPrewarmApp.main()
    }
}

/// 调试用：读一次额度（不调度、不发送），把菜单面板渲染成 PNG。
/// 用于菜单栏图标被刘海/图标过多挡住、没法点开截图的情况。
enum Snapshot {
    static func run(path: String, showSettings: Bool) {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let engine = MainActor.assumeIsolated { Engine() }
        MainActor.assumeIsolated {
            engine.showSettings = showSettings
            engine.refresh(then: false)
        }
        func waitThenRender() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                MainActor.assumeIsolated {
                    if engine.lastRefresh == nil { waitThenRender(); return }
                    let host = NSHostingView(rootView: MenuView().environmentObject(engine)
                        .background(Color(nsColor: .windowBackgroundColor)))
                    host.frame = NSRect(origin: .zero, size: host.fittingSize)
                    let win = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
                    win.contentView = host
                    win.setFrameOrigin(NSPoint(x: -5000, y: -5000))
                    win.orderFrontRegardless()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                        let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
                        host.cacheDisplay(in: host.bounds, to: rep)
                        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                        print("已保存 \(path)")
                        exit(0)
                    }
                }
            }
        }
        waitThenRender()
        app.run()
        exit(0)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)   // 不显示 Dock 图标（Info.plist 里也设了 LSUIElement）
    }
}

struct QuotaPrewarmApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var engine: Engine = {
        let e = Engine()
        DispatchQueue.main.async { e.start() }
        return e
    }()

    var body: some Scene {
        MenuBarExtra {
            MenuView().environmentObject(engine)
        } label: {
            Image(systemName: engine.running.isEmpty ? "flame" : "flame.fill")
        }
        .menuBarExtraStyle(.window)
    }
}

struct MenuView: View {
    @EnvironmentObject var engine: Engine

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("额度预热").font(.headline)
                Spacer()
                if engine.refreshing { ProgressView().controlSize(.small) }
                Button { engine.refresh(then: true) } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless).help("重新读取额度")
            }
            if let l = engine.lastRefresh {
                Text("额度读取于 \(Fmt.time(l))，每 5 分钟刷新").font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            ForEach(Target.allCases) { t in TargetRow(target: t) }
            Divider()
            HStack {
                Button("全部立即预热") { engine.prewarmAllNow() }
                    .disabled(!engine.running.isEmpty)
                Spacer()
                Button(engine.showSettings ? "收起设置" : "设置…") { engine.showSettings.toggle() }
            }
            if engine.showSettings { SettingsView() }
            if let n = engine.notice {
                Text(n).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack {
                Button("打开日志") { NSWorkspace.shared.activateFileViewerSelecting([AppPaths.logFile]) }
                Spacer()
                Button("退出") { NSApp.terminate(nil) }
            }.buttonStyle(.borderless)
        }
        .padding(14)
        .frame(width: 400)
    }
}

struct TargetRow: View {
    @EnvironmentObject var engine: Engine
    let target: Target

    var body: some View {
        let s = engine.statuses[target]
        let on = Binding(get: { engine.settings.isEnabled(target) },
                         set: { engine.settings.enabled[target.rawValue] = $0 })
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Circle().fill(color(s)).frame(width: 8, height: 8)
                Text(target.displayName).font(.system(size: 13, weight: .semibold))
                Spacer()
                if engine.running.contains(target) {
                    ProgressView().controlSize(.small)
                } else {
                    Button("立即预热") { engine.prewarmNow(target) }
                        .buttonStyle(.borderless).font(.caption)
                }
                Toggle("", isOn: on).toggleStyle(.switch).controlSize(.mini).labelsHidden()
            }
            Group {
                if let s {
                    Text(s.summary).foregroundStyle(s.error == nil ? Color.primary : Color.orange)
                    Text("来源：\(s.source)").foregroundStyle(.secondary)
                } else {
                    Text("读取中…").foregroundStyle(.secondary)
                }
                Text(engine.planText(target)).foregroundStyle(.blue)
                if let r = engine.state.records[target.rawValue] {
                    Text("上次预热：\(r.summary)\(r.note.map { "（\($0)）" } ?? "")")
                        .foregroundStyle(r.verified == false || !r.exitOK ? Color.red : Color.secondary)
                } else {
                    Text("上次预热：还没有").foregroundStyle(.secondary)
                }
            }
            .font(.caption)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.leading, 14)
        }
    }

    func color(_ s: TargetStatus?) -> Color {
        guard let s else { return .gray }
        if s.error != nil && s.resetsAt == nil { return .red }
        if s.isActive() { return .green }
        return .orange
    }
}

struct SettingsView: View {
    @EnvironmentObject var engine: Engine

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("开机启动", isOn: Binding(get: { engine.launchAtLogin }, set: { engine.setLaunchAtLogin($0) }))
            Toggle("安静时段", isOn: $engine.settings.quietEnabled)
            if engine.settings.quietEnabled {
                HStack {
                    DatePicker("", selection: minutesBinding(\.quietStartMinutes), displayedComponents: .hourAndMinute).labelsHidden()
                    Text("到")
                    DatePicker("", selection: minutesBinding(\.quietEndMinutes), displayedComponents: .hourAndMinute).labelsHidden()
                }
                Picker("到点时", selection: $engine.settings.quietMode) {
                    ForEach(QuietMode.allCases, id: \.self) { Text($0.label).tag($0) }
                }
            }
            Picker("Claude 预热方式", selection: $engine.settings.claudeMethod) {
                ForEach(ClaudeMethod.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            Toggle("睡眠时定时唤醒（pmset，需管理员密码）", isOn: $engine.settings.pmsetWake)
            if engine.settings.pmsetWake {
                Text("Mac 睡着时定时器不会走，醒来后会立即补发。若想准点发送，可用 pmset 在下次预热前 1 分钟唤醒 Mac。每次安排都会弹出管理员密码框；合盖且未接电源时可能唤醒不了。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button("为下次预热安排唤醒") { engine.scheduleWake() }
            }
        }
        .font(.callout)
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.08)))
    }

    func minutesBinding(_ kp: WritableKeyPath<Settings, Int>) -> Binding<Date> {
        Binding(get: {
            Calendar.current.date(bySettingHour: engine.settings[keyPath: kp] / 60, minute: engine.settings[keyPath: kp] % 60, second: 0, of: Date())!
        }, set: { d in
            let c = Calendar.current.dateComponents([.hour, .minute], from: d)
            engine.settings[keyPath: kp] = (c.hour ?? 0) * 60 + (c.minute ?? 0)
        })
    }
}

/// 命令行模式，便于测试和留证据：
///   QuotaPrewarm --cli status
///   QuotaPrewarm --cli prewarm <claude|codex|agy-gemini|agy-3p> [--force] [--method print|interactive|auto]
enum CLI {
    static func run(_ args: [String]) {
        let settings = Settings.load()
        switch args.first {
        case "status":
            let all = Providers.readAll()
            for t in Target.allCases {
                let s = all[t]!
                print("[\(t.displayName)] \(s.summary)")
                print("    \(json(s.jsonObject))")
            }
        case "prewarm":
            guard args.count > 1, let t = Target.parse(args[1]) else { print("用法：--cli prewarm <claude|codex|agy-gemini|agy-3p>"); return }
            var method: ClaudeMethod?
            if let i = args.firstIndex(of: "--method"), i + 1 < args.count { method = ClaudeMethod(rawValue: args[i + 1]) }
            let o = Prewarmer.run(t, settings: settings, trigger: "命令行", force: args.contains("--force"), claudeMethodOverride: method)
            print("预热前：\(o.before.summary)\n    \(json(o.before.jsonObject))")
            print("命令：\(o.record.command)\n发送时间：\(Fmt.iso(o.record.time))\n退出正常：\(o.record.exitOK)")
            print("输出：\(o.record.output)")
            if let a = o.after { print("预热后：\(a.summary)\n    \(json(a.jsonObject))") }
            print("结论：\(o.record.summary)\(o.record.note.map { "（\($0)）" } ?? "")")
        default:
            print("用法：--cli status | --cli prewarm <target> [--force] [--method print|interactive|auto]")
        }
    }

    static func json(_ o: [String: Any]) -> String {
        guard let d = try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]) else { return "{}" }
        return String(decoding: d, as: UTF8.self)
    }
}
