import Foundation

/// 预热目标。Antigravity 有两个各自独立计时的 5 小时组（Gemini 组、Claude/GPT 组），所以拆成两个目标。
enum Target: String, CaseIterable, Codable, Identifiable {
    case claude, codex, agyGemini, agyThirdParty
    var id: String { rawValue }

    var toolName: String {
        switch self {
        case .claude: return "Claude Code"
        case .codex: return "Codex"
        case .agyGemini, .agyThirdParty: return "Antigravity"
        }
    }
    var displayName: String {
        switch self {
        case .claude: return "Claude Code"
        case .codex: return "Codex"
        case .agyGemini: return "Antigravity · Gemini 组"
        case .agyThirdParty: return "Antigravity · Claude/GPT 组"
        }
    }
    var shortName: String {
        switch self {
        case .claude: return "Claude"
        case .codex: return "Codex"
        case .agyGemini: return "AG-Gemini"
        case .agyThirdParty: return "AG-Claude/GPT"
        }
    }
    static func parse(_ s: String) -> Target? {
        let k = s.lowercased()
        return Target.allCases.first { $0.rawValue.lowercased() == k || $0.shortName.lowercased() == k }
            ?? ["claude": .claude, "codex": .codex, "agy": .agyGemini, "gemini": .agyGemini, "agy-gemini": .agyGemini,
                "agy-3p": .agyThirdParty, "3p": .agyThirdParty][k]
    }
}

/// 某个目标当前的 5 小时窗口状态。
struct TargetStatus: Codable {
    /// 当前窗口的重置时间；nil 表示没有活动窗口或读不出来
    var resetsAt: Date?
    /// 确认现在没有活动窗口（额度已刷新、下一条消息才开始计时）
    var noActiveWindow: Bool = false
    var usedPercent: Double?
    /// 读取方式，例如「OAuth 用量接口」「本地日志估算」
    var source: String
    /// 读不出来的原因；有值时 resetsAt 只是兜底估算或为空
    var error: String?
    var readAt: Date = Date()
    /// 本地能看到的最后一次使用时间（兜底用）
    var lastActivity: Date?
    /// resetsAt 是估算值（不是服务端给的）
    var estimated: Bool = false

    func isActive(at now: Date = Date()) -> Bool {
        if let r = resetsAt, r > now, !noActiveWindow { return true }
        return false
    }

    var summary: String {
        let f = Fmt.time
        var parts: [String] = []
        if let e = error { parts.append("读取失败：\(e)") }
        if isActive() {
            parts.append("计时中，\(f(resetsAt!)) 重置\(estimated ? "（估算）" : "")")
        } else if noActiveWindow {
            parts.append("无活动窗口（额度已刷新）")
        } else if let r = resetsAt {
            parts.append("窗口已于 \(f(r)) 到期\(estimated ? "（估算）" : "")")
        }
        if let u = usedPercent { parts.append("已用 \(Int(u.rounded()))%") }
        return parts.joined(separator: " · ")
    }

    var jsonObject: [String: Any] {
        var o: [String: Any] = ["source": source, "noActiveWindow": noActiveWindow, "estimated": estimated,
                                "readAt": Fmt.iso(readAt)]
        if let r = resetsAt { o["resetsAt"] = Fmt.iso(r) }
        if let u = usedPercent { o["usedPercent"] = u }
        if let e = error { o["error"] = e }
        if let a = lastActivity { o["lastActivity"] = Fmt.iso(a) }
        return o
    }
}

struct PrewarmRecord: Codable {
    var time: Date
    var command: String
    var exitOK: Bool
    var output: String
    /// 预热后重读额度确认新窗口已开始计时：true 确认 / false 未生效 / nil 无法确认
    var verified: Bool?
    var newResetsAt: Date?
    var trigger: String
    var note: String?

    var summary: String {
        var s = "\(Fmt.dateTime(time)) "
        switch verified {
        case .some(true): s += "✓ 已生效"
        case .some(false): s += exitOK ? "⚠︎ 已发送但窗口未开始计时" : "✗ 失败"
        case .none: s += exitOK ? "✓ 已发送（无法确认）" : "✗ 失败"
        }
        if let r = newResetsAt, verified == true { s += "，新窗口 \(Fmt.time(r)) 重置" }
        return s
    }
}

enum QuietMode: String, Codable, CaseIterable { case skip, defer_
    var label: String { self == .skip ? "跳过" : "推迟到时段结束再发" }
}

enum ClaudeMethod: String, Codable, CaseIterable {
    case auto, print, interactive
    var label: String {
        switch self {
        case .auto: return "自动（先 -p，未生效再用交互式）"
        case .print: return "claude -p（无交互）"
        case .interactive: return "交互式（伪终端）"
        }
    }
}

struct Settings: Codable, Equatable {
    var enabled: [String: Bool] = Dictionary(uniqueKeysWithValues: Target.allCases.map { ($0.rawValue, true) })
    var quietEnabled = false
    var quietStartMinutes = 2 * 60
    var quietEndMinutes = 7 * 60
    var quietMode: QuietMode = .skip
    var claudeMethod: ClaudeMethod = .auto
    var pmsetWake = false
    var claudeModel = "haiku"
    var codexModel = "gpt-6-luna"
    var agyGeminiModel = "gemini-4-hydrogen-low"
    var agyThirdPartyModel = "claude-sonnet-5-5-low"
    var message = "hi"

    func isEnabled(_ t: Target) -> Bool { enabled[t.rawValue] ?? true }

    func inQuietHours(_ date: Date) -> Bool {
        guard quietEnabled else { return false }
        let c = Calendar.current.dateComponents([.hour, .minute], from: date)
        let m = (c.hour ?? 0) * 60 + (c.minute ?? 0)
        if quietStartMinutes == quietEndMinutes { return false }
        if quietStartMinutes < quietEndMinutes { return m >= quietStartMinutes && m < quietEndMinutes }
        return m >= quietStartMinutes || m < quietEndMinutes
    }

    /// date 所在安静时段的结束时刻
    func quietEnd(after date: Date) -> Date {
        let cal = Calendar.current
        var d = cal.date(bySettingHour: quietEndMinutes / 60, minute: quietEndMinutes % 60, second: 0, of: date)!
        if d <= date { d = cal.date(byAdding: .day, value: 1, to: d)! }
        return d
    }

    static func load() -> Settings {
        if let data = UserDefaults.standard.data(forKey: "settings"),
           let s = try? JSONDecoder().decode(Settings.self, from: data) { return s }
        return Settings()
    }
    func save() {
        if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: "settings") }
    }
}

/// 持久化的运行状态（上次预热、跳过记录、失败次数）。
struct PersistedState: Codable {
    var records: [String: PrewarmRecord] = [:]
    var skippedCycle: [String: String] = [:]
    var failures: [String: Int] = [:]
    var lastAttempt: [String: Date] = [:]

    static func load() -> PersistedState {
        guard let data = try? Data(contentsOf: AppPaths.stateFile) else { return PersistedState() }
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601
        return (try? d.decode(PersistedState.self, from: data)) ?? PersistedState()
    }
    func save() {
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? e.encode(self) { try? data.write(to: AppPaths.stateFile, options: .atomic) }
    }
}

enum Fmt {
    static func time(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = Calendar.current.isDateInToday(d) ? "HH:mm" : "M/d HH:mm"
        return f.string(from: d)
    }
    static func dateTime(_ d: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "M/d HH:mm"; return f.string(from: d)
    }
    static func iso(_ d: Date) -> String { ISO8601DateFormatter.local.string(from: d) }
}
