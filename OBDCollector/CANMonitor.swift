import Foundation

enum CANBus: Int, CaseIterable, Identifiable {
    case standard500 = 6, extended500, standard250, extended250
    var id: Int { rawValue }
}
enum CANStop: String { case manual, duration, capacity, background, disconnect }
struct CANFrame: Hashable {
    let bits: Int
    let id: UInt32
    let data: [UInt8]
}
struct CANRow {
    let milliseconds: Int
    let frame: CANFrame
}

// Buildable baseline for the RED functional test; no monitoring behavior.
struct CANMonitor {
    enum Phase: String { case idle, setup, listening, stopping, done }
    let bus: CANBus
    private(set) var phase: Phase = .idle
    private(set) var frames: [CANRow] = []
    private(set) var unparsedLines = 0
    private(set) var promptConfirmed = false
    init(bus: CANBus, maxFrames: Int = 2048) { self.bus = bus }
    mutating func start(at ms: Int) -> [UInt8]? { nil }
    mutating func received(_ bytes: [UInt8], at ms: Int) -> [UInt8]? { nil }
    mutating func wrote(_ ok: Bool, at ms: Int) -> [UInt8]? { nil }
    mutating func stop(_ why: CANStop, at ms: Int) -> [UInt8]? { nil }
    func report() -> String { "" }
}
