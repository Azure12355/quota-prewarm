import Foundation

/// 运行外部命令。GUI 启动时 PATH 只有 /usr/bin:/bin 之类，这里统一补全。
struct ShellResult {
    var status: Int32
    var stdout: String
    var stderr: String
    var timedOut: Bool
    var duration: TimeInterval

    var combinedTail: String {
        let s = (stdout + (stderr.isEmpty ? "" : "\n[stderr]\n" + stderr)).trimmingCharacters(in: .whitespacesAndNewlines)
        return s.count > 600 ? "…" + String(s.suffix(600)) : s
    }
}

enum Shell {
    static var home: String { NSHomeDirectory() }

    static var searchPaths: [String] {
        ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "\(home)/.npm-global/bin",
         "\(home)/.bun/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
    }

    /// 子进程环境：补 PATH；去掉会改变计费方式或嵌套行为的变量（如 ANTHROPIC_API_KEY 会让 claude 走 API 计费而不是会员额度）。
    static var childEnvironment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        for key in env.keys where key.hasPrefix("CLAUDE") || key.hasPrefix("ANTHROPIC_") || key.hasPrefix("ORCA_") {
            env.removeValue(forKey: key)
        }
        var parts = searchPaths
        for p in (env["PATH"] ?? "").split(separator: ":").map(String.init) where !parts.contains(p) { parts.append(p) }
        env["PATH"] = parts.joined(separator: ":")
        env["HOME"] = home
        env["TERM"] = env["TERM"] ?? "xterm-256color"
        env["NO_COLOR"] = "1"
        return env
    }

    static func resolve(_ name: String) -> String? {
        if name.hasPrefix("/") { return FileManager.default.isExecutableFile(atPath: name) ? name : nil }
        for dir in (childEnvironment["PATH"] ?? "").split(separator: ":") {
            let p = "\(dir)/\(name)"
            if FileManager.default.isExecutableFile(atPath: p) { return p }
        }
        return nil
    }

    static var workDir: String {
        let dir = AppPaths.support.appendingPathComponent("workdir").path
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 同步执行（请在后台线程调用）。
    static func run(_ exe: String, _ args: [String], cwd: String? = nil, timeout: TimeInterval = 60) -> ShellResult {
        let start = Date()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        p.environment = childEnvironment
        p.currentDirectoryURL = URL(fileURLWithPath: cwd ?? workDir)
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = FileHandle.nullDevice
        var outData = Data(), errData = Data()
        let group = DispatchGroup()
        do { try p.run() } catch {
            return ShellResult(status: -1, stdout: "", stderr: "启动失败：\(error.localizedDescription)", timedOut: false, duration: 0)
        }
        group.enter(); DispatchQueue.global().async { outData = out.fileHandleForReading.readDataToEndOfFile(); group.leave() }
        group.enter(); DispatchQueue.global().async { errData = err.fileHandleForReading.readDataToEndOfFile(); group.leave() }
        var timedOut = false
        let deadline = Date().addingTimeInterval(timeout)
        while p.isRunning {
            if Date() > deadline { timedOut = true; p.terminate(); Thread.sleep(forTimeInterval: 1); if p.isRunning { kill(p.processIdentifier, SIGKILL) }; break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        _ = group.wait(timeout: .now() + 3)
        p.waitUntilExit()
        return ShellResult(status: p.terminationStatus,
                           stdout: String(decoding: outData, as: UTF8.self),
                           stderr: String(decoding: errData, as: UTF8.self),
                           timedOut: timedOut, duration: Date().timeIntervalSince(start))
    }
}

enum AppPaths {
    static var support: URL {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("QuotaPrewarm")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    static var stateFile: URL { support.appendingPathComponent("state.json") }
    static var logFile: URL { support.appendingPathComponent("events.jsonl") }
}

/// 事件日志：JSON Lines，一行一个事件，用于排查和留证据。不写任何凭据。
enum EventLog {
    private static let queue = DispatchQueue(label: "eventlog")
    static func write(_ kind: String, _ fields: [String: Any]) {
        var obj = fields
        obj["kind"] = kind
        obj["time"] = ISO8601DateFormatter.local.string(from: Date())
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else { return }
        queue.async {
            let url = AppPaths.logFile
            if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
            if let h = try? FileHandle(forWritingTo: url) {
                h.seekToEndOfFile(); h.write(data); h.write("\n".data(using: .utf8)!); try? h.close()
            }
        }
        if CommandLine.arguments.contains("--verbose") {
            FileHandle.standardError.write(data); FileHandle.standardError.write("\n".data(using: .utf8)!)
        }
    }
    static func flush() { queue.sync {} }
}

extension ISO8601DateFormatter {
    static let local: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        f.timeZone = .current
        return f
    }()
    static let fractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    static func parseAny(_ s: String) -> Date? {
        if let d = fractional.date(from: s) { return d }
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]
        if let d = f.date(from: s) { return d }
        // 有的接口给 6 位小数，ISO8601DateFormatter 不认，截成 3 位再试
        if let r = s.range(of: #"\.\d+"#, options: .regularExpression) {
            let frac = String(s[r].prefix(4))
            return fractional.date(from: s.replacingCharacters(in: r, with: frac))
        }
        return nil
    }
}
