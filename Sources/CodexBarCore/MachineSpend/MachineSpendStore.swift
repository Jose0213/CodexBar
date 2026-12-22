#if canImport(Darwin)
import Foundation
import SQLite3

/// Keeps one row per model reply and remembers which computers hold it, so copied logs are never counted twice.
/// It stays on this Mac and outlives the source logs, which Claude Code deletes after a while.
actor MachineSpendStore {
    struct Status: Equatable, Sendable {
        var cursorUnixMs: Int64 = 0
        var updatedAt: Date?
        var skippedFiles = 0
    }

    /// Closes the database when the store goes away.
    private final class Connection {
        let pointer: OpaquePointer

        init(_ pointer: OpaquePointer) {
            self.pointer = pointer
        }

        deinit { sqlite3_close_v2(self.pointer) }
    }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private static let maximumMachines = 62
    private let url: URL
    private var connection: Connection?

    static var defaultURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        return base.appendingPathComponent("CodexBar/machine-spend.sqlite")
    }

    init(url: URL = MachineSpendStore.defaultURL) {
        self.url = url
    }

    func status(of machine: String) throws -> Status {
        let row = try self.statement("SELECT cursor, updated, skipped FROM machines WHERE name = ?")
        defer { sqlite3_finalize(row) }
        self.bind(machine, to: 1, in: row)
        guard sqlite3_step(row) == SQLITE_ROW else { return Status() }
        return Status(
            cursorUnixMs: sqlite3_column_int64(row, 0),
            updatedAt: Date(timeIntervalSince1970: Double(sqlite3_column_int64(row, 1)) / 1000),
            skippedFiles: Int(sqlite3_column_int64(row, 2)))
    }

    /// Adds a computer's reply and moves its starting point forward, or changes nothing at all.
    func apply(_ batch: MachineUsageBatch, from machine: String, now: Date = Date()) throws {
        try self.transaction {
            let bit = try self.bit(for: machine)
            let insert = try self.statement("""
            INSERT INTO requests (id, tool, ts, model, input, read, write5m, write1h, output, machines)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET ts = min(ts, excluded.ts), input = max(input, excluded.input),
              read = max(read, excluded.read), write5m = max(write5m, excluded.write5m),
              write1h = max(write1h, excluded.write1h), output = max(output, excluded.output),
              machines = machines | excluded.machines
            """)
            defer { sqlite3_finalize(insert) }
            for request in batch.requests {
                _ = request.id.withUnsafeBytes {
                    sqlite3_bind_blob(insert, 1, $0.baseAddress, Int32($0.count), Self.transient)
                }
                self.bind(request.tool.rawValue, to: 2, in: insert)
                sqlite3_bind_int64(insert, 3, request.timestampUnixMs)
                self.bind(request.model, to: 4, in: insert)
                let counts = [
                    request.input, request.cacheRead, request.cacheWrite5m, request.cacheWrite1h, request.output,
                ]
                for (index, count) in counts.enumerated() {
                    sqlite3_bind_int64(insert, Int32(5 + index), Int64(count))
                }
                sqlite3_bind_int64(insert, 10, bit)
                guard sqlite3_step(insert) == SQLITE_DONE else { throw MachineSpendError.storage }
                sqlite3_reset(insert)
            }
            let update = try self.statement("UPDATE machines SET cursor = ?, updated = ?, skipped = ? WHERE name = ?")
            defer { sqlite3_finalize(update) }
            sqlite3_bind_int64(update, 1, batch.startedUnixMs)
            sqlite3_bind_int64(update, 2, Int64(now.timeIntervalSince1970 * 1000))
            sqlite3_bind_int64(update, 3, Int64(batch.skippedFiles))
            self.bind(machine, to: 4, in: update)
            guard sqlite3_step(update) == SQLITE_DONE else { throw MachineSpendError.storage }
        }
    }

    /// Forgets a computer and the usage only it reported.
    func remove(_ machine: String) throws {
        try self.transaction {
            guard let bit = try self.bits()[machine] else { return }
            try self.execute("UPDATE requests SET machines = machines & ~\(bit) WHERE machines & \(bit)")
            try self.execute("DELETE FROM requests WHERE machines = 0")
            let delete = try self.statement("DELETE FROM machines WHERE name = ?")
            defer { sqlite3_finalize(delete) }
            self.bind(machine, to: 1, in: delete)
            guard sqlite3_step(delete) == SQLITE_DONE else { throw MachineSpendError.storage }
        }
    }

    /// Every reply held by any of `machines`, once, with the ones that hold it.
    func requests(
        on machines: [String], since: Date?) throws -> [(request: MachineUsageRequest, holders: [String])]
    {
        var requests: [(request: MachineUsageRequest, holders: [String])] = []
        let bits = try self.bits()
        let selected = machines.compactMap { name in bits[name].map { (name: name, bit: $0) } }
        let mask = selected.reduce(0) { $0 | $1.bit }
        let row = try self.statement("""
        SELECT id, tool, ts, model, input, read, write5m, write1h, output, machines & ?1
        FROM requests WHERE machines & ?1 AND ts >= ?2
        """)
        defer { sqlite3_finalize(row) }
        sqlite3_bind_int64(row, 1, mask)
        sqlite3_bind_int64(row, 2, Int64((since?.timeIntervalSince1970 ?? 0) * 1000))
        var holders: [Int64: [String]] = [:]
        var result = sqlite3_step(row)
        while result == SQLITE_ROW {
            let held = sqlite3_column_int64(row, 9)
            let names = holders[held] ?? selected.filter { $0.bit & held != 0 }.map(\.name)
            holders[held] = names
            if let tool = MachineUsageTool(rawValue: String(cString: sqlite3_column_text(row, 1))),
               let id = sqlite3_column_blob(row, 0)
            {
                requests.append((MachineUsageRequest(
                    tool: tool,
                    id: Data(bytes: id, count: Int(sqlite3_column_bytes(row, 0))),
                    timestampUnixMs: sqlite3_column_int64(row, 2),
                    model: String(cString: sqlite3_column_text(row, 3)),
                    input: Int(sqlite3_column_int64(row, 4)),
                    cacheRead: Int(sqlite3_column_int64(row, 5)),
                    cacheWrite5m: Int(sqlite3_column_int64(row, 6)),
                    cacheWrite1h: Int(sqlite3_column_int64(row, 7)),
                    output: Int(sqlite3_column_int64(row, 8))), names))
            }
            result = sqlite3_step(row)
        }
        guard result == SQLITE_DONE else { throw MachineSpendError.storage }
        return requests
    }

    // MARK: - SQLite

    private func bits() throws -> [String: Int64] {
        let row = try self.statement("SELECT name, bit FROM machines")
        defer { sqlite3_finalize(row) }
        var bits: [String: Int64] = [:]
        while sqlite3_step(row) == SQLITE_ROW {
            bits[String(cString: sqlite3_column_text(row, 0))] = sqlite3_column_int64(row, 1)
        }
        return bits
    }

    private func bit(for machine: String) throws -> Int64 {
        let bits = try self.bits()
        if let bit = bits[machine] { return bit }
        guard let bit = (0..<Self.maximumMachines).lazy.map({ Int64(1) << $0 })
            .first(where: { !bits.values.contains($0) })
        else { throw MachineSpendError.storage }
        let insert = try self.statement(
            "INSERT INTO machines (name, bit, cursor, updated, skipped) VALUES (?, ?, 0, 0, 0)")
        defer { sqlite3_finalize(insert) }
        self.bind(machine, to: 1, in: insert)
        sqlite3_bind_int64(insert, 2, bit)
        guard sqlite3_step(insert) == SQLITE_DONE else { throw MachineSpendError.storage }
        return bit
    }

    private func database() throws -> OpaquePointer {
        if let connection { return connection.pointer }
        try? FileManager.default.createDirectory(
            at: self.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var opened: OpaquePointer?
        guard sqlite3_open(self.url.path, &opened) == SQLITE_OK, let opened else {
            sqlite3_close_v2(opened)
            throw MachineSpendError.storage
        }
        self.connection = Connection(opened)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: self.url.path)
        sqlite3_busy_timeout(opened, 10000)
        do {
            try self.execute("""
            PRAGMA journal_mode = WAL;
            CREATE TABLE IF NOT EXISTS machines (
              name TEXT PRIMARY KEY, bit INTEGER NOT NULL UNIQUE, cursor INTEGER NOT NULL,
              updated INTEGER NOT NULL, skipped INTEGER NOT NULL);
            CREATE TABLE IF NOT EXISTS requests (
              id BLOB PRIMARY KEY, tool TEXT NOT NULL, ts INTEGER NOT NULL, model TEXT NOT NULL,
              input INTEGER NOT NULL, read INTEGER NOT NULL, write5m INTEGER NOT NULL, write1h INTEGER NOT NULL,
              output INTEGER NOT NULL, machines INTEGER NOT NULL) WITHOUT ROWID;
            """)
        } catch {
            self.connection = nil
            throw error
        }
        return opened
    }

    private func execute(_ sql: String) throws {
        guard try sqlite3_exec(self.database(), sql, nil, nil, nil) == SQLITE_OK
        else { throw MachineSpendError.storage }
    }

    private func transaction(_ body: () throws -> Void) throws {
        try self.execute("BEGIN IMMEDIATE")
        do {
            try body()
            try self.execute("COMMIT")
        } catch {
            try? self.execute("ROLLBACK")
            throw error
        }
    }

    private func statement(_ sql: String) throws -> OpaquePointer? {
        var statement: OpaquePointer?
        guard try sqlite3_prepare_v2(self.database(), sql, -1, &statement, nil) == SQLITE_OK
        else { throw MachineSpendError.storage }
        return statement
    }

    private func bind(_ text: String, to index: Int32, in statement: OpaquePointer?) {
        sqlite3_bind_text(statement, index, text, -1, Self.transient)
    }
}
#endif
