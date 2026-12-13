import Foundation

/// 发送预热消息，并在发送后重读额度确认新窗口确实开始计时。
enum Prewarmer {
    struct Outcome {
        var record: PrewarmRecord
        var before: TargetStatus
        var after: TargetStatus?
    }

    /// 预热命令（不含可执行文件路径的展示版本也一并返回，用于日志）
    static func command(for t: Target, settings: Settings, interactive: Bool = false) -> (exe: String, args: [String])? {
        let msg = settings.message
        switch t {
        case .claude:
            guard let exe = Shell.resolve("claude") else { return nil }
            if interactive { return (exe, ["--model", settings.claudeModel, msg]) }
            return (exe, ["-p", msg, "--model", settings.claudeModel])
        case .codex:
            guard let exe = Shell.resolve("codex") else { return nil }
            return (exe, ["exec", "--skip-git-repo-check", "--ephemeral", "-s", "read-only",
                          "-m", settings.codexModel, "-c", "model_reasoning_effort=\"low\"", msg])
        case .agyGemini, .agyThirdParty:
            guard let exe = Shell.resolve("agy") else { return nil }
            let model = t == .agyGemini ? settings.agyGeminiModel : settings.agyThirdPartyModel
            return (exe, ["-p", msg, "--model", model, "--print-timeout", "120s"])
        }
    }

    static func display(_ c: (exe: String, args: [String])) -> String {
        ([URL(fileURLWithPath: c.exe).lastPathComponent] + c.args.map { $0.contains(" ") || $0.contains("\"") ? "'\($0)'" : $0 })
            .joined(separator: " ")
    }

    /// 完整流程：读前状态 → 发送 → 等待 → 读后状态确认。force=false 时窗口仍在计时就不发。
    static func run(_ t: Target, settings: Settings, trigger: String, force: Bool = false,
                    claudeMethodOverride: ClaudeMethod? = nil) -> Outcome {
        let before = Providers.read(t)
        EventLog.write("before", ["target": t.rawValue, "trigger": trigger, "status": before.jsonObject])
        if !force && before.isActive() && before.error == nil {
            let rec = PrewarmRecord(time: Date(), command: "-", exitOK: true, output: "", verified: nil,
                                    newResetsAt: before.resetsAt, trigger: trigger,
                                    note: "窗口仍在计时（\(Fmt.time(before.resetsAt!)) 重置），未发送")
            EventLog.write("skip-active", ["target": t.rawValue, "resetsAt": Fmt.iso(before.resetsAt!)])
            return Outcome(record: rec, before: before, after: before)
        }
        let method = claudeMethodOverride ?? settings.claudeMethod
        var attempts: [(interactive: Bool, label: String)] = [(false, "")]
        if t == .claude {
            switch method {
            case .print: attempts = [(false, "-p")]
            case .interactive: attempts = [(true, "交互式")]
            case .auto: attempts = [(false, "-p"), (true, "交互式")]
            }
        }
        var last: Outcome?
        for (i, a) in attempts.enumerated() {
            guard let cmd = command(for: t, settings: settings, interactive: a.interactive) else {
                let rec = PrewarmRecord(time: Date(), command: "-", exitOK: false, output: "找不到 \(t.toolName) 命令行",
                                        verified: nil, newResetsAt: nil, trigger: trigger, note: nil)
                return Outcome(record: rec, before: before, after: nil)
            }
            let sent = Date()
            let shown = display(cmd) + (a.interactive ? "（伪终端交互式）" : "")
            EventLog.write("send", ["target": t.rawValue, "command": shown, "trigger": trigger])
            let r = a.interactive ? PTY.runClaudeInteractive(exe: cmd.exe, args: cmd.args)
                                  : Shell.run(cmd.exe, cmd.args, timeout: 180)
            let ok = a.interactive
                ? !r.stdout.contains("didn't start") && !r.timedOut && r.stdout.count > 0
                : r.status == 0 && !r.timedOut
            EventLog.write("sent", ["target": t.rawValue, "command": shown, "exitCode": r.status, "timedOut": r.timedOut,
                                    "seconds": Int(r.duration), "output": Redact.clean(r.combinedTail)])
            let (after, verified) = verify(t, sentAt: sent, before: before)
            var rec = PrewarmRecord(time: sent, command: shown, exitOK: ok, output: Redact.clean(r.combinedTail),
                                    verified: verified, newResetsAt: after?.resetsAt, trigger: trigger, note: nil)
            if verified == false && i + 1 < attempts.count { rec.note = "-p 未让窗口开始计时，改用交互式重试" }
            EventLog.write("after", ["target": t.rawValue, "verified": verified.map { $0 as Any } ?? NSNull(),
                                     "status": after?.jsonObject ?? [:]])
            last = Outcome(record: rec, before: before, after: after)
            if verified != false || !ok { break }
        }
        return last!
    }

