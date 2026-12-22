import Charts
import CodexBarCore
import SwiftUI

/// Settings → Usage & Spend: Claude and Codex cost across this Mac and other computers.
@MainActor
struct MachineSpendPanel: View {
    @Bindable var settings: SettingsStore
    let period: CostReportingPeriod
    var model = MachineSpendModel.shared
    @State private var newHost = ""
    @State private var newHostIsInvalid = false

    private static let colors: [Color] = [.blue, .orange, .green, .purple, .pink, .teal, .yellow, .indigo]

    private var hosts: [String] {
        MachineSpendService.hosts(from: self.settings.machineSpendHosts).valid
    }

    private var query: MachineSpendModel.Query {
        .init(hosts: self.hosts, period: self.period, calendar: self.settings.costUsageBucketCalendar)
    }

    var body: some View {
        SpendDashboardPanel {
            VStack(alignment: .leading, spacing: 14) {
                self.header
                if !self.hosts.isEmpty {
                    if let report = self.model.report {
                        if report.days.contains(where: { $0.costUSD > 0 }) { self.chart(report) }
                        self.table(report)
                        if report.total.unpricedRequests > 0 {
                            self.caption(L(
                                "%@ requests have no known price and count as $0.",
                                codexBarLocalizedInteger(report.total.unpricedRequests)))
                        }
                    } else if self.model.storageError == nil {
                        ProgressView(L("Loading…")).controlSize(.small).frame(maxWidth: .infinity)
                    }
                }
                if let error = self.model.storageError { self.warning(error) }
                self.addComputer
            }
        }
        .accessibilityIdentifier("spend-dashboard-all-computers")
        .onAppear { self.model.show(self.query) }
        .onChange(of: self.query) { _, query in self.model.show(query) }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(MachineSpendModel.refreshInterval))
                if !Task.isCancelled { self.model.refreshIfStale() }
            }
        }
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Text(L("All computers")).font(.headline)
                self.caption(
                    L("Claude and Codex usage from this Mac and your other computers. Copied logs count once."))
            }
            Spacer()
            if self.model.isRefreshing {
                ProgressView().controlSize(.small).accessibilityLabel(L("Refreshing"))
            } else if !self.hosts.isEmpty {
                Button(L("Refresh")) { self.model.refresh() }.controlSize(.small)
            }
        }
    }

    private func chart(_ report: MachineSpendReport) -> some View {
        let sources = report.machines.map(\.source)
        return Chart(report.days) { day in
            BarMark(
                x: .value(L("Day"), day.day, unit: .day, calendar: self.query.calendar),
                y: .value(L("Cost"), day.costUSD))
                .foregroundStyle(by: .value(L("All computers"), self.name(day.source)))
        }
        .chartForegroundStyleScale(domain: sources.map(self.name), range: sources.map(self.color))
        .chartLegend(.hidden)
        .chartYAxis {
            AxisMarks { value in
                AxisGridLine()
                AxisValueLabel {
                    if let cost = value.as(Double.self) {
                        Text(cost.formatted(.currency(code: "USD").precision(.fractionLength(0))
                                .locale(codexBarLocalizedLocale())))
                    }
                }
            }
        }
        .frame(height: 160)
    }

    private func table(_ report: MachineSpendReport) -> some View {
        Grid(alignment: .trailing, horizontalSpacing: 18, verticalSpacing: 10) {
            GridRow {
                Text("").gridColumnAlignment(.leading)
                Text(verbatim: "Claude")
                Text(verbatim: "Codex")
                Text(L("Tokens"))
                Text(L("Total"))
                Text("")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            ForEach(report.machines) { machine in
                GridRow(alignment: .top) {
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Circle().fill(self.color(machine.source)).frame(width: 8, height: 8).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(self.name(machine.source))
                            self.status(machine)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    self.amounts(machine.totals)
                    if case let .host(host) = machine.source {
                        Button(L("Remove"), systemImage: "minus.circle") { self.remove(host) }
                            .labelStyle(.iconOnly).buttonStyle(.borderless).help(L("Remove"))
                    } else {
                        Text("")
                    }
                }
            }
            Divider()
            GridRow {
                Text(L("Total"))
                self.amounts(report.total)
                Text("")
            }
            .fontWeight(.semibold)
        }
        .monospacedDigit()
    }

    @ViewBuilder
    private func amounts(_ totals: MachineSpendReport.Totals) -> some View {
        Text(self.currency(totals.costUSD[.claude] ?? 0))
        Text(self.currency(totals.costUSD[.codex] ?? 0))
        Text(UsageFormatter.tokenCountString(totals.tokens))
        Text(self.currency(totals.totalCostUSD))
    }

    @ViewBuilder
    private func status(_ machine: MachineSpendReport.Machine) -> some View {
        if let error = self.model.errors[machine.source] { self.warning(error) }
        if let updatedAt = machine.updatedAt {
            self.caption(L("Updated relative %@", updatedAt.relativeDescription()))
        } else if machine.source != .several, self.model.isRefreshing {
            self.caption(L("Loading…"))
        }
        if machine.hasSkippedFiles { self.caption(L("Some log files couldn't be read.")) }
    }

    private var addComputer: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                TextField(L("Add a computer"), text: self.$newHost, prompt: Text(verbatim: "user@host"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 260)
                    .accessibilityLabel(L("Add a computer"))
                    .onSubmit(self.add)
                    .onChange(of: self.newHost) { self.newHostIsInvalid = false }
                Button(L("Add"), action: self.add)
                    .disabled(self.newHost.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if self.newHostIsInvalid { self.warning(.invalidHost) }
            self.caption(L("Any Mac, Windows or Linux computer you can reach over SSH with a key. It needs Node.js."))
        }
    }

    private func add() {
        let entry = MachineSpendService.hosts(from: self.newHost)
        guard !entry.valid.isEmpty, entry.invalid.isEmpty else { self.newHostIsInvalid = true; return }
        self.save(self.hosts + entry.valid)
        self.newHost = ""
    }

    private func remove(_ host: String) {
        self.save(self.hosts.filter { $0 != host })
        self.model.show(self.query)
        self.model.forget(host: host)
    }

    private func save(_ hosts: [String]) {
        self.settings.machineSpendHosts = MachineSpendService.hosts(from: hosts.joined(separator: ",")).valid
            .joined(separator: ",")
    }

    private func name(_ source: MachineSpendReport.Source) -> String {
        switch source {
        case .thisMac: L("This Mac")
        case .several: L("On several computers")
        case let .host(host):
            self.settings.hidePersonalInfo
                ? L("Computer %d", (self.hosts.firstIndex(of: host) ?? 0) + 2) : host
        }
    }

    private func color(_ source: MachineSpendReport.Source) -> Color {
        switch source {
        case .thisMac: Self.colors[0]
        case .several: .gray
        case let .host(host): Self.colors[((self.hosts.firstIndex(of: host) ?? 0) + 1) % Self.colors.count]
        }
    }

    private func currency(_ value: Double) -> String { UsageFormatter.currencyString(value, currencyCode: "USD") }

    private func caption(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func warning(_ error: MachineSpendError) -> some View {
        Label(L(error.localizedDescription), systemImage: "exclamationmark.triangle.fill")
            .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
    }
}
