import Foundation

/// 读取三家的 5 小时窗口状态。所有函数都是同步的，在后台线程调用。
/// 只读：不刷新令牌、不改配置、不写登录状态。
enum Providers {
    static let fiveHours: TimeInterval = 5 * 3600

    static func readAll() -> [Target: TargetStatus] {
        var result: [Target: TargetStatus] = [:]
        let lock = NSLock()
        let group = DispatchGroup()
        group.enter(); DispatchQueue.global().async {
            let s = Claude.read(); lock.lock(); result[.claude] = s; lock.unlock(); group.leave()
        }
        group.enter(); DispatchQueue.global().async {
            let s = Codex.read(); lock.lock(); result[.codex] = s; lock.unlock(); group.leave()
        }
        group.enter(); DispatchQueue.global().async {
            let s = Antigravity.read(); lock.lock(); result.merge(s) { $1 }; lock.unlock(); group.leave()
        }
        group.wait()
        return result
    }

    static func read(_ t: Target) -> TargetStatus {
        switch t {
        case .claude: return Claude.read()
        case .codex: return Codex.read()
        case .agyGemini, .agyThirdParty:
            return Antigravity.read()[t] ?? TargetStatus(source: "agy usage", error: "没有这个分组")
        }
    }
}

// MARK: - Claude Code

enum Claude {
    /// (b) Claude Code 登录用的 OAuth 令牌在钥匙串「Claude Code-credentials」里，
    /// 用它请求 https://api.anthropic.com/api/oauth/usage，读 five_hour.resets_at。
    /// 思路参考 steipete/CodexBar（MIT）。令牌过期时不去刷新（刷新会改登录状态），直接走本地日志兜底。
    static func read() -> TargetStatus {
        var oauthError: String
        switch readOAuth() {
        case .success(let s): return s
        case .failure(let e): oauthError = e.message
        }
        var s = readLocalLogs()
        s.error = "用量接口读不到（\(oauthError)），已改用本地日志估算"
        return s
    }

    struct Err: Error { let message: String }

    static func readOAuth() -> Result<TargetStatus, Err> {
        let r = Shell.run("/usr/bin/security", ["find-generic-password", "-s", "Claude Code-credentials", "-w"], timeout: 15)
        guard r.status == 0, let data = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = obj["claudeAiOauth"] as? [String: Any],
              let token = oauth["accessToken"] as? String else {
            return .failure(Err(message: "钥匙串里没有 Claude Code 登录信息"))
        }
        if let exp = oauth["expiresAt"] as? Double, Date(timeIntervalSince1970: exp / 1000) < Date() {
            return .failure(Err(message: "登录令牌已过期，打开一次 claude 会自动刷新"))
        }
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!)
        req.timeoutInterval = 15
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        req.setValue("quota-prewarm/0.1", forHTTPHeaderField: "User-Agent")
        let (body, code, netErr) = syncRequest(req)
        if let netErr { return .failure(Err(message: "网络错误：\(netErr)")) }
        guard code == 200, let body,
              let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            return .failure(Err(message: code == 429 ? "接口限流（HTTP 429）" : "HTTP \(code)"))
        }
        var s = TargetStatus(source: "OAuth 用量接口 five_hour")
        if let fh = json["five_hour"] as? [String: Any] {
            s.usedPercent = (fh["utilization_precise"] as? Double) ?? (fh["utilization"] as? Double)
            if let ra = fh["resets_at"] as? String, let d = ISO8601DateFormatter.parseAny(ra) {
                s.resetsAt = d
                s.noActiveWindow = d <= Date()
            } else {
                s.noActiveWindow = true
            }
        } else {
            s.noActiveWindow = true
        }
        s.lastActivity = latestLocalActivity()
        return .success(s)
    }

    /// (a) 兜底：按 ccusage 的办法从 ~/.claude/projects/**/*.jsonl 推算 5 小时块：
    /// 块起点 = 第一条消息所在整点；超过 5 小时或与上一条间隔超过 5 小时就开新块。只能看到本机的使用。
    static func readLocalLogs() -> TargetStatus {
        var s = TargetStatus(source: "本地日志估算（ccusage 算法）")
        s.estimated = true
        let stamps = recentTimestamps(within: 10 * 3600)
        s.lastActivity = stamps.last
        guard !stamps.isEmpty else { s.noActiveWindow = true; return s }
        var blockStart = floorHour(stamps[0]), prev = stamps[0]
        for t in stamps.dropFirst() {
            if t >= blockStart.addingTimeInterval(Providers.fiveHours) || t.timeIntervalSince(prev) > Providers.fiveHours {
                blockStart = floorHour(t)
            }
            prev = t
        }
        let end = blockStart.addingTimeInterval(Providers.fiveHours)
        s.resetsAt = end
        s.noActiveWindow = end <= Date()
        return s
    }

    /// 最后一次本地使用时间：取会话文件的最新修改时间即可，不用逐行解析
    static func latestLocalActivity() -> Date? {
        let root = URL(fileURLWithPath: Shell.home).appendingPathComponent(".claude/projects")
        guard let en = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey]) else { return nil }
        var latest: Date?
        for case let url as URL in en where url.pathExtension == "jsonl" {
            if let m = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, m > (latest ?? .distantPast) { latest = m }
        }
        return latest
    }

    /// 只读文件末尾一段，避免大会话文件拖慢
    static func tail(_ url: URL, bytes: UInt64 = 2_000_000) -> String? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        try? h.seek(toOffset: size > bytes ? size - bytes : 0)
        return String(decoding: h.readDataToEndOfFile(), as: UTF8.self)
    }

    static func recentTimestamps(within window: TimeInterval) -> [Date] {
        let root = URL(fileURLWithPath: Shell.home).appendingPathComponent(".claude/projects")
        let cutoff = Date().addingTimeInterval(-window)
        guard let en = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey]) else { return [] }
        var stamps: [Date] = []
        for case let url as URL in en where url.pathExtension == "jsonl" {
            guard let m = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, m > cutoff,
                  let text = tail(url) else { continue }
            for line in text.split(separator: "\n") where line.contains("\"type\":\"assistant\"") || line.contains("\"type\":\"user\"") {
                guard let r = line.range(of: #""timestamp":"([^"]+)""#, options: .regularExpression) else { continue }
                let raw = line[r].dropFirst(13).dropLast(1)
                if let d = ISO8601DateFormatter.parseAny(String(raw)), d > cutoff { stamps.append(d) }
            }
        }
        return stamps.sorted()
    }

    static func floorHour(_ d: Date) -> Date {
        Calendar.current.dateInterval(of: .hour, for: d)?.start ?? d
    }
}

