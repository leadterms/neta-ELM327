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

enum ELMProtocolChoice: Int, CaseIterable, Identifiable, Hashable {
    case automatic = 0, standard500 = 6, extended500, standard250, extended250
    var id: Int { rawValue }
    var label: String { CANBus(rawValue: rawValue)?.label ?? "自动识别（标准诊断）" }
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

/// Single-flight, read-only ELM session. A caller can enter only through an explicit start.
struct CaptureSession {
    enum State: String, Equatable {
        case idle, running, sampleRead, sampleNoReply, maskAvailable, zeroBitmap, noStandardReply
        case adapterRejected, protocolUnconfirmed, timedOut, writeFailed, limitExceeded, linkLost, interrupted
    }

    private enum Step: Int, CaseIterable {
        case reset, echoOff, headersOn, memoryOff, spacesOff, selectProtocol, readMask, protocolNumber, sample

        func command(_ choice: ELMProtocolChoice) -> String {
            switch self {
            case .reset: return "ATZ"
            case .echoOff: return "ATE0"
            case .headersOn: return "ATH1"
            case .memoryOff: return "ATM0"
            case .spacesOff: return "ATS0"
            case .selectProtocol: return choice == .automatic ? "ATSP0" : "ATTP\(choice.rawValue)"
            case .readMask: return "0100"
            case .protocolNumber: return "ATDPN"
            case .sample: return "010D"
            }
        }

        var timeoutSeconds: Int {
            switch self {
            case .reset: return 6
            case .readMask: return 15
            case .sample: return 5
            default: return 4
            }
        }
    }

    private struct Pending {
        let step: Step
        var ack: Bool
        var prompt = false
        var reply: [UInt8] = []
    }

    private static let maxChunks = 512
    private static let maxReplyBytes = 8192
    private static let maxRXBytes = 65536
    private var receivedByteCount = 0
    private var pending: Pending?
    private var acknowledgedWrites = true
    private var synchronized = true
    private var choice = ELMProtocolChoice.automatic
    private var exchanges: [String] = []
    private(set) var chunks: [CaptureChunk] = []
    private(set) var state: State = .idle
    private(set) var failureCommand: String?
    private(set) var adapterVersion: String?
    private(set) var protocolText: String?
    private(set) var bus: CANBus?
    private(set) var masks: [UInt32] = []
    private(set) var speedsKmh: [UInt8] = []
    var waiting: Bool { pending != nil }
    var canBegin: Bool { !waiting && synchronized }
    var readyForMonitor: Bool { canBegin && bus != nil }
    var currentCommand: String? { pending?.step.command(choice) }
    var timeoutSeconds: Int? { pending?.step.timeoutSeconds }

    mutating func begin(_ choice: ELMProtocolChoice, acknowledgeWrite: Bool, at ms: Int) -> [UInt8]? {
        guard canBegin else { return nil }
        self = CaptureSession()
        self.choice = choice
        self.acknowledgedWrites = acknowledgeWrite
        state = .running
        return issue(.reset, at: ms)
    }

    mutating func receive(_ bytes: [UInt8], at ms: Int) -> [UInt8]? {
        guard var request = pending, !bytes.isEmpty else { return nil }
        let maxSave = min(Self.maxReplyBytes - request.reply.count, Self.maxRXBytes - receivedByteCount)
        guard chunks.count < Self.maxChunks, maxSave > 0 else { abort(.limitExceeded); return nil }
        let saved = Array(bytes.prefix(maxSave))
        receivedByteCount += saved.count
        record(.receive, saved, at: ms)
        guard saved.count == bytes.count else { abort(.limitExceeded); return nil }
        if !request.prompt {
            if let prompt = saved.firstIndex(of: 0x3E) {
                request.reply += saved[..<prompt]
                request.prompt = true
            } else { request.reply += saved }
            pending = request
        }
        return advance(at: ms)
    }

    mutating func writeCompleted(success: Bool, at ms: Int) -> [UInt8]? {
        guard acknowledgedWrites, var request = pending, !request.ack else { return nil }
        guard success else { abort(.writeFailed); return nil }
        request.ack = true
        pending = request
        return advance(at: ms)
    }

    mutating func abort(_ why: State) {
        guard let step = pending?.step else { return }
        end(why, failedAt: step, promptConfirmed: false)
    }

