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
expect(session.begin(.identify, acknowledgeWrite: true, at: 12) == Array("ATZ\r".utf8), "cold connection starts with the reference app's ATZ reset, not an ATI-only probe")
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
// Synthetic monitoring transcript; no vehicle data or identifiers from user captures.
func wire(_ text: String) -> [UInt8] { Array(text.utf8) }
let passiveSetup = ["ATM0", "ATCSM1", "ATTP6", "ATCFC0", "ATH1", "ATCAF0", "ATS1", "ATD1", "ATDPN"]
func startCAN(_ m: inout CANMonitor) {
    expect(m.start(at: 0) == wire("ATM0\r"), "manual start begins with volatile adapter setup")
    for (i, command) in passiveSetup.enumerated() {
        let reply = command == "ATDPN" ? "6" : "OK"
        expect(m.received(wire("\(command)\r\(reply)\r>"), at: i * 10 + 5) == nil,
               "configuration waits for BLE acknowledgement: \(command)")
        let next = i + 1 < passiveSetup.count ? passiveSetup[i + 1] : "ATMA"
        expect(m.wrote(true, at: i * 10 + 6) == wire(next + "\r"), "advance fixed listen-only setup: \(next)")
    }
}

var monitor = CANMonitor(bus: .standard500)
expect(monitor.received(wire("123 1 42\r"), at: 0) == nil && monitor.frames.isEmpty, "idle app captures nothing")
startCAN(&monitor)
expect(monitor.phase == .listening, "monitor only after complete setup and fixed-protocol confirmation")
expect(monitor.received(wire("ATMA\r123 3 0A "), at: 100) == nil && monitor.frames.isEmpty,
       "retain a CAN line split across Bluetooth chunks")
expect(monitor.received(wire("00 55\r123 3 0A 00 55\r18 DA 01 F1 2 00 7E\r"), at: 115) == nil,
       "monitoring never sends new commands in response to CAN frames")
expect(monitor.frames.count == 3, "keep consecutive duplicate and extended frames")
expect(monitor.frames[0].frame == CANFrame(bits: 11, id: 0x123, data: [0x0A, 0x00, 0x55]), "preserve DLC and zero byte")
expect(monitor.frames[2].frame == CANFrame(bits: 29, id: 0x18DA01F1, data: [0, 0x7E]), "reassemble spaced extended ID")
expect(monitor.frames[0].milliseconds == 115, "timestamp the receipt that completed the line")
_ = monitor.received(wire("F00 1 AA\r123 8 00\r1FFFFFFF 0\r"), at: 120)
expect(monitor.frames.count == 4 && monitor.unparsedLines == 2, "reject invalid IDs and incomplete DLC; accept length zero")
expect(monitor.stop(.manual, at: 125) == nil, "do not interrupt while start-write acknowledgement is pending")
expect(monitor.wrote(true, at: 130) == [0x20], "stop uses one space, never a carriage return that can replay a command")
expect(monitor.stop(.manual, at: 131) == nil, "send the stop character at most once")
expect(monitor.received(wire("STOPPED\r>"), at: 136) == nil && monitor.phase == .stopping,
       "wait for stop-write acknowledgement as well as prompt")
expect(monitor.wrote(true, at: 140) == nil && monitor.phase == .done && monitor.promptConfirmed, "stop returns to adapter prompt")
let canReport = monitor.report()
expect(canReport.contains("123,2") && canReport.contains("115,11,123,3,0A 00 55"), "export both full CAN rows and grouped counts")

var noSilent = CANMonitor(bus: .standard500)
expect(noSilent.start(at: 0) == wire("ATM0\r"), "require memory off before protocol selection")
_ = noSilent.wrote(true, at: 1)
expect(noSilent.received(wire("OK\r>"), at: 2) == wire("ATCSM1\r"), "require silent CAN confirmation")
_ = noSilent.wrote(true, at: 3)
expect(noSilent.received(wire("?\r>"), at: 4) == nil && noSilent.phase == .done, "never monitor if silent setup is unsupported")

var cap = CANMonitor(bus: .standard500, maxFrames: 1)
startCAN(&cap)
_ = cap.wrote(true, at: 100)
expect(cap.received(wire("123 1 01\r123 1 02\r"), at: 110) == [0x20], "capture frame limit interrupts once")
expect(cap.frames.count == 1, "never append beyond the configured frame limit")

print("Capture policy: \(checks) checks passed")
