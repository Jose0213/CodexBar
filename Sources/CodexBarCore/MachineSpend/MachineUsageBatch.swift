import Crypto
import Foundation

public enum MachineUsageTool: String, Codable, Sendable, CaseIterable {
    case claude, codex
}

/// One model reply. `input` excludes cached tokens for both tools, so the columns add up to the total.
struct MachineUsageRequest: Equatable, Sendable {
    static let idByteCount = 16

    var tool: MachineUsageTool
    /// A one-way hash of the provider's own reply identity: equal on every computer holding a copy.
    var id: Data
    var timestampUnixMs: Int64
    var model: String
    var input: Int
    var cacheRead: Int
    var cacheWrite5m: Int
    var cacheWrite1h: Int
    var output: Int

    var totalTokens: Int {
        self.input + self.cacheRead + self.cacheWrite5m + self.cacheWrite1h + self.output
    }

    static func id(_ key: String) -> Data { Data(SHA256.hash(data: Data(key.utf8)).prefix(self.idByteCount)) }

    /// Streaming rewrites one reply several times; the largest counts are the finished ones.
    mutating func absorb(_ other: Self) {
        self.timestampUnixMs = min(self.timestampUnixMs, other.timestampUnixMs)
        self.input = max(self.input, other.input)
        self.cacheRead = max(self.cacheRead, other.cacheRead)
        self.cacheWrite5m = max(self.cacheWrite5m, other.cacheWrite5m)
        self.cacheWrite1h = max(self.cacheWrite1h, other.cacheWrite1h)
        self.output = max(self.output, other.output)
    }
}

/// Everything one computer reported. Safe to apply more than once.
struct MachineUsageBatch: Equatable, Sendable {
    /// The computer's own clock when it started reading, used as its next starting point.
    var startedUnixMs: Int64
    var requests: [MachineUsageRequest]
    var skippedFiles = 0

    /// Rejects the whole reply unless it is complete, so a dropped connection never counts as "no more usage".
    static func decode(_ text: String) throws -> Self {
        struct Header: Decodable { let v: Int; let now: Int64 }
        struct Footer: Decodable { let end: Int; let skipped: Int }

        let decoder = JSONDecoder()
        var header: Header?
        var footer: Footer?
        var requests: [MachineUsageRequest] = []
        for line in text.utf8.split(whereSeparator: { $0 == 10 || $0 == 13 }) {
            // A login banner may come first; nothing may follow the footer.
            guard footer == nil else { throw MachineSpendError.unreadableReply }
            guard header != nil else {
                header = try? decoder.decode(Header.self, from: Data(line))
                continue
            }
            if line.first == UInt8(ascii: "[") {
                try requests.append(self.request(Data(line)))
            } else {
                guard let end = try? decoder.decode(Footer.self, from: Data(line))
                else { throw MachineSpendError.unreadableReply }
                footer = end
            }
        }
        guard let header, header.v == 1, header.now > 0, let footer, footer.end == requests.count
        else { throw MachineSpendError.unreadableReply }
        return Self(startedUnixMs: header.now, requests: requests, skippedFiles: footer.skipped)
    }

    private static func request(_ line: Data) throws -> MachineUsageRequest {
        guard let values = try? JSONSerialization.jsonObject(with: line) as? [Any], values.count == 9,
              let tool = (values[0] as? String).flatMap(MachineUsageTool.init(rawValue:)),
              let id = (values[1] as? String).flatMap(self.bytes),
              let timestamp = (values[2] as? NSNumber)?.int64Value, timestamp > 0,
              let model = values[3] as? String, model.utf8.count <= 200
        else { throw MachineSpendError.unreadableReply }
        let counts = values[4...].compactMap { ($0 as? NSNumber)?.intValue }
        guard counts.count == 5, counts.allSatisfy({ (0...1_000_000_000_000).contains($0) })
        else { throw MachineSpendError.unreadableReply }
        return MachineUsageRequest(
            tool: tool,
            id: id,
            timestampUnixMs: timestamp,
            model: model,
            input: counts[0],
            cacheRead: counts[1],
            cacheWrite5m: counts[2],
            cacheWrite1h: counts[3],
            output: counts[4])
    }

    private static func bytes(_ hex: String) -> Data? {
        let digits = hex.utf8.compactMap { Character(UnicodeScalar($0)).hexDigitValue }
        guard hex.utf8.count == MachineUsageRequest.idByteCount * 2, digits.count == hex.utf8.count else { return nil }
        return Data(stride(from: 0, to: digits.count, by: 2).map { UInt8(digits[$0] * 16 + digits[$0 + 1]) })
    }
}

public enum MachineSpendError: LocalizedError, Equatable, Sendable {
    case invalidHost
    case unreachable
    case notAuthorized
    case nodeMissing
    case unreadableReply
    case storage

    public var errorDescription: String? {
        switch self {
        case .invalidHost: "Enter one SSH host alias or user@host."
        case .unreachable: "Offline or not reachable over SSH."
        case .notAuthorized: "SSH sign-in failed. Connect once in Terminal, using a key, then try again."
        case .nodeMissing: "Node.js isn't installed on that computer."
        case .unreadableReply: "That computer's reply was incomplete. Try again."
        case .storage: "The saved usage history couldn't be opened."
        }
    }
}
