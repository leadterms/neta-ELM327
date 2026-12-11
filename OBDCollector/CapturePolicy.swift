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

/// A well-known UDS (ISO 14229) data identifier. `id` is the 16-bit DID; the
/// request is UDS service 0x22 (ReadDataByIdentifier) + the two DID bytes.
struct UdsDid: Hashable {
    let id: UInt16
    let label: String
    var hex: String { String(format: "%04X", id) }
    var request: String { "22" + hex }
}

extension UdsDid {
    /// A small generic probe set. 0xF190 (VSS) is the most widely present UDS DID;
    /// the EV candidates are probed and reported as NRCs when unsupported so the
    /// export shows exactly which identifiers this vehicle does and does not answer.
    /// The full, vehicle-correct set comes from the reference app's profile.
    static let evProbe: [UdsDid] = [
        UdsDid(id: 0xF190, label: "VSS vehicle speed"),
        UdsDid(id: 0x1E4B, label: "EV battery SOC (candidate)"),
        UdsDid(id: 0x1E88, label: "instant power (candidate)"),
        UdsDid(id: 0xF18C, label: "VSS alt (candidate)"),
    ]
}

enum UdsDidOutcome: Equatable {
    case value([UInt8])
    case nrc(UInt8)
    case noData
}

/// Single-flight, read-only UDS DID reader driven over the same ELM channel.
/// It enables CAN flow control (ATCFC1; the ELM327 auto-sends ISO-TP flow
/// control in mode 0 and reassembles multi-frame responses), then reads one DID
/// per prompt. Received bytes can never become a command: every send is a fixed
/// literal (ATCFC1 or a 22 <DID> request).
struct UdsDidReader {
    enum Phase: String { case idle, setup, reading, done }
    let bus: CANBus
    let dids: [UdsDid]
    private(set) var phase: Phase = .idle
    private(set) var outcomes: [(did: UdsDid, outcome: UdsDidOutcome)] = []
    private(set) var chunks: [CaptureChunk] = []
    private(set) var promptConfirmed = false
    private(set) var endReason = "not_started"

    private var currentDidIndex = 0
    private var pendingWrite = false
    private var hasPrompt = false
    private var response: [UInt8] = []
    private var stopRequested = false
    private var lastCommand = ""

    var running: Bool { phase == .setup || phase == .reading }
    var stopRequestedFlag: Bool { stopRequested }
    var values: [UdsDid: [UInt8]] {
        var out: [UdsDid: [UInt8]] = [:]
        for pair in outcomes {
            if case .value(let bytes) = pair.outcome { out[pair.did] = bytes }
        }
        return out
    }

    init(bus: CANBus, dids: [UdsDid]) {
        self.bus = bus
        self.dids = dids
    }

    mutating func start(at ms: Int) -> [UInt8]? {
        guard phase == .idle, !dids.isEmpty else { return nil }
        phase = .setup
        endReason = "enabling_flow_control"
        return issue(Array("ATCFC1\r".utf8), at: ms)
    }

    mutating func received(_ bytes: [UInt8], at ms: Int) -> [UInt8]? {
        guard running, !bytes.isEmpty, !hasPrompt else { return nil }
        record(.receive, bytes, at: ms)
        if let end = bytes.firstIndex(of: 0x3E) {
            hasPrompt = true
            response.append(contentsOf: bytes[..<end])
            return progress(at: ms)
        }
        response.append(contentsOf: bytes)
        return nil
    }

    mutating func wrote(_ ok: Bool, at ms: Int) -> [UInt8]? {
        guard running, pendingWrite else { return nil }
        pendingWrite = false
        guard ok else { abort("ble_write_failed"); return nil }
        return progress(at: ms)
    }

    mutating func stop(at ms: Int) -> [UInt8]? {
        stopRequested = true
        return progress(at: ms)
    }

    mutating func abort(_ reason: String) {
        guard running else { return }
        phase = .done
        pendingWrite = false
        endReason = reason
    }

    private mutating func progress(at ms: Int) -> [UInt8]? {
        guard !pendingWrite, hasPrompt else { return nil }
        hasPrompt = false
        let lines = Self.lines(from: response, excluding: lastCommand)
        switch phase {
        case .setup:
            response.removeAll(keepingCapacity: true)
            guard lines.isEmpty || lines == ["OK"] else { finish("flow_control_rejected"); return nil }
            phase = .reading
            endReason = "reading"
            guard currentDidIndex < dids.count else { finish("no_dids"); return nil }
            return issue(Array((dids[currentDidIndex].request + "\r").utf8), at: ms)
        case .reading:
            guard currentDidIndex < dids.count else { finish("all_dids_read"); return nil }
            let did = dids[currentDidIndex]
            outcomes.append((did, Self.classify(lines: lines, did: did)))
            response.removeAll(keepingCapacity: true)
            currentDidIndex += 1
            if stopRequested { finish("stopped"); return nil }
            if currentDidIndex < dids.count {
                return issue(Array((dids[currentDidIndex].request + "\r").utf8), at: ms)
            }
            finish("all_dids_read")
            return nil
        default:
            return nil
        }
    }

    private mutating func finish(_ reason: String) {
        phase = .done
        promptConfirmed = true
        endReason = reason
    }

    private mutating func issue(_ bytes: [UInt8], at ms: Int) -> [UInt8] {
        pendingWrite = true
        hasPrompt = false
        lastCommand = String(decoding: bytes, as: UTF8.self).filter { !$0.isWhitespace }
        record(.transmit, bytes, at: ms)
        return bytes
    }