// MARK: - Codex

enum Codex {
    /// 首选 `codex app-server` 的 JSON-RPC 方法 account/rateLimits/read（实时，CodexBar 也这么读）；
    /// 失败时退回 ~/.codex/sessions 下最近 rollout jsonl 里的 rate_limits（只在用过 codex 之后才更新）。
    static func read() -> TargetStatus {
        if let s = readAppServer() { return s }
        var s = readRollout()
        s.error = (s.error.map { $0 + "；" } ?? "") + "app-server 读取失败，用的是最近一次会话记录"
        return s
    }

    static func readAppServer() -> TargetStatus? {
        guard let exe = Shell.resolve("codex") else { return nil }
        let lines = [
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"quota-prewarm","version":"0.1"}}}"#,
            #"{"jsonrpc":"2.0","method":"initialized"}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"account/rateLimits/read"}"#,
        ]
        guard let resp = JSONRPC.call(exe: exe, args: ["app-server"], lines: lines, waitForId: 2, timeout: 25),
              let result = resp["result"] as? [String: Any],
              let rl = result["rateLimits"] as? [String: Any] else { return nil }
        var s = TargetStatus(source: "codex app-server rateLimits")
        let primary = rl["primary"] as? [String: Any]
        fill(&s, primary: primary, eventTime: Date())
        return s
    }

    static func fill(_ s: inout TargetStatus, primary: [String: Any]?, eventTime: Date) {
        guard let p = primary else { s.noActiveWindow = true; return }
        s.usedPercent = (p["usedPercent"] as? Double) ?? (p["used_percent"] as? Double)
        let mins = (p["windowDurationMins"] as? Double) ?? (p["window_minutes"] as? Double) ?? 300
        var reset: Date?
        if let t = (p["resetsAt"] as? Double) ?? (p["resets_at"] as? Double) { reset = Date(timeIntervalSince1970: t) }
        else if let sec = p["resets_in_seconds"] as? Double { reset = eventTime.addingTimeInterval(sec) }
        guard let r = reset else { s.noActiveWindow = true; return }
        s.resetsAt = r
        s.noActiveWindow = r <= Date()
        // 没有活动窗口时，服务端可能返回「现在 + 窗口长度」的滚动值且用量为 0，这种不算在计时
        if (s.usedPercent ?? 1) == 0, abs(r.timeIntervalSince(Date().addingTimeInterval(mins * 60))) < 120 {
            s.noActiveWindow = true
        }
    }

    static func readRollout() -> TargetStatus {
        var s = TargetStatus(source: "~/.codex/sessions rollout")
        let root = URL(fileURLWithPath: Shell.home).appendingPathComponent(".codex/sessions")
        let cutoff = Date().addingTimeInterval(-2 * 86400)
        var files: [(URL, Date)] = []
        if let en = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey]) {
            for case let url as URL in en where url.pathExtension == "jsonl" {
                if let m = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, m > cutoff {
                    files.append((url, m))
                }
            }
        }
        for (url, _) in files.sorted(by: { $0.1 > $1.1 }) {
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            for line in text.split(separator: "\n").reversed() where line.contains("\"rate_limits\"") {
                guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
                let ts = (obj["timestamp"] as? String).flatMap(ISO8601DateFormatter.parseAny) ?? Date()
                let payload = obj["payload"] as? [String: Any]
                let rl = (payload?["rate_limits"] ?? obj["rate_limits"]) as? [String: Any]
                fill(&s, primary: rl?["primary"] as? [String: Any], eventTime: ts)
                s.lastActivity = ts
                s.estimated = true
                return s
            }
        }
        s.error = "最近两天没有 codex 会话记录"
        return s
    }
}

