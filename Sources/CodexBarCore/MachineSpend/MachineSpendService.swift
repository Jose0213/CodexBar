#if canImport(Darwin)
import Foundation

public struct MachineSpendReport: Equatable, Sendable {
    public enum Source: Hashable, Sendable {
        case thisMac
        case host(String)
        /// Logs copied between computers: the original can't be told from the copy, so they get their own line.
        case several
    }

    public struct Totals: Equatable, Sendable {
        public var costUSD: [MachineUsageTool: Double] = [:]
        public var tokens = 0
        public var requests = 0
        /// Requests from models with no known price. They count as $0.
        public var unpricedRequests = 0

        public var totalCostUSD: Double {
            self.costUSD.values.reduce(0, +)
        }

        mutating func add(_ other: Self) {
            self.costUSD.merge(other.costUSD, uniquingKeysWith: +)
            self.tokens += other.tokens
            self.requests += other.requests
            self.unpricedRequests += other.unpricedRequests
        }
    }

    public struct Day: Equatable, Sendable, Identifiable {
        public let day: Date
        public let source: Source
        public let costUSD: Double
        public var id: String {
            "\(self.day.timeIntervalSince1970)|\(self.source)"
        }
    }

    public struct Machine: Equatable, Sendable, Identifiable {
        public let source: Source
        public let totals: Totals
        public let updatedAt: Date?
        public let hasSkippedFiles: Bool
        public var id: Source {
            self.source
        }
    }

    /// This Mac first, then the hosts in the order they were given, then `several` when there is any.
    public let machines: [Machine]
    public let total: Totals
    public let days: [Day]
}

/// Combines Claude and Codex usage from this Mac and other computers reachable over SSH.
public struct MachineSpendService: Sendable {
    /// Re-reads slightly further back than the last run, for files still being written at the time.
    static let overlapMs: Int64 = 10 * 60 * 1000
    /// Can't clash with a host: a slash isn't allowed in one.
    private static let localName = "/this-mac"

    private let store: MachineSpendStore
    private let local: @Sendable (Int64) async throws -> MachineUsageBatch
    private let remote: MachineUsageRemoteReader
    private let updatePrices: @Sendable () async -> Void
    private let resolvers: @Sendable () -> (CostUsagePricing.ClaudeResolver, CostUsagePricing.CodexResolver)

    public init() {
        self.init(
            store: MachineSpendStore(),
            local: { since in
                var batch = try await CostUsageScanExecutor.run { check in
                    try MachineUsageLocalReader(checkCancellation: check).read(sinceUnixMs: since)
                }
                if batch.skippedFiles > 0,
                   let retry = try? await MachineUsageRemoteReader.readThisMac(sinceUnixMs: since)
                {
                    batch.requests += retry.requests
                    batch.skippedFiles = retry.skippedFiles
                }
                return batch
            },
            remote: MachineUsageRemoteReader(),
            updatePrices: { await ModelsDevPricingPipeline.refreshIfNeeded() })
    }

    init(
        store: MachineSpendStore,
        local: @escaping @Sendable (Int64) async throws -> MachineUsageBatch,
        remote: MachineUsageRemoteReader,
        updatePrices: @escaping @Sendable () async -> Void = {},
        catalog: ModelsDevCatalog? = nil)
    {
        self.updatePrices = updatePrices
        self.store = store
        self.local = local
        self.remote = remote
        self.resolvers = {
            let catalog = catalog ?? CostUsagePricing.modelsDevCatalog() ?? ModelsDevCatalog(providers: [:])
            return (.init(catalog: catalog), .init(catalog: catalog))
        }
    }