    private mutating func record(_ direction: CaptureChunk.Direction, _ bytes: [UInt8], at ms: Int) {
        chunks.append(CaptureChunk(id: chunks.count, milliseconds: ms, direction: direction, bytes: bytes))
    }

    static func lines(from bytes: [UInt8], excluding command: String = "") -> [String] {
        String(decoding: bytes, as: UTF8.self)
            .uppercased()
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { line in
                !line.isEmpty && line != ">" && line.filter { !$0.isWhitespace } != command.filter { !$0.isWhitespace }
            }
    }

    /// Return the ISO-TP frame bytes (the leading byte is the ISO-TP PCI) for a
    /// CAN line. On this 11-bit target the line is `<3-hex id><frame...>`; an
    /// even-length line has no id prefix and is returned as-is.
    static func canDataBytes(of line: String) -> [UInt8]? {
        let raw = Array(line.filter { !$0.isWhitespace }.utf8)
        guard !raw.isEmpty, raw.count >= 2,
              raw.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) }) else { return nil }
        func nibble(_ c: UInt8) -> UInt8? {
            (48...57).contains(c) ? c - 48 : ((65...70).contains(c) ? c - 55 : nil)
        }
        func pairs(_ s: ArraySlice<UInt8>) -> [UInt8]? {
            guard s.count % 2 == 0 else { return nil }
            var out = [UInt8](); out.reserveCapacity(s.count / 2)
            var i = s.startIndex
            while i < s.endIndex {
                guard let hi = nibble(s[i]), let lo = nibble(s[i + 1]) else { return nil }
                out.append((hi << 4) | lo)
                i += 2
            }
            return out
        }
        if raw.count % 2 == 0 { return pairs(raw[...]) }
        return pairs(raw[3...])
    }

    /// Reassemble one DID's ISO-TP (ISO 15765-4) payload from its CAN frames:
    /// Single Frame `0x0n <n bytes>`, First Frame `0x1x len_hi len_lo <6 bytes>`
    /// plus Consecutive Frames `0x2x..0x6x <7 bytes>` up to the declared length.
    static func reassembleIsoTp(lines: [String]) -> [UInt8]? {
        var payload = [UInt8]()
        var expectedLength: Int? = nil
        for line in lines {
            guard let data = canDataBytes(of: line), let pci = data.first else { continue }
            switch pci {
            case 0x00...0x07:
                let count = Int(pci)
                payload = Array(data.dropFirst().prefix(count))
                expectedLength = count
            case 0x10...0x1F:
                expectedLength = (Int(pci & 0x0F) << 8) | Int(data.count > 1 ? data[1] : 0)
                payload = Array(data.dropFirst(2))
            case 0x20...0x6F:
                payload.append(contentsOf: data.dropFirst())
            default:
                continue  // flow-control or a foreign frame: not part of this UDS payload
            }
            if let expectedLength, payload.count >= expectedLength {
                return Array(payload.prefix(expectedLength))
            }
        }
        return payload.isEmpty ? nil : payload
    }

    static func classify(lines: [String], did: UdsDid) -> UdsDidOutcome {
        guard let payload = reassembleIsoTp(lines: lines), !payload.isEmpty else { return .noData }
        let hi = UInt8(did.id >> 8), lo = UInt8(did.id & 0xFF)
        if payload.count >= 3, payload[0] == 0x62, payload[1] == hi, payload[2] == lo {
            return .value(Array(payload.dropFirst(3)))
        }
        if payload.count >= 3, payload[0] == 0x7F, payload[1] == 0x22 {
            return .nrc(payload[2])
        }
        return .noData
    }

    /// Printable-ASCII rendering of a value, used to make VIN/serial-style DIDs
    /// readable in the export (only when every byte is a printable ASCII letter).
    static func asciiIfPrintable(_ bytes: [UInt8]) -> String? {
        guard !bytes.isEmpty, bytes.allSatisfy({ (0x20...0x7E).contains($0) }) else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func nrcText(_ code: UInt8) -> String {
        switch code {
        case 0x12: return "requestOutOfRange"
        case 0x13: return "subFunctionNotSupported"
        case 0x31: return "incorrectMessageDataNotAllowed"
        case 0x7F: return "generalReject"
        case 0x11: return "serviceNotSupportedInActiveSession"
        default: return String(format: "0x%02X", code)
        }
    }

    func report() -> String {
        var lines = ["UDS-READ 3", "Bus: \(bus.rawValue) (\(bus.label))",
                     "Flow control: ATCFC1 (auto, ISO 15765-4)",
                     "End: \(endReason); prompt confirmed: \(promptConfirmed ? "yes" : "no")"]
        lines.append("DID results:")
        for pair in outcomes {
            switch pair.outcome {
            case .value(let bytes):
                let hex = bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
                if let ascii = Self.asciiIfPrintable(bytes) {
                    lines.append(String(format: "%@ %@ -> %s = \"%@\"", pair.did.hex, pair.did.label, hex, ascii))
                } else {
                    lines.append(String(format: "%@ %@ -> 62 %@", pair.did.hex, pair.did.label, hex))
                }
            case .nrc(let code):
                lines.append(String(format: "%@ %@ -> NRC %@ (0x%02X)", pair.did.hex, pair.did.label, Self.nrcText(code), code))
            case .noData:
                lines.append("\(pair.did.hex) \(pair.did.label) -> no data")
            }
        }
        lines.append("Raw UDS TX/RX:")
        lines.append(contentsOf: chunks.map(\.line))
        return lines.joined(separator: "\n") + "\n"
    }
}