    /// 发送后重读：新窗口的重置时间应在「发送时间 + 5 小时」附近。服务端可能有延迟，最多重读 3 次。
    static func verify(_ t: Target, sentAt: Date, before: TargetStatus) -> (TargetStatus?, Bool?) {
        var after: TargetStatus?
        for wait in [15.0, 45.0, 90.0] {
            Thread.sleep(forTimeInterval: wait)
            let s = Providers.read(t)
            after = s
            if s.estimated || (s.error != nil && s.resetsAt == nil) { continue }
            if s.isActive(), let r = s.resetsAt, r > sentAt.addingTimeInterval(4 * 3600) { return (s, true) }
        }
        guard let a = after else { return (nil, nil) }
        if a.estimated || a.error != nil { return (a, nil) }
        return (a, false)
    }
}

enum Redact {
    /// 去掉看起来像令牌的长串
    static func clean(_ s: String) -> String {
        var out = s
        for pattern in [#"sk-[A-Za-z0-9_\-]{16,}"#, #"eyJ[A-Za-z0-9_\-\.]{20,}"#, #"Bearer [A-Za-z0-9_\-\.]{16,}"#] {
            out = out.replacingOccurrences(of: pattern, with: "[已隐去]", options: .regularExpression)
        }
        // 去掉终端控制序列
        out = out.replacingOccurrences(of: #"\u{1B}\[[0-9;?]*[ -/]*[@-~]"#, with: "", options: .regularExpression)
        out = out.replacingOccurrences(of: #"\u{1B}\][^\u{07}]*\u{07}"#, with: "", options: .regularExpression)
        return out
    }
}

/// 在伪终端里启动交互式 claude：带初始消息启动，遇到「信任此文件夹」提示就回车确认，
/// 回复结束（输出静默数秒）后输入 /exit 退出。
enum PTY {
    static func runClaudeInteractive(exe: String, args: [String], timeout: TimeInterval = 120) -> ShellResult {
        let start = Date()
        var master: Int32 = 0, slave: Int32 = 0
        var ws = winsize(ws_row: 40, ws_col: 120, ws_xpixel: 0, ws_ypixel: 0)
        guard openpty(&master, &slave, nil, nil, &ws) == 0 else {
            return ShellResult(status: -1, stdout: "", stderr: "openpty 失败", timedOut: false, duration: 0)
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        p.environment = Shell.childEnvironment
        p.currentDirectoryURL = URL(fileURLWithPath: Shell.workDir)
        let slaveHandle = FileHandle(fileDescriptor: slave, closeOnDealloc: false)
        p.standardInput = slaveHandle; p.standardOutput = slaveHandle; p.standardError = slaveHandle
        do { try p.run() } catch {
            close(master); close(slave)
            return ShellResult(status: -1, stdout: "", stderr: "启动失败：\(error)", timedOut: false, duration: 0)
        }
        close(slave)
        let flags = fcntl(master, F_GETFL); _ = fcntl(master, F_SETFL, flags | O_NONBLOCK)
        var output = Data()
        var lastOutput = Date()
        var trustAnswered = false, exitSent = false, exitSentAt = Date.distantFuture
        var buf = [UInt8](repeating: 0, count: 8192)
        func send(_ s: String) { _ = s.withCString { write(master, $0, strlen($0)) } }
        var timedOut = false
        while p.isRunning {
            let n = read(master, &buf, buf.count)
            if n > 0 { output.append(buf, count: n); lastOutput = Date() }
            let text = String(decoding: output.suffix(4000), as: UTF8.self).lowercased()
            let elapsed = Date().timeIntervalSince(start)
            if !trustAnswered && (text.contains("trust") && text.contains("folder")) {
                // 选项顺序是「No, exit」「Yes, I trust this folder」，默认选中 No：先按下方向键再回车。
                // 只会对应用自己的工作目录（~/Library/Application Support/QuotaPrewarm/workdir）出现一次。
                Thread.sleep(forTimeInterval: 1.5); send("\u{1B}[B"); Thread.sleep(forTimeInterval: 0.5); send("\r")
                trustAnswered = true; lastOutput = Date()
            }
            if !exitSent && elapsed > 20 && Date().timeIntervalSince(lastOutput) > 6 {
                send("/exit"); Thread.sleep(forTimeInterval: 0.5); send("\r"); exitSent = true; exitSentAt = Date()
            }
            if exitSent && Date().timeIntervalSince(exitSentAt) > 10 {
                send("\u{03}"); Thread.sleep(forTimeInterval: 0.5); send("\u{03}")
                Thread.sleep(forTimeInterval: 2); if p.isRunning { p.terminate() }
            }
            if elapsed > timeout { timedOut = true; p.terminate(); break }
            if n <= 0 { Thread.sleep(forTimeInterval: 0.1) }
        }
        p.waitUntilExit()
        close(master)
        let text = String(decoding: output, as: UTF8.self)
        return ShellResult(status: p.terminationStatus, stdout: text, stderr: "", timedOut: timedOut,
                           duration: Date().timeIntervalSince(start))
    }
}
