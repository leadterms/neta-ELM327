import Foundation

private var checks = 0
private func expect(_ condition: @autoclosure () -> Bool, _ description: String) {
    checks += 1
    if !condition() {
        FileHandle.standardError.write(Data("FAIL: \(description)\n".utf8))
        exit(1)
    }
}

let shortRX = CharacteristicSpec(uuid: "2AF0", notifies: true, indicates: false, writes: false, writesWithoutResponse: false)
let longTX = CharacteristicSpec(uuid: "00002af1-0000-1000-8000-00805f9b34fb", notifies: false, indicates: false, writes: true, writesWithoutResponse: true)
let valid = ServiceSpec(uuid: "000018f0-0000-1000-8000-00805f9b34fb", characteristics: [shortRX, longTX])
let fallback = ServiceSpec(uuid: "1800", characteristics: [shortRX, longTX])
expect(CollectorProfile.match([fallback, valid]) == CollectorProfile(service: 1, receive: 0, transmit: 1, acknowledgeWrite: true), "match 2S short/base UUIDs and prefer acknowledged write")
expect(CollectorProfile.match([fallback]) == nil, "ignore writable characteristics in the wrong service")
expect(CollectorProfile.match([valid, valid]) == nil, "reject duplicate vendor service")
let unreadableRX = CharacteristicSpec(uuid: "2AF0", notifies: false, indicates: false, writes: false, writesWithoutResponse: false)
expect(CollectorProfile.match([ServiceSpec(uuid: "18F0", characteristics: [unreadableRX, longTX])]) == nil, "need notify or indicate on RX")
let onlyUnacknowledged = CharacteristicSpec(uuid: "2AF1", notifies: false, indicates: false, writes: false, writesWithoutResponse: true)
expect(CollectorProfile.match([ServiceSpec(uuid: "18F0", characteristics: [shortRX, onlyUnacknowledged])])?.acknowledgeWrite == false, "allow supported unacknowledged TX")

var session = CaptureSession()
expect(!session.allows(.supportedPIDs), "no vehicle request before adapter identification")
expect(session.receive(Array("unsolicited>".utf8), at: 1) == nil && session.chunks.isEmpty, "ignore unsolicited data")
expect(session.begin(.identify, acknowledgeWrite: true, at: 12) == Array("ATI\r".utf8), "send ASCII and a carriage return")
expect(session.begin(.identify, acknowledgeWrite: true, at: 13) == nil, "only one probe may be in flight")
expect(session.receive(Array("ATI\rELM".utf8), at: 20) == nil, "first fragment is not the response")
expect(session.receive(Array("327 v2.3\r>unsolicited".utf8), at: 26) == nil && session.waiting, "prompt alone is not enough for an acknowledged write")
expect(session.writeCompleted(success: true) == .identified, "both prompt and write acknowledgement complete ATI")
expect(session.chunks.last?.bytes == Array("327 v2.3\r>".utf8), "preserve receipt bytes only through the command prompt")
expect(session.allows(.supportedPIDs), "ATI identity unlocks read-only supported-PID request")
expect(session.begin(.supportedPIDs, acknowledgeWrite: false, at: 42) == Array("0100\r".utf8), "vehicle command has the fixed service and PID")
expect(session.receive(Array("41 00 BE".utf8), at: 47) == nil, "do not complete without the prompt")
expect(session.receive(Array(" 1F A8 13\r>".utf8), at: 54) == .vehicleReply, "a no-response write completes at the ELM prompt")
expect(session.chunks.count == 6, "keep separate TX/RX chunks")
let report = session.report(services: [valid], profile: CollectorProfile.match([valid]))
expect(report.contains("2AF0") && report.contains("54 ms RX") && report.contains("31 46"), "export properties, elapsed time, and raw hex")
expect(!report.contains("unsolicited"), "leave unrelated notifications out of export")

var unknown = CaptureSession()
_ = unknown.begin(.identify, acknowledgeWrite: false, at: 0)
expect(unknown.receive(Array("ATI\r?\r>".utf8), at: 1) == .unsupportedAdapter, "command echo or question mark is not identification")
expect(!unknown.allows(.supportedPIDs), "unidentified adapter cannot issue a vehicle request")
_ = unknown.begin(.identify, acknowledgeWrite: true, at: 2)
expect(unknown.writeCompleted(success: false) == .writeFailed, "failed BLE write aborts the probe")
expect(!unknown.allows(.identify), "an ambiguous write needs a fresh connection")

var timedOut = CaptureSession()
_ = timedOut.begin(.identify, acknowledgeWrite: true, at: 0)
expect(timedOut.writeCompleted(success: true) == nil, "an ack is not an ELM response")
expect(timedOut.abort() == .interrupted && !timedOut.waiting, "cancel or timeout clears the pending request")
expect(timedOut.receive(Array("ELM327 v2.3\r>".utf8), at: 2400) == nil && !timedOut.allows(.identify), "late notifications cannot unlock the link")

var large = CaptureSession()
_ = large.begin(.identify, acknowledgeWrite: false, at: 0)
expect(large.receive(Array(repeating: 0x41, count: 4097), at: 1) == .limitExceeded, "oversize reply is rejected")
expect(large.chunks.count == 1 && !large.allows(.identify), "oversize reply cannot consume unbounded storage")
print("Capture policy: \(checks) checks passed")
