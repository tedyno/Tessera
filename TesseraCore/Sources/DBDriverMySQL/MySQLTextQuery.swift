import Foundation
import MySQLNIO
import NIOCore

/// One statement over the text protocol. mysql-nio's own command reports rows only;
/// this one keeps what it drops: the column list of an empty result, the affected row
/// count and the server's status flags.
///
/// Runs on the connection's event loop; the outcome is read once the send completed.
final class MySQLTextQuery: MySQLCommand, @unchecked Sendable {
    typealias Column = MySQLProtocol.ColumnDefinition41

    struct Outcome: Sendable {
        var columns: [Column] = []
        /// nil when the statement produced a result set.
        var affectedRows: Int?
        /// Rows an UPDATE found, changed or not.
        var matchedRows: Int?
        var status: MySQLProtocol.StatusFlags = []
        var returnedRows = false
    }

    private enum Phase { case reply, columns(Int), endOfColumns, rows }

    /// Length at which the protocol splits a packet into several.
    static let maxPacketPayload = 0xFF_FFFF

    private let request: Request
    private let onColumns: ([Column]) -> Void
    private let onRow: ([ByteBuffer?]) -> Void
    private var phase = Phase.reply
    /// Pieces of a row longer than one packet.
    private var partial: ByteBuffer?
    private(set) var outcome = Outcome()

    enum Request { case query(String), ping }

    init(_ request: Request, onColumns: @escaping ([Column]) -> Void = { _ in },
         onRow: @escaping ([ByteBuffer?]) -> Void = { _ in }) {
        self.request = request
        self.onColumns = onColumns
        self.onRow = onRow
    }

    func activate(capabilities: MySQLProtocol.CapabilityFlags) throws -> MySQLCommandState {
        var packet = MySQLPacket()
        switch request {
        case .query(let sql):
            packet.payload.writeInteger(0x03, as: UInt8.self)
            packet.payload.writeString(sql)
        case .ping:
            packet.payload.writeInteger(0x0E, as: UInt8.self)
        }
        return MySQLCommandState(response: [packet])
    }

    func handle(packet: inout MySQLPacket, capabilities: MySQLProtocol.CapabilityFlags) throws -> MySQLCommandState {
        let length = packet.payload.readableBytes
        if partial != nil {
            partial!.writeBuffer(&packet.payload)
            guard length < Self.maxPacketPayload else { return MySQLCommandState() }
            packet.payload = partial!
            partial = nil
        } else if length == Self.maxPacketPayload {
            partial = packet.payload
            return MySQLCommandState()
        } else if packet.isError {
            throw MySQLServerError(try packet.decode(MySQLProtocol.ERR_Packet.self, capabilities: capabilities))
        } else if case .rows = phase, packet.isEOF {
            readEnd(&packet.payload, deprecatedEOF: capabilities.contains(.CLIENT_DEPRECATE_EOF))
            return MySQLCommandState(done: true)
        }

        switch phase {
        case .reply:
            if packet.isOK {
                try readOK(&packet.payload)
                return MySQLCommandState(done: true)
            }
            guard let count = packet.payload.readPackedInteger() else { throw MySQLError.protocolError }
            outcome.returnedRows = true
            outcome.columns.reserveCapacity(count)
            phase = .columns(count)
        case .columns(let count):
            outcome.columns.append(try packet.decode(Column.self, capabilities: capabilities))
            if outcome.columns.count == count {
                onColumns(outcome.columns)
                phase = capabilities.contains(.CLIENT_DEPRECATE_EOF) ? .rows : .endOfColumns
            }
        case .endOfColumns:
            phase = .rows
        case .rows:
            onRow(try MySQLProtocol.TextResultSetRow.decode(from: &packet, columnCount: outcome.columns.count).values)
        }
        return MySQLCommandState()
    }

    /// `<00> affected:lenenc lastID:lenenc status:2 warnings:2 info`. Read by hand:
    /// mysql-nio decodes `info` by what the server supports, not by what was agreed.
    private func readOK(_ payload: inout ByteBuffer) throws {
        payload.moveReaderIndex(forwardBy: 1)
        guard let affected = payload.readPackedInteger(), payload.readPackedInteger() != nil,
              let status = payload.readInteger(endianness: .little, as: UInt16.self)
        else { throw MySQLError.protocolError }
        outcome.affectedRows = affected
        outcome.status = .init(rawValue: status)
        payload.moveReaderIndex(forwardBy: min(2, payload.readableBytes))
        let info = payload.readString(length: payload.readableBytes) ?? ""
        // "Rows matched: 1  Changed: 0  Warnings: 0", in the server's language.
        if info.contains(":") {
            let numbers = info.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
            if numbers.count == 3 { outcome.matchedRows = numbers[0] }
        }
    }

    private func readEnd(_ payload: inout ByteBuffer, deprecatedEOF: Bool) {
        payload.moveReaderIndex(forwardBy: 1)
        if deprecatedEOF {
            _ = payload.readPackedInteger()
            _ = payload.readPackedInteger()
        } else {
            payload.moveReaderIndex(forwardBy: min(2, payload.readableBytes))
        }
        if let status = payload.readInteger(endianness: .little, as: UInt16.self) {
            outcome.status = .init(rawValue: status)
        }
    }
}

/// What the server said, its code and SQLSTATE included.
struct MySQLServerError: Error, CustomStringConvertible {
    let message: String
    let code: UInt16
    let sqlState: String?

    init(_ packet: MySQLProtocol.ERR_Packet) {
        message = packet.errorMessage
        code = packet.errorCode.rawValue
        sqlState = packet.sqlState
    }

    /// `KILL QUERY` answers the killed statement with this.
    var isInterruption: Bool { code == 1317 }

    /// `CALL` of a procedure that SELECTs needs a client that takes several results, which
    /// has to be said at login, where MySQLNIO doesn't let anyone in. The server's own
    /// words ("can't return a result set in the given context") blame the procedure.
    private var hint: String {
        code == 1312 ? "\nTessera can't show the rows a procedure returns yet. One that only changes data works." : ""
    }

    var description: String {
        "\(message)\(hint)\n(ERROR \(code)\(sqlState.map { ", SQLSTATE \($0)" } ?? ""))"
    }
}

extension ByteBuffer {
    /// The protocol's length-encoded integer.
    mutating func readPackedInteger() -> Int? {
        guard let first = readInteger(as: UInt8.self) else { return nil }
        let width: Int
        switch first {
        case 0xFC: width = 2
        case 0xFD: width = 3
        case 0xFE: width = 8
        case 0xFB, 0xFF: return nil
        default: return Int(first)
        }
        guard let bytes = readBytes(length: width) else { return nil }
        return Int(truncatingIfNeeded: bytes.reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) })
    }
}
