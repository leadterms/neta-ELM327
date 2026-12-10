import Foundation

struct CharacteristicSpec {
    let uuid: String
    let notifies: Bool
    let indicates: Bool
    let writes: Bool
    let writesWithoutResponse: Bool
    var properties: String = ""

    var summary: String {
        if !properties.isEmpty { return properties }
        return [("notify", notifies), ("indicate", indicates), ("write", writes),
                ("writeWithoutResponse", writesWithoutResponse)]
            .filter { $0.1 }.map { $0.0 }.joined(separator: ", ")
    }
}

struct ServiceSpec {
    let uuid: String
    let characteristics: [CharacteristicSpec]
}

struct CollectorProfile: Equatable {
    let service: Int
    let receive: Int
    let transmit: Int
    let acknowledgeWrite: Bool

    private static func canonical(_ uuid: String) -> String {
        let u = uuid.uppercased()
        let base = "-0000-1000-8000-00805F9B34FB"
        if u.count == 4 { return "0000" + u + base }
        if u.count == 8 { return u + base }
        return u
    }

    static func match(_ services: [ServiceSpec]) -> Self? {
        let candidates = services.indices.filter { canonical(services[$0].uuid) == canonical("18F0") }
        guard candidates.count == 1, let service = candidates.first else { return nil }
        let chars = services[service].characteristics
        let rx = chars.indices.filter { canonical(chars[$0].uuid) == canonical("2AF0") }
        let tx = chars.indices.filter { canonical(chars[$0].uuid) == canonical("2AF1") }
        guard rx.count == 1, tx.count == 1, let r = rx.first, let t = tx.first,
              chars[r].notifies || chars[r].indicates,
              chars[t].writes || chars[t].writesWithoutResponse else { return nil }
        return Self(service: service, receive: r, transmit: t, acknowledgeWrite: chars[t].writes)
    }
}

enum CaptureProbe: String, Equatable { case identify = "ATI", supportedPIDs = "0100" }
enum CaptureOutcome: Equatable {
    case identified, unsupportedAdapter, vehicleReply, interrupted, writeFailed, limitExceeded
}

struct CaptureChunk: Identifiable {
    enum Direction: String { case transmit = "TX", receive = "RX" }
    let id: Int
    let milliseconds: Int
    let direction: Direction
    let bytes: [UInt8]

    var hex: String { bytes.map { String(format: "%02X", $0) }.joined(separator: " ") }
    var ascii: String {
        bytes.map { b in
            switch b {
            case 13: return "\\r"
            case 10: return "\\n"
            case 32...126: return String(decoding: [b], as: UTF8.self)
            default: return "."
            }
        }.joined()
    }
    var line: String { "\(milliseconds) ms \(direction.rawValue) \(hex) | \(ascii)" }
}

struct CaptureSession {
    private struct Pending {
        let probe: CaptureProbe
        let needsAck: Bool
        var hasAck: Bool
        var hasPrompt = false
        var reply: [UInt8] = []
    }

    static let maxChunks = 128
    static let maxReplyBytes = 4096
    private var synchronized = true
    private var identified = false
    private var pending: Pending?
    private(set) var chunks: [CaptureChunk] = []
    var waiting: Bool { pending != nil }

    func allows(_ probe: CaptureProbe) -> Bool {
        synchronized && !waiting && chunks.count < Self.maxChunks && (probe == .identify || identified)
    }

    mutating func begin(_ probe: CaptureProbe, acknowledgeWrite: Bool, at ms: Int) -> [UInt8]? {
        guard allows(probe) else { return nil }
        if probe == .identify { identified = false }
        let bytes = Array((probe.rawValue + "\r").utf8)
        pending = Pending(probe: probe, needsAck: acknowledgeWrite, hasAck: !acknowledgeWrite)
        record(.transmit, bytes, at: ms)
        return bytes
    }

    mutating func receive(_ bytes: [UInt8], at ms: Int) -> CaptureOutcome? {
        guard var request = pending, !request.hasPrompt, !bytes.isEmpty else { return nil }
        let prompt = bytes.firstIndex(of: 0x3E)
        let part = prompt.map { Array(bytes[...$0]) } ?? bytes
        guard part.count <= Self.maxReplyBytes - request.reply.count, chunks.count < Self.maxChunks else {
            invalidate()
            return .limitExceeded
        }
        record(.receive, part, at: ms)
        request.reply.append(contentsOf: part)
        request.hasPrompt = prompt != nil
        pending = request
        return finishIfComplete()
    }

    mutating func writeCompleted(success: Bool) -> CaptureOutcome? {
        guard var request = pending, request.needsAck, !request.hasAck else { return nil }
        guard success else {
            invalidate()
            return .writeFailed
        }
        request.hasAck = true
        pending = request
        return finishIfComplete()
    }

    mutating func abort() -> CaptureOutcome? {
        guard waiting else { return nil }
        invalidate()
        return .interrupted
    }

    private mutating func finishIfComplete() -> CaptureOutcome? {
        guard let request = pending, request.hasAck, request.hasPrompt else { return nil }
        pending = nil
        if request.probe == .supportedPIDs { return .vehicleReply }
        let text = String(decoding: request.reply, as: UTF8.self).uppercased()
        identified = text.components(separatedBy: .newlines).contains { line in
            let version = line.trimmingCharacters(in: .whitespaces)
            return version.hasPrefix("ELM327") || version.hasPrefix("OBDLINK") || version.hasPrefix("STN")
        }
        return identified ? .identified : .unsupportedAdapter
    }

    private mutating func invalidate() {
        synchronized = false
        identified = false
        pending = nil
    }

    private mutating func record(_ direction: CaptureChunk.Direction, _ bytes: [UInt8], at ms: Int) {
        chunks.append(CaptureChunk(id: chunks.count, milliseconds: ms, direction: direction, bytes: bytes))
    }

    func report(services: [ServiceSpec], profile: CollectorProfile?) -> String {
        var lines = ["OBD-CAPTURE 1", "2S profile: \(profile == nil ? "not matched" : "18F0 / RX 2AF0 / TX 2AF1")", "BLE services:"]
        for service in services {
            lines.append("  \(service.uuid)")
            for char in service.characteristics {
                lines.append("    \(char.uuid) [\(char.summary)]")
            }
        }
        lines.append("Raw TX/RX:")
        lines.append(contentsOf: chunks.map(\.line))
        if waiting { lines.append("Probe still pending at export.") }
        return lines.joined(separator: "\n") + "\n"
    }
}
