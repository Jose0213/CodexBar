import Foundation

/// Runs `MachineUsageScript` on another computer with the user's own SSH configuration and keys.
struct MachineUsageRemoteReader: Sendable {
    typealias Runner = @Sendable ([String]) async throws -> String

    static let timeout: TimeInterval = 15 * 60
    static let maximumOutputBytes = 512 * 1024 * 1024
    private let runner: Runner

    init(runner: @escaping Runner = Self.ssh) {
        self.runner = runner
    }

    func read(host: String, sinceUnixMs: Int64) async throws -> MachineUsageBatch {
        do {
            return try await MachineUsageBatch.decode(self.runner(Self.arguments(host: host, since: sinceUnixMs)))
        } catch MachineSpendError.nodeMissing {
            // Homebrew and version managers often add Node only to login shells.
            return try await MachineUsageBatch.decode(
                self.runner(Self.arguments(host: host, since: sinceUnixMs, loginShell: true)))
        }
    }

    static func arguments(host: String, since: Int64, loginShell: Bool = false) throws -> [String] {
        guard (try? RemoteCodexCostFetcher.validateHost(host)) != nil else { throw MachineSpendError.invalidHost }
        // `node - <number>` reads the same way in sh, zsh, PowerShell and cmd.exe.
        let command = "node - \(max(0, since))"
        return [
            "-C", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-o", "StrictHostKeyChecking=yes",
            "-o", "ServerAliveInterval=30", "-o", "RemoteCommand=none", "-o", "RequestTTY=no",
            "-o", "ForwardAgent=no", "-o", "ClearAllForwardings=yes", "-T", "--", host,
            loginShell ? "sh -lc '\(command)'" : command,
        ]
    }

    static func failure(exitCode: Int32, stderr: String) -> MachineSpendError {
        let text = stderr.lowercased()
        if text.contains("permission denied") || text.contains("host key verification failed") {
            return .notAuthorized
        }
        if exitCode == 255 { return .unreachable }
        if exitCode == 127 || text.contains("not recognized") || text.contains("not found") { return .nodeMissing }
        return .unreadableReply
    }

    /// Runs the same script on this Mac, for compressed Codex logs macOS can't open by itself.
    static func readThisMac(sinceUnixMs: Int64) async throws -> MachineUsageBatch {
        // The shell's own PATH, because an app launched from Finder doesn't get the user's Node version.
        let node = try await CostUsageScanExecutor.run { _ in
            LoginShellPathCache.shared.currentOrCapture(shell: ProcessInfo.processInfo.environment["SHELL"])?
                .map { "\($0)/node" }
                .first { $0.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: $0) }
        }
        guard let node else { throw MachineSpendError.nodeMissing }
        return try await MachineUsageBatch.decode(self.run(
            node,
            ["-", "\(max(0, sinceUnixMs))"],
            extraEnvironment: ["CLAUDE_CONFIG_DIR", "CODEX_HOME"]))
    }

    @Sendable
    private static func ssh(_ arguments: [String]) async throws -> String {
        try await self.run("/usr/bin/ssh", arguments)
    }

    private static func run(
        _ binary: String,
        _ arguments: [String],
        extraEnvironment: Set<String> = []) async throws -> String
    {
        let input = Pipe()
        // The script is far smaller than a pipe's buffer, so this cannot block before SSH starts reading.
        try input.fileHandleForWriting.write(contentsOf: Data(MachineUsageScript.source.utf8))
        try input.fileHandleForWriting.close()
        let allowed = extraEnvironment.union([
            "PATH", "HOME", "USER", "LOGNAME", "LANG", "LC_ALL", "SSH_AUTH_SOCK",
        ])
        do {
            return try await SubprocessRunner.run(
                binary: binary,
                arguments: arguments,
                environment: ProcessInfo.processInfo.environment.filter { allowed.contains($0.key) },
                timeout: Self.timeout,
                maxOutputBytes: Self.maximumOutputBytes,
                standardInput: input,
                label: "read usage logs").stdout
        } catch let SubprocessRunnerError.nonZeroExit(code, stderr) {
            throw Self.failure(exitCode: code, stderr: stderr)
        } catch is SubprocessRunnerError {
            throw MachineSpendError.unreachable
        }
    }
}
