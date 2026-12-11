import Foundation

enum CANBus: Int, CaseIterable, Identifiable, Hashable {
    case standard500 = 6, extended500, standard250, extended250
    var id: Int { rawValue }
    var label: String {
        let width = self == .standard500 || self == .standard250 ? 11 : 29
        let rate = rawValue < 8 ? 500 : 250
        return "\(width) 位 · \(rate) kbit/s"
    }

    // ELM327 adapter settings only. TP selects one fixed protocol; M0 prevents
    // the result being saved. CSM1 and CFC0 are required before Monitor All.
    var settings: [String] {
        ["ATM0", "ATCSM1", "ATTP\(rawValue)", "ATCFC0", "ATH1", "ATCAF0", "ATS1", "ATD1", "ATDPN"]
    }
}

enum CANStop: String { case manual, duration, capacity, background, disconnect }
struct CANFrame: Hashable {
    let bits: Int
    let id: UInt32
    let data: [UInt8]
    var idText: String { String(format: bits == 11 ? "%03X" : "%08X", id) }
    var dataText: String { data.map { String(format: "%02X", $0) }.joined(separator: " ") }

    static func parse(_ line: String) -> Self? {
        let tokens = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard let first = tokens.first else { return nil }
        func hex(_ token: Substring) -> UInt32? {
            guard !token.isEmpty, token.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) }) else { return nil }
            return UInt32(token, radix: 16)
        }
        let bits: Int
        let id: UInt32
        let dlcIndex: Int
        if first.count == 3, let value = hex(first), value <= 0x7FF {
            (bits, id, dlcIndex) = (11, value, 1)
        } else if first.count == 8, let value = hex(first), value <= 0x1FFF_FFFF {
            (bits, id, dlcIndex) = (29, value, 1)
        } else if tokens.count >= 5, tokens.prefix(4).allSatisfy({ $0.count == 2 }),
                  let value = hex(Substring(tokens.prefix(4).joined())), value <= 0x1FFF_FFFF {
            (bits, id, dlcIndex) = (29, value, 4)
        } else { return nil }
        guard tokens.count > dlcIndex, tokens[dlcIndex].count == 1,
              let length = hex(tokens[dlcIndex]), length <= 8,
              tokens.count == dlcIndex + 1 + Int(length) else { return nil }
        var bytes: [UInt8] = []
        for token in tokens.dropFirst(dlcIndex + 1) {
            guard token.count == 2, let value = hex(token) else { return nil }
            bytes.append(UInt8(value))
        }
        return Self(bits: bits, id: id, data: bytes)
    }
}

struct CANRow {
    let milliseconds: Int
    let frame: CANFrame
}

/// Pure single-flight ELM command/recording state. All writes are fixed literals
/// (or a fixed protocol number); received bytes can never become a command.
struct CANMonitor {
    enum Phase: String { case idle, setup, listening, stopping, done }
    let bus: CANBus
    let maxFrames: Int
    private let setup: [String]
    static let maxFrameLimit = 65_536
    static let maxRawBytes = 4 * 1024 * 1024
    static let maxRawChunks = 65_536
    static let listeningDurationSeconds = 600
    // The ELM327's internal UART buffer is only 256 bytes; a busy CAN bus fills it
    // and the adapter prints BUFFER FULL, then drops back to the prompt. Re-issue
    // ATMA (the adapter's CAN settings persist) a bounded number of times so a
    // long capture keeps going instead of ending after the first burst.
    static let maxResumes = 240
    private var resumes = 0
    private var sawBufferFull = false
    var resumeCount: Int { resumes }
    private static let adapterMessages = ["BUFFER FULL", "STOPPED", "CAN ERROR", "RX ERROR", "DATA ERROR",
                                          "BUS ERROR", "BUS BUSY", "NO DATA", "UNABLE TO CONNECT", "?"]
    private var step = 0
    private var raw: [CaptureChunk] = []
    private var rawRX = 0
    private var pendingWrite = false
    private var hasPrompt = false
    private var response: [UInt8] = []
    private var line: [UInt8] = []
    private var oversizedLine = false
    private var stopReason: CANStop?
    private var statuses: [String: Int] = [:]
    private var droppedRX = 0
    private var omittedRows = 0