    private mutating func advance(at ms: Int) -> [UInt8]? {
        guard let request = pending, request.ack, request.prompt else { return nil }
        let command = request.step.command(choice)
        let lines = String(decoding: request.reply, as: UTF8.self)
            .components(separatedBy: .newlines)
            .map { $0.uppercased().trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && Self.compact($0) != command }
        exchanges.append("\(ms) ms \(command): prompt + \(acknowledgedWrites ? "write ack" : "unacknowledged write")")
        switch request.step {
        case .reset:
            adapterVersion = lines.first { line in
                (line.hasPrefix("ELM327") || line.hasPrefix("OBDLINK") || line.hasPrefix("STN")) && line.utf8.count <= 96
            }
            guard adapterVersion != nil else { end(.adapterRejected, failedAt: .reset); return nil }
        case .echoOff, .headersOn, .memoryOff, .spacesOff, .selectProtocol:
            guard lines == ["OK"] else { end(.adapterRejected, failedAt: request.step); return nil }
        case .readMask:
            masks = Self.positive(lines, pid: 0, count: 4).map { bytes in
                bytes.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            }
        case .protocolNumber:
            if lines.count == 1 {
                let text = Self.compact(lines[0])
                if let number = Self.protocolValue(text) {
                    protocolText = text
                    if choice == .automatic || choice.rawValue == number { bus = CANBus(rawValue: number) }
                }
            }
            // No success from an AT reply, a prompt, an echoed command, or an unknown protocol.
            guard bus != nil else {
                end(masks.isEmpty && choice == .automatic && protocolText == "A0" ? .noStandardReply : .protocolUnconfirmed,
                    failedAt: .protocolNumber)
                return nil
            }
            if masks.isEmpty { end(.noStandardReply); return nil }
            if !masks.contains(where: { $0 != 0 }) { end(.zeroBitmap); return nil }
            // Standard service 01 PID 0D (vehicle speed), once, only if the bitmap includes it.
            if !masks.contains(where: { $0 & 0x0008_0000 != 0 }) { end(.maskAvailable); return nil }
        case .sample:
            speedsKmh = Self.positive(lines, pid: 0x0D, count: 1).map { $0[0] }
            end(speedsKmh.isEmpty ? .sampleNoReply : .sampleRead, failedAt: speedsKmh.isEmpty ? .sample : nil)
            return nil
        }
        guard let next = Step(rawValue: request.step.rawValue + 1) else { return nil }
        return issue(next, at: ms)
    }

    private mutating func issue(_ step: Step, at ms: Int) -> [UInt8]? {
        guard chunks.count < Self.maxChunks else { end(.limitExceeded, failedAt: step); return nil }
        pending = Pending(step: step, ack: !acknowledgedWrites)
        let bytes = Array((step.command(choice) + "\r").utf8)
        record(.transmit, bytes, at: ms)
        return bytes
    }

    private mutating func end(_ result: State, failedAt step: Step? = nil, promptConfirmed: Bool = true) {
        state = result
        failureCommand = step?.command(choice)
        synchronized = promptConfirmed
        if !promptConfirmed { bus = nil }
        pending = nil
    }

    private mutating func record(_ direction: CaptureChunk.Direction, _ bytes: [UInt8], at ms: Int) {
        chunks.append(CaptureChunk(id: chunks.count, milliseconds: ms, direction: direction, bytes: bytes))
    }

    private static func compact(_ line: String) -> String { line.filter { !$0.isWhitespace } }

    private static func protocolValue(_ text: String) -> Int? {
        let digits = text.count == 2 && text.first == "A" ? text.dropFirst() : text[...]
        guard digits.utf8.count == 1, let v = Int(digits, radix: 16), (0...12).contains(v) else { return nil }
        return v
    }

    private static func positive(_ lines: [String], pid: UInt8, count: Int) -> [[UInt8]] {
        let size = count + 2
        return lines.compactMap { line -> [UInt8]? in
            let text = compact(line)
            let raw = Array(text.utf8.prefix(25))
            guard !raw.isEmpty, raw.count <= 24,
                  raw.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) }) else { return nil }
            func bytes(_ source: ArraySlice<UInt8>) -> [UInt8]? {
                guard source.count % 2 == 0 else { return nil }
                return stride(from: source.startIndex, to: source.endIndex, by: 2).map { i in
                    func nibble(_ b: UInt8) -> UInt8 { b <= 57 ? b - 48 : b - 55 }
                    return (nibble(source[i]) << 4) | nibble(source[i + 1])
                }
            }
            var payload: [UInt8] = []
            if raw.count == 2 * size, let plain = bytes(raw[...]) {
                payload = plain
            } else {
                let width = raw.count % 2 == 1 ? 3 : 8
                guard raw.count >= width + 2 * (size + 1),
                      let id = UInt32(String(decoding: raw.prefix(width), as: UTF8.self), radix: 16),
                      id <= (width == 3 ? 0x7FF : 0x1FFF_FFFF),
                      let frame = bytes(raw.dropFirst(width)), frame.count <= 8,
                      frame.first == UInt8(size) else { return nil }
                payload = Array(frame.dropFirst().prefix(size))
            }
            guard payload.count == size, payload[0] == 0x41, payload[1] == pid else { return nil }
            return Array(payload.dropFirst(2))
        }
    }

    func report(services: [ServiceSpec], profile: CollectorProfile?) -> String {
        var lines = ["ELM-SESSION 2", "2S profile: \(profile == nil ? "not matched" : "18F0 / RX 2AF0 / TX 2AF1")",
                     "Requested: \(choice.label)", "Result: \(state.rawValue)",
                     "Adapter: \(adapterVersion ?? "unconfirmed")", "ATDPN: \(protocolText ?? "unconfirmed")"]
        if let fail = failureCommand { lines.append("Failed or unconfirmed step: \(fail)") }
        for mask in masks { lines.append(String(format: "0100 bitmap: %08X", mask)) }
        for speed in speedsKmh { lines.append("010D speed: \(speed) km/h") }
        lines += ["BLE services:"]
        for service in services {
            lines.append("  \(service.uuid)")
            for char in service.characteristics { lines.append("    \(char.uuid) [\(char.summary)]") }
        }
        lines += ["Completed exchanges:"] + exchanges + ["Raw command TX/RX (see BLE phases for submission; TX is not a bus acknowledgement):"]
        lines += chunks.map(\.line)
        return lines.joined(separator: "\n") + "\n"
    }
}
