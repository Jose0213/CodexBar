import Foundation
import Testing
@testable import CodexBarCore

struct MachineSpendTests {
    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        return calendar
    }()

    private static func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("machine-spend-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func request(_ key: String, at time: String = "2026-03-02T12:00:00Z", output: Int = 1000)
        -> MachineUsageRequest
    {
        MachineUsageRequest(
            tool: .claude,
            id: MachineUsageRequest.id(key),
            timestampUnixMs: Int64(ISO8601DateFormatter().date(from: time)!.timeIntervalSince1970 * 1000),
            model: "claude-sonnet-4-5",
            input: 100,
            cacheRead: 0,
            cacheWrite5m: 0,
            cacheWrite1h: 0,
            output: output)
    }

    private static func reply(_ requests: [MachineUsageRequest], now: Int64 = 5_000_000) -> String {
        let rows = requests.map {
            let id = $0.id.map { String(format: "%02x", $0) }.joined()
            return "[\"\($0.tool.rawValue)\",\"\(id)\",\($0.timestampUnixMs),\"\($0.model)\",\($0.input),"
                + "\($0.cacheRead),\($0.cacheWrite5m),\($0.cacheWrite1h),\($0.output)]"
        }
        return (["{\"v\":1,\"now\":\(now)}"] + rows + ["{\"end\":\(rows.count),\"skipped\":0}"])
            .joined(separator: "\n") + "\n"
    }

    private static func service(
        directory: URL,
        local: [MachineUsageRequest],
        remote: @escaping MachineUsageRemoteReader.Runner) -> MachineSpendService
    {
        MachineSpendService(
            store: MachineSpendStore(url: directory.appendingPathComponent("spend.sqlite")),
            local: { _ in MachineUsageBatch(startedUnixMs: 5_000_000, requests: local) },
            remote: MachineUsageRemoteReader(runner: remote),
            catalog: ModelsDevCatalog(providers: [:]))
    }

    @Test
    func `copied logs count once and get their own line`() async throws {
        let directory = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let service = Self.service(directory: directory, local: [Self.request("mine"), Self.request("copied")]) { _ in
            Self.reply([Self.request("theirs"), Self.request("copied")])
        }
        for _ in 0..<2 {
            #expect(await service.refresh(hosts: ["build-box"]).isEmpty)
        } // Repeats add nothing.

        let report = try await service.report(hosts: ["build-box"], since: nil, calendar: Self.calendar)
        #expect(report.machines.map(\.source) == [.thisMac, .host("build-box"), .several])
        #expect(report.machines.map(\.totals.requests) == [1, 1, 1])
        #expect(report.total.requests == 3)
        #expect(report.total.tokens == 3300)
        // $3 per million input tokens and $15 per million output tokens.
        #expect(abs(report.total.totalCostUSD - 3 * (100 * 3e-6 + 1000 * 15e-6)) < 1e-9)
        #expect(abs(report.days.reduce(0) { $0 + $1.costUSD } - report.total.totalCostUSD) < 1e-9)
    }

    @Test
    func `an offline computer keeps its saved usage and starting point`() async throws {
        let directory = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let online = Self.service(directory: directory, local: []) { _ in
            Self.reply([Self.request("theirs")], now: 2_000_000_000)
        }
        _ = await online.refresh(hosts: ["build-box"])
        let offline = Self.service(directory: directory, local: []) { arguments in
            #expect(arguments.last == "node - \(2_000_000_000 - MachineSpendService.overlapMs)")
            throw MachineSpendError.unreachable
        }
        #expect(await offline.refresh(hosts: ["build-box"]) == [.host("build-box"): .unreachable])
        let report = try await offline.report(hosts: ["build-box"], since: nil, calendar: Self.calendar)
        #expect(report.total.requests == 1)
        #expect(report.machines[1].updatedAt != nil)
    }

    @Test
    func `removing a computer forgets only what it alone reported`() async throws {
        let directory = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let service = Self.service(directory: directory, local: [Self.request("copied")]) { _ in
            Self.reply([Self.request("theirs"), Self.request("copied")])
        }
        _ = await service.refresh(hosts: ["build-box"])
        try await service.forget(host: "build-box")
        let report = try await service.report(hosts: ["build-box"], since: nil, calendar: Self.calendar)
        #expect(report.machines.map(\.totals.requests) == [1, 0])
        #expect(report.machines[1].updatedAt == nil)
    }

    @Test
    func `days follow the chosen time zone across a clock change`() async throws {
        let directory = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        // Clocks moved forward on 2026-03-08 in New York, so midnight went from 05:00 to 04:00 UTC.
        let service = Self.service(directory: directory, local: [
            Self.request("a", at: "2026-03-08T04:59:00Z"), Self.request("b", at: "2026-03-08T05:00:00Z"),
            Self.request("c", at: "2026-03-09T03:59:00Z"), Self.request("d", at: "2026-03-09T04:00:00Z"),
        ]) { _ in Self.reply([]) }
        _ = await service.refresh(hosts: [])
        let report = try await service.report(hosts: [], since: nil, calendar: Self.calendar)
        #expect(report.days.map { Self.calendar.component(.day, from: $0.day) } == [7, 8, 9])
        let since = Self.calendar.date(from: DateComponents(year: 2026, month: 3, day: 8))
        let recent = try await service.report(hosts: [], since: since, calendar: Self.calendar)
        #expect(recent.total.requests == 3)
    }

    @Test
    func `an incomplete or malformed reply is rejected whole`() throws {
        let good = Self.reply([Self.request("a"), Self.request("b")])
        #expect(try MachineUsageBatch.decode("Welcome to build-box\r\n" + good).requests.count == 2)
        let lines = good.split(separator: "\n").map(String.init)
        for bad in [
            "", lines[0], lines.dropLast().joined(separator: "\n"),
            (lines.prefix(2) + lines.suffix(1)).joined(separator: "\n"),
            good.replacingOccurrences(of: "\"v\":1", with: "\"v\":2"),
            good.replacingOccurrences(of: ",1000]", with: ",-1]"),
            good.replacingOccurrences(of: "[\"claude\",\"", with: "[\"claude\",\"zz"),
            good + "extra\n",
        ] {
            #expect(throws: MachineSpendError.unreadableReply) { try MachineUsageBatch.decode(bad) }
        }
    }

    @Test
    func `hosts are parsed and unsafe ones never reach SSH`() async throws {
        let hosts = MachineSpendService.hosts(from: "build-box, me@10.0.0.2 build-box,-oProxyCommand=x,a;b")
        #expect(hosts.valid == ["build-box", "me@10.0.0.2"])
        #expect(hosts.invalid == ["-oProxyCommand=x", "a;b"])
        let reader = MachineUsageRemoteReader { _ in Issue.record("SSH must not run"); return "" }
        await #expect(throws: MachineSpendError.invalidHost) { try await reader.read(host: "-x", sinceUnixMs: 0) }
    }

    @Test
    func `node is looked for in a login shell when it is not on the plain path`() async throws {
        let reader = MachineUsageRemoteReader { arguments in
            guard arguments.last == "sh -lc 'node - 7'" else { throw MachineSpendError.nodeMissing }
            return Self.reply([Self.request("a")])
        }
        #expect(try await reader.read(host: "build-box", sinceUnixMs: 7).requests.count == 1)
    }

    @Test
    func `SSH failures become plain messages`() {
        let cases: [(Int32, String, MachineSpendError)] = [
            (255, "ssh: connect to host build-box port 22: Operation timed out", .unreachable),
            (255, "me@build-box: Permission denied (publickey).", .notAuthorized),
            (255, "Host key verification failed.", .notAuthorized),
            (127, "zsh:1: command not found: node", .nodeMissing),
            (1, "'node' is not recognized as an internal or external command", .nodeMissing),
            (1, "SyntaxError", .unreadableReply),
        ]
        for (code, stderr, expected) in cases {
            #expect(MachineUsageRemoteReader.failure(exitCode: code, stderr: stderr) == expected)
        }
    }

    // MARK: - Both readers

    private static func writeLogs(home: URL) throws {
        func write(_ path: String, _ lines: [String]) throws {
            let url = home.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(lines.joined(separator: "\n").utf8).write(to: url)
        }
        func claude(_ id: String, _ output: Int, model: String = "claude-sonnet-4-5", cache: String = "") -> String {
            #"{"type":"assistant","timestamp":"2026-03-02T12:00:00.250Z","requestId":"r1","uuid":"u-\#(id)","#
                + #""message":{"id":"\#(id)","model":"\#(model)","usage":{"input_tokens":10,"#
                + #""cache_read_input_tokens":20,"cache_creation_input_tokens":30,\#(cache)"#
                + #""output_tokens":\#(output)}}}"#
        }
        try write(".claude/projects/secret-project/a.jsonl", [
            claude("m1", 1), claude("m1", 50), "not json \"usage\"", claude("m2", 5, model: "<synthetic>"),
            claude("m3", 7, cache: #""cache_creation":{"ephemeral_1h_input_tokens":12},"#),
            claude(
                "m4",
                7,
                cache: #""cache_creation":{"ephemeral_1h_input_tokens":12,"ephemeral_5m_input_tokens":18},"#),
            #"{"type":"user","message":{"content":"private prompt \"usage\""}}"#,
        ])
        try write(".claude/projects/secret-project/copy/b.jsonl", [claude("m1", 50)])
        func codex(_ last: Int, _ total: Int) -> String {
            #"{"type":"event_msg","timestamp":"2026-03-02T13:00:00Z","payload":{"type":"token_count","info":"#
                + #"{"last_token_usage":{"input_tokens":\#(last),"cached_input_tokens":4,"output_tokens":3},"#
                + #""total_token_usage":{"total_tokens":\#(total)}}}}"#
        }
        try write(".codex/sessions/2026/03/02/rollout-x.jsonl", [
            #"{"type":"session_meta","payload":{"id":"s1"}}"#, codex(10, 13),
            #"{"type":"turn_context","payload":{"model":"gpt-5.3-codex"}}"#, codex(10, 13), codex(20, 36),
        ])
    }

    private static func sorted(_ batch: MachineUsageBatch) -> [MachineUsageRequest] {
        batch.requests.sorted { $0.id.lexicographicallyPrecedes($1.id) }
    }

    @Test
    func `this Mac's logs are read once per reply`() throws {
        let home = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        try Self.writeLogs(home: home)
        let reader = MachineUsageLocalReader(
            claudeRoots: [home.appendingPathComponent(".claude/projects")],
            codexHome: home.appendingPathComponent(".codex"))
        let requests = try reader.read(sinceUnixMs: 0).requests
        #expect(requests.count == 5)
        #expect(requests.first { $0.id == MachineUsageRequest.id("claude:m1:r1") }?.output == 50)
        let split = requests.first { $0.id == MachineUsageRequest.id("claude:m3:r1") }
        #expect(split?.cacheWrite5m == 18 && split?.cacheWrite1h == 12)
        let codex = requests.filter { $0.tool == .codex }
        #expect(codex.count == 2 && codex.allSatisfy { $0.model == "gpt-5.3-codex" && $0.cacheRead == 4 })
        #expect(try reader.read(sinceUnixMs: .max).requests.isEmpty)
    }

    @Test(.enabled(if: Self.node != nil, "Needs Node.js"))
    func `the helper sent to other computers matches this Mac's reader and leaks nothing`() throws {
        let home = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        try Self.writeLogs(home: home)
        let process = Process()
        process.executableURL = Self.node
        process.arguments = ["-", "0"]
        process.environment = ["HOME": home.path]
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        try input.fileHandleForWriting.write(contentsOf: Data(MachineUsageScript.source.utf8))
        try input.fileHandleForWriting.close()
        let text = try #require(String(bytes: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8))
        process.waitUntilExit()

        let local = try MachineUsageLocalReader(
            claudeRoots: [home.appendingPathComponent(".claude/projects")],
            codexHome: home.appendingPathComponent(".codex")).read(sinceUnixMs: 0)
        #expect(try Self.sorted(MachineUsageBatch.decode(text)) == Self.sorted(local))
        for secret in ["secret-project", "private prompt", home.lastPathComponent, "s1", "m1"] {
            #expect(!text.contains(secret))
        }
        #expect(MachineUsageScript.source.utf8.count < 16 * 1024) // Must fit a pipe's buffer.
    }

    private static let node: URL? = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":")
        .map { URL(fileURLWithPath: "\($0)/node") }
        .first { FileManager.default.isExecutableFile(atPath: $0.path) }
}