    private(set) var phase: Phase = .idle
    private(set) var frames: [CANRow] = []
    private(set) var unparsedLines = 0
    private(set) var promptConfirmed = false
    private(set) var endReason = "not_started"
    var running: Bool { phase == .setup || phase == .listening || phase == .stopping }
    var stopRequested: Bool { stopReason != nil }
    var bufferFull: Bool { statuses["BUFFER FULL"] != nil }

    init(bus: CANBus, maxFrames: Int = Self.maxFrameLimit, listeningDuration: Int = Self.listeningDurationSeconds) {
        self.bus = bus
        self.maxFrames = max(1, min(maxFrames, Self.maxFrameLimit))
        self.setup = bus.settings
        self.requestedDuration = max(1, listeningDuration)
    }

    private(set) var requestedDuration: Int
    private var startListeningMs: Int?
    private(set) var lastMs: Int = 0
    /// Actual time spent listening, in milliseconds (0 until listening began).
    var listenedMilliseconds: Int {
        guard let startListeningMs else { return 0 }
        return max(0, lastMs - startListeningMs)
    }

    mutating func start(at ms: Int) -> [UInt8]? {
        guard phase == .idle else { return nil }
        phase = .setup
        endReason = "setting_up"
        return issue(Array((setup[step] + "\r").utf8), at: ms)
    }

    mutating func received(_ bytes: [UInt8], at ms: Int) -> [UInt8]? {
        guard running, !bytes.isEmpty, !hasPrompt else { return nil }
        lastMs = ms
        let end = bytes.firstIndex(of: 0x3E)
        hasPrompt = end != nil
        let available = raw.count < Self.maxRawChunks ? Self.maxRawBytes - rawRX : 0
        let room = max(0, available)
        let saved = Array(bytes.prefix(room))
        rawRX += saved.count
        droppedRX += bytes.count - saved.count
        if !saved.isEmpty { append(.receive, saved, at: ms) }
        let payload = saved.prefix(min(end ?? saved.count, saved.count))
        if phase == .setup {
            guard droppedRX == 0, payload.count <= 512 - response.count else {
                abort("setup_reply_limit")
                return nil
            }
            response.append(contentsOf: payload)
        } else {
            for byte in payload {
                if byte == 13 || byte == 10 {
                    consumeLine(at: ms)
                } else if !oversizedLine {
                    if line.count == 96 { oversizedLine = true } else { line.append(byte) }
                }
            }
            if hasPrompt { consumeLine(at: ms) }
            if phase == .listening && (frames.count >= maxFrames || rawRX >= Self.maxRawBytes || raw.count >= Self.maxRawChunks || droppedRX > 0) {
                stopReason = stopReason ?? .capacity
            }
        }
        return progress(at: ms)
    }

    mutating func wrote(_ ok: Bool, at ms: Int) -> [UInt8]? {
        guard running, pendingWrite else { return nil }
        lastMs = ms
        pendingWrite = false
        guard ok else { abort("ble_write_failed"); return nil }
        return progress(at: ms)
    }

    mutating func stop(_ why: CANStop, at ms: Int) -> [UInt8]? {
        if phase == .setup { lastMs = ms; abort("setup_cancelled_\(why.rawValue)"); return nil }
        guard phase == .listening else { return nil }
        lastMs = ms
        stopReason = stopReason ?? why
        return progress(at: ms)
    }

    mutating func abort(_ reason: String) {
        guard running else { return }
        phase = .done
        pendingWrite = false
        endReason = reason
    }

