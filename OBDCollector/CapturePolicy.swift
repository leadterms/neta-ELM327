import Foundation

struct CharacteristicSpec {
    let uuid: String
    let notifies: Bool
    let indicates: Bool
    let writes: Bool
    let writesWithoutResponse: Bool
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

    static func match(_ services: [ServiceSpec]) -> Self? { nil }
}

enum CaptureProbe: String { case identify = "ATI", supportedPIDs = "0100" }
enum CaptureOutcome: Equatable { case identified, unsupportedAdapter, vehicleReply, interrupted, writeFailed, limitExceeded }
struct CaptureChunk { let bytes: [UInt8] }

// RED baseline: the runnable contract deliberately has no capture behavior yet.
struct CaptureSession {
    private(set) var chunks: [CaptureChunk] = []
    var waiting: Bool { false }
    func allows(_ probe: CaptureProbe) -> Bool { false }
    mutating func begin(_ probe: CaptureProbe, acknowledgeWrite: Bool, at ms: Int) -> [UInt8]? { nil }
    mutating func receive(_ bytes: [UInt8], at ms: Int) -> CaptureOutcome? { nil }
    mutating func writeCompleted(success: Bool) -> CaptureOutcome? { nil }
    mutating func abort() -> CaptureOutcome? { nil }
    func report(services: [ServiceSpec], profile: CollectorProfile?) -> String { "" }
}