// MARK: - Antigravity

enum Antigravity {
    /// `agy usage --json` 直接给出各分组的 5 小时 / 每周桶和 reset_time，比去找 language server 端口和 csrf token 简单稳定。
    /// 5 小时桶没有 reset_time = 该组没有活动窗口。
    static func read() -> [Target: TargetStatus] {
        func fail(_ msg: String) -> [Target: TargetStatus] {
            [.agyGemini: TargetStatus(source: "agy usage", error: msg), .agyThirdParty: TargetStatus(source: "agy usage", error: msg)]
        }
        guard let exe = Shell.resolve("agy") else { return fail("找不到 agy 命令") }
        let r = Shell.run(exe, ["usage", "--json"], timeout: 45)
        guard r.status == 0, let start = r.stdout.firstIndex(of: "{"),
              let obj = try? JSONSerialization.jsonObject(with: Data(r.stdout[start...].utf8)) as? [String: Any],
              let groups = ((obj["command"] as? [String: Any])?["data"] as? [String: Any])?["groups"] as? [[String: Any]] else {
            return fail(r.timedOut ? "agy usage 超时" : "agy usage 输出无法解析（退出码 \(r.status)）")
        }
        var out: [Target: TargetStatus] = [:]
        for g in groups {
            let name = (g["name"] as? String) ?? ""
            let target: Target = name.lowercased().contains("gemini") ? .agyGemini : .agyThirdParty
            var s = TargetStatus(source: "agy usage · \(name)")
            let buckets = (g["buckets"] as? [[String: Any]]) ?? []
            if let b = buckets.first(where: { ($0["window"] as? String) == "5h" }) {
                if let f = b["remaining_fraction"] as? Double { s.usedPercent = (1 - f) * 100 }
                if let rt = b["reset_time"] as? String, let d = ISO8601DateFormatter.parseAny(rt) {
                    s.resetsAt = d
                    s.noActiveWindow = d <= Date()
                } else {
                    s.noActiveWindow = true
                }
            } else {
                s.error = "没有 5 小时额度桶"
            }
            out[target] = s
        }
        for t in [Target.agyGemini, .agyThirdParty] where out[t] == nil {
            out[t] = TargetStatus(source: "agy usage", error: "输出里没有这个分组")
        }
        return out
    }
}

// MARK: - helpers

func syncRequest(_ req: URLRequest) -> (Data?, Int, String?) {
    let sem = DispatchSemaphore(value: 0)
    var result: (Data?, Int, String?) = (nil, 0, nil)
    URLSession.shared.dataTask(with: req) { data, resp, err in
        result = (data, (resp as? HTTPURLResponse)?.statusCode ?? 0, err?.localizedDescription)
        sem.signal()
    }.resume()
    _ = sem.wait(timeout: .now() + req.timeoutInterval + 5)
    return result
}

/// 极简 JSON-RPC over stdio：写入几行请求，等到指定 id 的响应就结束子进程。
enum JSONRPC {
    static func call(exe: String, args: [String], lines: [String], waitForId: Int, timeout: TimeInterval) -> [String: Any]? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        p.environment = Shell.childEnvironment
        p.currentDirectoryURL = URL(fileURLWithPath: Shell.workDir)
        let inPipe = Pipe(), outPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        for l in lines { inPipe.fileHandleForWriting.write((l + "\n").data(using: .utf8)!) }
        var buffer = Data()
        var found: [String: Any]?
        let lock = NSLock()
        outPipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            lock.lock(); defer { lock.unlock() }
            if d.isEmpty { return }
            buffer.append(d)
            while let nl = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<nl]
                buffer.removeSubrange(buffer.startIndex...nl)
                if let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                   (obj["id"] as? Int) == waitForId { found = obj }
            }
        }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline && p.isRunning {
            lock.lock(); let done = found != nil; lock.unlock()
            if done { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        outPipe.fileHandleForReading.readabilityHandler = nil
        try? inPipe.fileHandleForWriting.close()
        if p.isRunning { p.terminate() }
        lock.lock(); defer { lock.unlock() }
        return found
    }
}