    private mutating func progress(at ms: Int) -> [UInt8]? {
        guard !pendingWrite else { return nil }
        if phase == .setup {
            guard hasPrompt else { return nil }
            let command = setup[step]
            var lines = String(decoding: response, as: UTF8.self).uppercased()
                .components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            if lines.first?.filter({ !$0.isWhitespace }) == command { lines.removeFirst() }
            let expected = command == "ATDPN" ? String(bus.rawValue) : "OK"
            guard lines == [expected] else { finish("setup_rejected_\(command)"); return nil }
            step += 1
            response.removeAll(keepingCapacity: true)
            if step < setup.count { return issue(Array((setup[step] + "\r").utf8), at: ms) }
            phase = .listening
            startListeningMs = ms
            endReason = "listening"
            return issue(Array("ATMA\r".utf8), at: ms)
        }
        if hasPrompt {
            if sawBufferFull, stopReason == nil, resumes < Self.maxResumes {
                sawBufferFull = false
                resumes += 1
                endReason = "listening"
                // The adapter's CAN settings persist after BUFFER FULL; restarting
                // the monitor keeps the capture continuous instead of ending it.
                return issue(Array("ATMA\r".utf8), at: ms)
            }
            finish(bufferFull ? "adapter_buffer_full" : (stopReason?.rawValue ?? "adapter_prompt"))
        } else if phase == .listening && stopReason != nil {
            phase = .stopping
            // ELM stops monitoring on a single character. CR can repeat the
            // previous command if the adapter has already returned to prompt.
            return issue([0x20], at: ms)
        }
        return nil
    }

    private mutating func finish(_ reason: String) {
        phase = .done
        promptConfirmed = true
        endReason = reason
    }

    private mutating func issue(_ bytes: [UInt8], at ms: Int) -> [UInt8] {
        pendingWrite = true
        hasPrompt = false
        append(.transmit, bytes, at: ms)
        return bytes
    }

    private mutating func append(_ direction: CaptureChunk.Direction, _ bytes: [UInt8], at ms: Int) {
        raw.append(CaptureChunk(id: raw.count, milliseconds: ms, direction: direction, bytes: bytes))
    }

    private mutating func consumeLine(at ms: Int) {
        defer { line.removeAll(keepingCapacity: true); oversizedLine = false }
        if oversizedLine { unparsedLines += 1; return }
        let text = String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespaces).uppercased()
        guard !text.isEmpty, text.filter({ !$0.isWhitespace }) != "ATMA" else { return }
        if let frame = CANFrame.parse(text) {
            if frames.count < maxFrames { frames.append(CANRow(milliseconds: ms, frame: frame)) }
            else { omittedRows += 1 }
        } else if let status = Self.adapterMessages.first(where: { text == $0 || text.hasSuffix("<\($0)") }) {
            statuses[status, default: 0] += 1
            if status == "BUFFER FULL" { sawBufferFull = true }
        } else {
            unparsedLines += 1
        }
    }

    func report() -> String {
        var lines = ["CAN-CAPTURE 1", "ELM protocol: \(bus.rawValue) (\(bus.label))",
                     "rx_ms: Bluetooth arrival time relative to connection; NOT a CAN timestamp",
                     "Requested duration: \(requestedDuration)s",
                     "Listening window: \(startListeningMs.map(String.init) ?? "-") to \(lastMs) ms; listened \(listenedMilliseconds / 1000)s",
                     "End: \(endReason); ELM prompt confirmed: \(promptConfirmed ? "yes" : "no")",
                     "Buffer full events: \(statuses["BUFFER FULL", default: 0]); auto-resumes: \(resumes)",
                     "Frames indexed: \(frames.count); unparsed lines: \(unparsedLines); omitted rows: \(omittedRows); omitted RX bytes: \(droppedRX)"]
        for key in statuses.keys.sorted() { lines.append("Adapter: \(key) (\(statuses[key, default: 0]))") }
        lines += ["CAN frames in received order:", "sequence,rx_ms,id_bits,can_id,dlc,data"]
        for (i, row) in frames.enumerated() {
            let f = row.frame
            lines.append("\(i + 1),\(row.milliseconds),\(f.bits),\(f.idText),\(f.data.count),\(f.dataText)")
        }
        var byID: [String: Int] = [:]
        for row in frames { byID["\(row.frame.bits),\(row.frame.idText)", default: 0] += 1 }
        lines += ["CAN ID counts:", "id_bits,can_id,count"]
        for key in byID.keys.sorted() { lines.append("\(key),\(byID[key, default: 0])") }
        lines.append("Raw CAN monitor adapter TX/RX:")
        lines.append(contentsOf: raw.map(\.line))
        return lines.joined(separator: "\n") + "\n"
    }
}
