import CodexBarCore
import Foundation
import Observation

/// Shared so a long first read of another computer carries on after Settings closes.
@MainActor
@Observable
final class MachineSpendModel {
    struct Query: Equatable {
        var hosts: [String]
        var period: CostReportingPeriod
        var calendar: Calendar
    }

    static let shared = MachineSpendModel()
    static let refreshInterval: TimeInterval = 10 * 60

    private(set) var report: MachineSpendReport?
    private(set) var errors: [MachineSpendReport.Source: MachineSpendError] = [:]
    private(set) var storageError: MachineSpendError?
    private(set) var isRefreshing = false

    @ObservationIgnored private let service: MachineSpendService
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var query: Query?
    @ObservationIgnored private var lastRefresh: (hosts: [String], at: Date)?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var reportTask: Task<Void, Never>?

    init(service: MachineSpendService = MachineSpendService(), now: @escaping () -> Date = { Date() }) {
        self.service = service
        self.now = now
    }

    /// Shows saved usage at once, then reads whatever is new if that hasn't happened lately.
    func show(_ query: Query) {
        if self.query != query {
            if self.query?.hosts != query.hosts { self.report = nil }
            self.query = query
            self.loadReport()
        }
        self.refreshIfStale()
    }

    func refreshIfStale() {
        guard let query else { return }
        if let lastRefresh, lastRefresh.hosts == query.hosts,
           self.now().timeIntervalSince(lastRefresh.at) < Self.refreshInterval { return }
        self.refresh()
    }

    func refresh() {
        guard let hosts = self.query?.hosts, !hosts.isEmpty, !self.isRefreshing else { return }
        self.isRefreshing = true
        self.refreshTask = Task {
            let errors = await self.service.refresh(hosts: hosts)
            self.isRefreshing = false
            self.lastRefresh = (hosts, self.now())
            self.errors = errors
            self.loadReport()
            // A computer added while this ran still needs its first read.
            self.refreshIfStale()
        }
    }

    func forget(host: String) {
        Task {
            // An unfinished read would bring the computer straight back.
            await self.refreshTask?.value
            guard self.query?.hosts.contains(host) != true else { return }
            try? await self.service.forget(host: host)
            self.errors[.host(host)] = nil
            self.loadReport()
        }
    }

    private func loadReport() {
        self.reportTask?.cancel()
        guard let query, !query.hosts.isEmpty else { self.report = nil; return }
        let since: Date? = query.period == .allTime
            ? nil : query.period.bounds(now: self.now(), calendar: query.calendar).lowerBound
        self.reportTask = Task {
            do {
                let report = try await self.service.report(
                    hosts: query.hosts,
                    since: since.map(query.calendar.startOfDay),
                    calendar: query.calendar)
                guard !Task.isCancelled else { return }
                self.report = report
                self.storageError = nil
            } catch {
                guard !Task.isCancelled else { return }
                self.storageError = .storage
            }
        }
    }
}
