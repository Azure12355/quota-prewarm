import Foundation
import AppKit
import ServiceManagement

/// 调度核心：定时读额度、算出每家的下次预热时间、到点发送；Mac 醒来后立即补发。
@MainActor
final class Engine: ObservableObject {
    @Published var statuses: [Target: TargetStatus] = [:]
    @Published var settings: Settings { didSet { if settings != oldValue { settings.save(); scheduleTick(after: 1) } } }
    @Published var state: PersistedState
    @Published var running: Set<Target> = []
    @Published var refreshing = false
    @Published var launchAtLogin = SMAppService.mainApp.status == .enabled
    @Published var lastRefresh: Date?
    @Published var notice: String?
    @Published var showSettings = false   // 用 @Published 代替 @State：仅装 Command Line Tools 时 SwiftUI 宏插件不可用

    static let grace: TimeInterval = 60          // 重置后再等 1 分钟，让服务端翻篇
    static let refreshInterval: TimeInterval = 300

    private var timer: Timer?
    private var tickWork: DispatchWorkItem?
    private var deferredLogged: [Target: String] = [:]

    init() {
        settings = Settings.load()
        state = PersistedState.load()
    }

    func start() {
        EventLog.write("app-start", ["version": "0.1"])
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                EventLog.write("wake", [:])
                self?.refresh(then: true)
            }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        refresh(then: true)
    }

    // MARK: 读取

    func refresh(then tickAfter: Bool = false) {
        guard !refreshing else { return }
        refreshing = true
        Task.detached {
            let s = Providers.readAll()
            await MainActor.run {
                self.statuses = s
                self.lastRefresh = Date()
                self.refreshing = false
                EventLog.write("refresh", Dictionary(uniqueKeysWithValues: s.map { ($0.key.rawValue, $0.value.jsonObject as Any) }))
                if tickAfter { self.tick() }
            }
        }
    }

    private func scheduleTick(after seconds: TimeInterval) {
        tickWork?.cancel()
        let w = DispatchWorkItem { [weak self] in Task { @MainActor in self?.tick() } }
        tickWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: w)
    }

    // MARK: 计划

    enum Plan {
        case waiting(Date, String)     // 到点再发
        case dueNow(cycle: String)
        case deferred(Date)            // 安静时段，推迟
        case skipped(String)
        case quietSkip(cycle: String)  // 安静时段，按「跳过」处理
        case disabled
        case unknown(String)
    }

    /// 算出某个目标的下次预热时间。
    func plan(_ t: Target, now: Date = Date()) -> Plan {
        guard settings.isEnabled(t) else { return .disabled }
        var due: Date?
        var cycle = ""
        var why = ""
        if let s = statuses[t] {
            if s.isActive(at: now), let r = s.resetsAt {
                due = r.addingTimeInterval(Self.grace); cycle = "reset@\(Int(r.timeIntervalSince1970))"
                why = s.estimated ? "按估算重置时间" : "窗口重置后"
            } else if s.noActiveWindow || (s.resetsAt != nil && !s.isActive(at: now)) {
                due = now; cycle = s.resetsAt.map { "reset@\(Int($0.timeIntervalSince1970))" } ?? "idle"
            }
        }
        // 兜底：读不出窗口时，用最后一次预热 / 使用时间 + 5 小时
        if due == nil {
            let rec = state.records[t.rawValue]
            let base = [rec?.time, statuses[t]?.lastActivity].compactMap { $0 }.max()
            guard let b = base else { return .unknown(statuses[t]?.error ?? "还没读到额度") }
            due = b.addingTimeInterval(Providers.fiveHours + Self.grace)
            cycle = "fallback@\(Int(b.timeIntervalSince1970))"
            why = "兜底：上次使用/预热 + 5 小时"
        }
        // 失败退避：连续失败后 15 分钟起翻倍，最多 5 小时
        if let last = state.lastAttempt[t.rawValue] {
            let fails = state.failures[t.rawValue] ?? 0
            let minGap = fails == 0 ? 10 * 60 : min(15 * 60 * pow(2, Double(fails - 1)), 5 * 3600)
            if last.addingTimeInterval(minGap) > due! { due = last.addingTimeInterval(minGap); why = fails > 0 ? "失败退避" : "刚预热过" }
        }
        if state.skippedCycle[t.rawValue] == cycle { return .skipped("安静时段已跳过本轮，等你自己用过后再接着预热") }
        if due! > now { return .waiting(due!, why) }
        if settings.inQuietHours(now) {
            return settings.quietMode == .skip ? .quietSkip(cycle: cycle) : .deferred(settings.quietEnd(after: now))
        }
        return .dueNow(cycle: cycle)
    }

    func planText(_ t: Target) -> String {
        switch plan(t) {
        case .waiting(let d, let why): return "下次预热 \(Fmt.time(d))" + (why.isEmpty ? "" : "（\(why)）")
        case .dueNow: return running.contains(t) ? "正在预热…" : "即将预热"
        case .deferred(let d): return "安静时段，推迟到 \(Fmt.time(d))"
        case .skipped(let why): return why
        case .quietSkip: return "安静时段，本轮跳过"
        case .disabled: return "已关闭"
        case .unknown(let why): return "暂不预热：\(why)"
        }
    }

    // MARK: 执行

    func tick() {
        let now = Date()
        // 状态旧了就先刷新
        if let l = lastRefresh, now.timeIntervalSince(l) > Self.refreshInterval, !refreshing { refresh(then: true); return }
        // 有目标按缓存已到点，但缓存是到点之前读的：先刷新确认（可能你已经自己用过了）
        for t in Target.allCases where !running.contains(t) {
            if case .dueNow = plan(t), let s = statuses[t], let r = s.resetsAt, s.readAt < r, !refreshing {
                refresh(then: true); return
            }
        }
        for t in Target.allCases where !running.contains(t) {
            switch plan(t, now: now) {
            case .dueNow(let cycle):
                deferredLogged[t] = nil
                fire(t, trigger: "定时", cycle: cycle)
            case .quietSkip(let cycle):
                state.skippedCycle[t.rawValue] = cycle; state.save()
                EventLog.write("skipped-quiet", ["target": t.rawValue, "cycle": cycle])
            case .deferred(let d):
                if deferredLogged[t] != Fmt.iso(d) { deferredLogged[t] = Fmt.iso(d); EventLog.write("deferred", ["target": t.rawValue, "until": Fmt.iso(d)]) }
            default:
                break
            }
        }
    }

    func prewarmNow(_ t: Target) { fire(t, trigger: "手动", cycle: nil, force: true) }

    func prewarmAllNow() { for t in Target.allCases where settings.isEnabled(t) { prewarmNow(t) } }

    private func fire(_ t: Target, trigger: String, cycle: String?, force: Bool = false) {
        guard !running.contains(t) else { return }
        running.insert(t)
        state.lastAttempt[t.rawValue] = Date(); state.save()
        let settings = self.settings
        Task.detached {
            let o = Prewarmer.run(t, settings: settings, trigger: trigger, force: force)
            await MainActor.run {
                self.running.remove(t)
                if o.record.command != "-" || self.state.records[t.rawValue] == nil { self.state.records[t.rawValue] = o.record }
                let success = o.record.verified == true || (o.record.verified == nil && o.record.exitOK)
                if o.record.command == "-" {
                    // 窗口其实还在计时，没发送：不算失败
                    self.state.failures[t.rawValue] = 0
                } else {
                    self.state.failures[t.rawValue] = success ? 0 : (self.state.failures[t.rawValue] ?? 0) + 1
                }
                if let cycle, !success, o.record.command != "-" { EventLog.write("cycle-failed", ["target": t.rawValue, "cycle": cycle]) }
                if let a = o.after { self.statuses[t] = a }
                self.state.save()
                if self.settings.pmsetWake { self.notice = "已开启定时唤醒：如需为下次预热安排唤醒，点「安排唤醒」。" }
            }
        }
    }

    // MARK: 开机启动

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            notice = "开机启动设置失败：\(error.localizedDescription)"
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    // MARK: pmset 定时唤醒（可选，默认关）

    var nextDueDate: Date? {
        Target.allCases.compactMap { t -> Date? in
            if case .waiting(let d, _) = plan(t) { return d }
            if case .deferred(let d) = plan(t) { return d }
            return nil
        }.min()
    }

    /// 用 osascript 申请管理员权限，执行 `pmset schedule wake`，在下次预热前 1 分钟唤醒 Mac。
    func scheduleWake() {
        guard let due = nextDueDate else { notice = "没有待发的预热"; return }
        let wake = due.addingTimeInterval(-60)
        let f = DateFormatter(); f.dateFormat = "MM/dd/yy HH:mm:ss"
        let cmd = "pmset schedule wake \\\"\(f.string(from: wake))\\\""
        let script = "do shell script \"\(cmd)\" with administrator privileges"
        Task.detached {
            let r = Shell.run("/usr/bin/osascript", ["-e", script], timeout: 120)
            await MainActor.run {
                self.notice = r.status == 0 ? "已安排 \(Fmt.time(wake)) 唤醒" : "安排唤醒失败：\(r.stderr.trimmingCharacters(in: .whitespacesAndNewlines))"
                EventLog.write("pmset", ["wakeAt": Fmt.iso(wake), "ok": r.status == 0])
            }
        }
    }
}
