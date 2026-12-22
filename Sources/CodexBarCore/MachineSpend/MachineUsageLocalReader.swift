#if canImport(Darwin)
import Foundation

/// Reads this Mac's Claude and Codex logs without needing Node.js.
/// Keep its rules identical to `MachineUsageScript`; `MachineSpendTests` compares the two.
struct MachineUsageLocalReader: Sendable {
    var claudeRoots: [URL]
    var codexHome: URL
    var checkCancellation: @Sendable () throws -> Void = {}

    init(claudeRoots: [URL], codexHome: URL) {
        self.claudeRoots = claudeRoots
        self.codexHome = codexHome
    }

    init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        checkCancellation: @escaping @Sendable () throws -> Void)
    {
        self.checkCancellation = checkCancellation
        self.claudeRoots = ClaudeConfigPaths.costProjectsRoots(environment: environment)
        self.codexHome = CodexHomeScope.ambientHomeURL(env: environment)
    }

    func read(sinceUnixMs: Int64) throws -> MachineUsageBatch {
        var collector = Collector()
        let started = Int64(Date().timeIntervalSince1970 * 1000)
        try self.scan(self.claudeRoots, since: sinceUnixMs, collector: &collector) {
            $0.pathExtension == "jsonl"
        } read: { try Self.claude($0, &$1) }
        let codexRoots = ["sessions", "archived_sessions"].map { self.codexHome.appendingPathComponent($0) }
        try self.scan(codexRoots, since: sinceUnixMs, collector: &collector) {
            $0.lastPathComponent.hasPrefix("rollout-") && ["jsonl", "zst"].contains($0.pathExtension)
        } read: { try Self.codex($0, &$1) }
        return MachineUsageBatch(
            startedUnixMs: started, requests: Array(collector.requests.values), skippedFiles: collector.skipped)
    }

    private struct Collector {
        var requests: [Data: MachineUsageRequest] = [:]
        var skipped = 0

        mutating func add(_ request: MachineUsageRequest) {
            guard request.timestampUnixMs > 0, request.totalTokens > 0 else { return }
            if self.requests[request.id]?.absorb(request) == nil { self.requests[request.id] = request }
        }
    }

    private func scan(
        _ roots: [URL],
        since: Int64,
        collector: inout Collector,
        matches: (URL) -> Bool,
        read: (URL, inout Collector) throws -> Void) throws
    {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .contentModificationDateKey]
        var visited = Set<String>()
        for root in roots {
            guard let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: Array(keys))
            else { continue }
            for case let file as URL in files where matches(file) {
                try self.checkCancellation()
                guard let values = try? file.resourceValues(forKeys: keys), values.isRegularFile == true,
                      let modified = values.contentModificationDate,
                      Int64(modified.timeIntervalSince1970 * 1000) >= since,
                      visited.insert(file.resolvingSymlinksInPath().path).inserted
                else { continue }
                do {
                    try autoreleasepool { try read(file, &collector) }
                } catch { collector.skipped += 1 }
            }
        }
    }

    private static func claude(_ file: URL, _ collector: inout Collector) throws {
        try self.eachLine(file, containing: ["\"usage\""]) { line in
            guard line["type"] as? String == "assistant", let message = line["message"] as? [String: Any],
                  let usage = message["usage"] as? [String: Any],
                  let model = message["model"] as? String, !model.isEmpty, model != "<synthetic>",
                  let reply = self.text(message["id"]) ?? self.text(line["uuid"])
            else { return }
            let cache = usage["cache_creation"] as? [String: Any]
            let oneHour = self.count(cache?["ephemeral_1h_input_tokens"])
            let fiveMinutes = cache?["ephemeral_5m_input_tokens"].flatMap { $0 is NSNull ? nil : self.count($0) }
                ?? max(0, self.count(usage["cache_creation_input_tokens"]) - oneHour)
            collector.add(MachineUsageRequest(
                tool: .claude,
                id: MachineUsageRequest.id("claude:\(reply):\(self.text(line["requestId"]) ?? "")"),
                timestampUnixMs: self.milliseconds(line["timestamp"]),
                model: model,
                input: self.count(usage["input_tokens"]),
                cacheRead: self.count(usage["cache_read_input_tokens"]),
                cacheWrite5m: fiveMinutes,
                cacheWrite1h: oneHour,
                output: self.count(usage["output_tokens"])))
        }
    }

    private static func codex(_ file: URL, _ collector: inout Collector) throws {
        // macOS has no built-in Zstandard decoder, so compressed archives are reported as skipped.
        guard file.pathExtension != "zst" else { throw CocoaError(.fileReadUnsupportedScheme) }
        var session: String?
        var model: String?
        var lastTotal = -1
        var pending: [MachineUsageRequest] = []
        try self.eachLine(file, containing: ["\"token_count\"", "\"turn_context\"", "\"session_meta\""]) { line in
            let payload = line["payload"] as? [String: Any] ?? [:]
            switch line["type"] as? String {
            case "session_meta":
                session = self.text(payload["id"]) ?? session
                return
            case "turn_context":
                model = self.text(payload["model"]) ?? model
                // Usage logged before the first model name belongs to that model.
                if let model {
                    for var request in pending {
                        request.model = model; collector.add(request)
                    }
                    pending = []
                }
                return
            default: break
            }
            guard payload["type"] as? String == "token_count", let info = payload["info"] as? [String: Any],
                  let usage = info["last_token_usage"] as? [String: Any],
                  let totals = info["total_token_usage"] as? [String: Any], let session
            else { return }
            let total = self.count(totals["total_tokens"])
            guard total > 0, total != lastTotal else { return }
            lastTotal = total
            let cached = min(self.count(usage["cached_input_tokens"]), self.count(usage["input_tokens"]))
            let request = MachineUsageRequest(
                tool: .codex,
                id: MachineUsageRequest.id("codex:\(session):\(total)"),
                timestampUnixMs: self.milliseconds(line["timestamp"]),
                model: model ?? "unknown",
                input: self.count(usage["input_tokens"]) - cached,
                cacheRead: cached,
                cacheWrite5m: 0,
                cacheWrite1h: 0,
                output: self.count(usage["output_tokens"]))
            if model == nil { pending.append(request) } else { collector.add(request) }
        }
        pending.forEach { collector.add($0) }
    }

    private static func text(_ value: Any?) -> String? {
        (value as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    private static func count(_ value: Any?) -> Int {
        max(0, (value as? NSNumber)?.intValue ?? 0)
    }

    private static func milliseconds(_ value: Any?) -> Int64 {
        (value as? String).flatMap(CostUsageScanner.dateFromTimestamp)
            .map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) } ?? 0
    }

    /// Reads in chunks and decodes only lines that mention a marker, so large histories stay cheap.
    private static func eachLine(
        _ file: URL, containing markers: [String], _ body: ([String: Any]) -> Void) throws
    {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let markers = markers.map { Array($0.utf8) }
        func visit(_ line: UnsafeRawBufferPointer) {
            guard let base = line.baseAddress, !line.isEmpty,
                  markers.contains(where: { memmem(base, line.count, $0, $0.count) != nil }),
                  let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any]
            else { return }
            body(object)
        }
        var carry = Data()
        while let chunk = try autoreleasepool(invoking: { try handle.read(upToCount: 4 << 20) }), !chunk.isEmpty {
            autoreleasepool {
                carry.append(chunk)
                let consumed = carry.withUnsafeBytes { bytes -> Int in
                    var start = 0
                    while start < bytes.count,
                          let found = memchr(bytes.baseAddress! + start, 10, bytes.count - start)
                    {
                        let end = UnsafeRawPointer(found) - bytes.baseAddress!
                        visit(UnsafeRawBufferPointer(rebasing: bytes[start..<end]))
                        start = end + 1
                    }
                    return start
                }
                carry = Data(carry.dropFirst(consumed))
            }
        }
        carry.withUnsafeBytes { visit($0) }
    }
}
#endif