    /// Splits a typed list and drops blanks and repeats. Entries SSH shouldn't be given come back separately.
    public static func hosts(from text: String) -> (valid: [String], invalid: [String]) {
        var seen = Set<String>()
        let entries = text.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init)
            .filter { seen.insert($0).inserted }
        let valid = entries.filter { (try? RemoteCodexCostFetcher.validateHost($0)) != nil }
        return (valid, entries.filter { !valid.contains($0) })
    }

    /// Reads whatever is new on every computer. One being offline never affects the others or its saved history.
    public func refresh(hosts: [String]) async -> [MachineSpendReport.Source: MachineSpendError] {
        async let prices: Void = self.updatePrices()
        let errors = await withTaskGroup(of: (MachineSpendReport.Source, MachineSpendError?).self) { group in
            for source in [.thisMac] + hosts.map(MachineSpendReport.Source.host) {
                group.addTask { await (source, self.refresh(source)) }
            }
            var errors: [MachineSpendReport.Source: MachineSpendError] = [:]
            for await (source, error) in group {
                errors[source] = error
            }
            return errors
        }
        await prices
        return errors
    }

    private func refresh(_ source: MachineSpendReport.Source) async -> MachineSpendError? {
        let name = Self.name(of: source)
        do {
            let cursor = try await self.store.status(of: name).cursorUnixMs
            let since = max(0, cursor - Self.overlapMs)
            let batch = if case let .host(host) = source {
                try await self.remote.read(host: host, sinceUnixMs: since)
            } else {
                try await self.local(since)
            }
            try Task.checkCancellation()
            try await self.store.apply(batch, from: name)
            return nil
        } catch is CancellationError {
            return nil
        } catch {
            return error as? MachineSpendError ?? .unreadableReply
        }
    }

    public func forget(host: String) async throws {
        try await self.store.remove(host)
    }

    /// Adds up saved usage. `since` nil means all of it.
    public func report(hosts: [String], since: Date?, calendar: Calendar) async throws -> MachineSpendReport {
        let sources = [.thisMac] + hosts.map(MachineSpendReport.Source.host)
        let (claude, codex) = self.resolvers()
        let customPricing = CostUsagePricing.customPricingOverlay()
        var totals: [MachineSpendReport.Source: MachineSpendReport.Totals] = [:]
        var days: [DayKey: Double] = [:]
        // Every time zone's midnight falls on a quarter hour, so this avoids calendar math per request.
        var dayOfQuarterHour: [Int64: Date] = [:]
        let byName = Dictionary(uniqueKeysWithValues: Set(sources).map { (Self.name(of: $0), $0) })

        for (request, holders) in try await self.store.requests(on: sources.map(Self.name), since: since) {
            let source = holders.count == 1 ? byName[holders[0]] ?? .several : .several
            let cost = Self.cost(of: request, claude: claude, codex: codex, customPricing: customPricing)
            var one = MachineSpendReport.Totals()
            one.costUSD = [request.tool: cost ?? 0]
            one.tokens = request.totalTokens
            one.requests = 1
            one.unpricedRequests = cost == nil ? 1 : 0
            totals[source, default: .init()].add(one)
            let quarter = request.timestampUnixMs / 900_000
            let day = dayOfQuarterHour[quarter]
                ?? calendar.startOfDay(for: Date(timeIntervalSince1970: Double(quarter) * 900))
            dayOfQuarterHour[quarter] = day
            days[DayKey(day: day, source: source), default: 0] += cost ?? 0
        }

        var machines: [MachineSpendReport.Machine] = []
        for source in sources {
            let status = try await self.store.status(of: Self.name(of: source))
            machines.append(.init(
                source: source,
                totals: totals[source] ?? .init(),
                updatedAt: status.updatedAt,
                hasSkippedFiles: status.skippedFiles > 0))
        }
        if let shared = totals[.several] {
            machines.append(.init(source: .several, totals: shared, updatedAt: nil, hasSkippedFiles: false))
        }
        var total = MachineSpendReport.Totals()
        machines.forEach { total.add($0.totals) }
        let order = Dictionary(uniqueKeysWithValues: machines.enumerated().map { ($1.source, $0) })
        return MachineSpendReport(
            machines: machines,
            total: total,
            days: days.map { .init(day: $0.key.day, source: $0.key.source, costUSD: $0.value) }
                .sorted { ($0.day, order[$0.source] ?? 0) < ($1.day, order[$1.source] ?? 0) })
    }

    private struct DayKey: Hashable {
        let day: Date
        let source: MachineSpendReport.Source
    }

    private static func name(of source: MachineSpendReport.Source) -> String {
        if case let .host(host) = source {
            host
        } else { self.localName }
    }

    private static func cost(
        of request: MachineUsageRequest,
        claude: CostUsagePricing.ClaudeResolver,
        codex: CostUsagePricing.CodexResolver,
        customPricing: CostUsageCustomPricing) -> Double?
    {
        let date = Date(timeIntervalSince1970: Double(request.timestampUnixMs) / 1000)
        switch request.tool {
        case .claude:
            return claude.costUSD(
                model: request.model,
                inputTokens: request.input,
                cacheReadInputTokens: request.cacheRead,
                cacheCreationInputTokens: request.cacheWrite5m + request.cacheWrite1h,
                cacheCreationInputTokens1h: request.cacheWrite1h,
                outputTokens: request.output,
                pricingDate: date)
        case .codex:
            return CostUsagePricing.codexCostUSD(
                model: request.model,
                inputTokens: request.input + request.cacheRead,
                cachedInputTokens: request.cacheRead,
                outputTokens: request.output,
                pricingDate: date,
                customPricing: customPricing,
                pricingResolver: codex)
        }
    }
}
#endif
