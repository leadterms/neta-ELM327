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

// Synthetic adapter replies only. This exercises the same state machine as the app.
func startSession(_ session: inout CaptureSession, _ choice: ELMProtocolChoice,
                  acknowledge: Bool = true) {
    expect(session.begin(choice, acknowledgeWrite: acknowledge, at: 10) == wire("ATZ\r"),
           "cold connection starts with the reference app's ATZ reset, not an ATI-only probe")
    expect(session.begin(choice, acknowledgeWrite: acknowledge, at: 11) == nil, "no overlapping reset")
    expect(session.receive(wire("ATZ\rELM"), at: 12) == nil, "wait for the rest of the reset banner")
    let output = session.receive(wire("327 v2.3\r\r>"), at: 14)
    if acknowledge {
        expect(output == nil && session.waiting, "prompt before Bluetooth ack must not advance")
        expect(session.writeCompleted(success: true, at: 15) == wire("ATE0\r"), "advance on banner, prompt and ack")
    } else { expect(output == wire("ATE0\r"), "notification advances a no-response write") }
    let protocolCommand = choice == .automatic ? "ATSP0" : "ATTP\(choice.rawValue)"
    let expected = ["ATH1", "ATM0", "ATS0", protocolCommand, "0100"]
    for (i, next) in expected.enumerated() {
        if acknowledge { expect(session.writeCompleted(success: true, at: 20+i*4) == nil, "write ack is not ELM OK") }
        expect(session.receive(wire("OK\r>"), at: 21+i*4) == wire(next + "\r"), "command order: \(next)")
    }
}

var session = CaptureSession()
expect(session.receive(wire("ELM327 v2.3\r>"), at: 0) == nil && session.chunks.isEmpty, "no action or recording before the user's start")
startSession(&session, .automatic)
expect(session.writeCompleted(success: true, at: 44) == nil, "mask waits for a real reply")
expect(session.receive(wire("SEARCHING...\r7E80641000008"), at: 45) == nil, "search and a partial CAN reply are not complete")
expect(session.receive(wire("000000\r>"), at: 48) == wire("ATDPN\r"), "find the actual protocol after the read-only probe")
expect(session.masks == [0x00080000], "parse exact positive payload with 11-bit header and single-frame length")
_ = session.writeCompleted(success: true, at: 50)
expect(session.receive(wire("A6\r>"), at: 51) == wire("010D\r"), "sample speed once only when advertised on a verified CAN protocol")
_ = session.writeCompleted(success: true, at: 52)
expect(session.receive(wire("7E8 03 41 0D 2A 00 00 00 00\r>"), at: 55) == nil && !session.waiting,
       "a single real-value reply ends the explicit session")
expect(session.bus == .standard500 && session.speedsKmh == [42], "use the reported bus and preserve sample value")
let report = session.report(services: [valid], profile: CollectorProfile.match([valid]))
expect(report.contains("2AF0") && report.contains("55 ms RX") && report.contains("ATZ") && report.contains("42 km/h"),
       "export BLE properties, per-command results and raw data")

var zero = CaptureSession()
startSession(&zero, .extended500, acknowledge: false)
expect(zero.receive(wire("0: 62 F1 80 41 00 12\r41 00 00 00 00 00\r>"), at: 43) == wire("ATDPN\r"), "retain unrelated UDS without calling it a bitmap")
expect(zero.receive(wire("7\r>"), at: 46) == nil && zero.state == .zeroBitmap, "zero bitmap is not live data and triggers no further vehicle requests")
expect(zero.bus == .extended500 && zero.speedsKmh.isEmpty && zero.masks == [0], "capture the zero bitmap exactly and keep the detected protocol separate")

var unrelated = CaptureSession()
startSession(&unrelated, .automatic, acknowledge: false)
expect(unrelated.receive(wire("0: 62 F1 99 41 00 01\r12 41 00 00 08 00 00\rNO DATA\r>"), at: 43) == wire("ATDPN\r"), "only a complete exact positive payload counts")
expect(unrelated.receive(wire("A0\r>"), at: 45) == nil && unrelated.state == .noStandardReply && unrelated.bus == nil, "no invented protocol or standard data")

var mismatch = CaptureSession()
startSession(&mismatch, .standard500, acknowledge: false)
_ = mismatch.receive(wire("18 DA F1 10 06 41 00 00 08 00 00\r>"), at: 44)
expect(mismatch.receive(wire("7\r>"), at: 46) == nil && mismatch.state == .protocolUnconfirmed && mismatch.bus == nil,
       "fixed protocol mismatch cannot sample or unlock the passive monitor")

var rejected = CaptureSession()
_ = rejected.begin(.automatic, acknowledgeWrite: false, at: 0)
expect(rejected.receive(wire("ATZ\r?\r>"), at: 1) == nil && rejected.state == .adapterRejected,
       "echo and prompt do not prove reset succeeded")
expect(rejected.failureCommand == "ATZ" && rejected.bus == nil, "report precisely which stage failed")

var timedOut = CaptureSession()
_ = timedOut.begin(.automatic, acknowledgeWrite: true, at: 0)
expect(timedOut.timeoutSeconds == 6, "reset uses the reference app's six-second timeout")
expect(timedOut.writeCompleted(success: true, at: 1) == nil, "a BLE ack does not prove ELM woke")
timedOut.abort(.timedOut)
expect(timedOut.state == .timedOut && timedOut.failureCommand == "ATZ" && !timedOut.canBegin, "an uncertain reset timeout cannot silently retry")
expect(timedOut.receive(wire("ELM327 v2.3\r>"), at: 6001) == nil && timedOut.bus == nil, "late banner cannot unlock the restarted link")

var failedWrite = CaptureSession()
_ = failedWrite.begin(.automatic, acknowledgeWrite: true, at: 0)
expect(failedWrite.writeCompleted(success: false, at: 1) == nil && failedWrite.state == .writeFailed && !failedWrite.canBegin,
       "one rejected write ends the request without fallback or automatic retry")

var large = CaptureSession()
_ = large.begin(.automatic, acknowledgeWrite: false, at: 0)
expect(large.receive(Array(repeating: 0x41, count: 8193), at: 1) == nil && large.state == .limitExceeded,
       "stop on oversize reply instead of accepting a partial transcript as a reply")
expect(large.chunks.last?.bytes.count == 8192 && !large.canBegin, "preserve diagnostic prefix within a hard byte bound")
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
expect(CANMonitor.listeningDurationSeconds == 600, "a session can run for ten whole minutes")
expect(CANMonitor.maxFrameLimit == 65536 && CANMonitor.maxRawBytes == 4 * 1024 * 1024
       && CANMonitor.maxRawChunks == 65536, "limits survive the long session without unbounded growth")

// The ELM327's internal 256-byte UART buffer fills under a busy CAN bus, prints
// BUFFER FULL and drops back to the prompt. The capture must keep going: re-issue
// ATMA (the adapter's CAN settings persist) a bounded number of times instead of
// ending after the first burst. This is the "only data after the first wave" fix.
var overflow = CANMonitor(bus: .standard500)
startCAN(&overflow)
_ = overflow.wrote(true, at: 100)
expect(overflow.received(wire("123 1 01\r"), at: 105) == nil && overflow.frames.count == 1, "capture before the overflow")
expect(overflow.received(wire("BUFFER FULL\r>"), at: 110) == wire("ATMA\r"), "buffer full auto-resumes monitoring instead of ending the capture")
expect(overflow.phase == .listening && overflow.resumeCount == 1, "monitoring continues after a buffer-full resume")
_ = overflow.wrote(true, at: 111)
expect(overflow.received(wire("456 2 0A 0B\r"), at: 120) == nil && overflow.frames.count == 2, "frames after the resume are retained too")
expect(overflow.stop(.manual, at: 125) == wire(" "), "a manual stop still wins after resumes")
expect(overflow.wrote(true, at: 130) == nil, "acknowledge the stop character")
expect(overflow.received(wire("STOPPED\r>"), at: 135) == nil && overflow.phase == .done && overflow.promptConfirmed, "stopping after a resume returns to the adapter prompt")
expect(overflow.report().contains("auto-resumes: 1") && overflow.report().contains("BUFFER FULL"), "export records the buffer-full event and its resume")

// A stop requested while a buffer-full is pending must not be resumed.
var stopped = CANMonitor(bus: .standard500)
startCAN(&stopped)
_ = stopped.wrote(true, at: 200)
_ = stopped.received(wire("123 1 01\r"), at: 205)
expect(stopped.stop(.duration, at: 210) == wire(" "), "duration stop sends the stop character, not an ATMA resume")
expect(stopped.wrote(true, at: 211) == nil, "acknowledge the stop character")
expect(stopped.received(wire("BUFFER FULL\r>"), at: 215) == nil, "no ATMA resume once a stop is pending")
expect(stopped.phase == .done && stopped.resumeCount == 0 && stopped.promptConfirmed, "a late buffer-full cannot restart a stopping monitor")
var long = CANMonitor(bus: .standard500)
startCAN(&long)
_ = long.wrote(true, at: 200)
let stream = "123 8 " + ("00 11 22 33 44 55 66 77 ") + "\r"
expect(long.received(wire(stream), at: 210) == nil && long.frames.count == 1, "long session accepts the bus stream")
expect(long.received(wire(String(repeating: "123 8 00 11 22 33 44 55 66 77\r", count: 500)), at: 215) == nil,
       "continue recording while the session is within its limits")
expect(long.stop(.duration, at: 1200) == wire(" ") && long.stopRequested, "the ten-minute stop request is accepted while listening")

// A custom capture window is honored and written to the export.
var timed = CANMonitor(bus: .standard500, listeningDuration: 120)
expect(timed.requestedDuration == 120, "the monitor records the requested capture window")
startCAN(&timed)
_ = timed.wrote(true, at: 300)
_ = timed.received(wire("123 1 01\r"), at: 305)
let timedReport = timed.report()
expect(timedReport.contains("Requested duration: 120s"), "export records the requested duration")
expect(timedReport.contains("Listening window:") && timedReport.contains("auto-resumes:"), "export records the listening window and resume count")
expect(CANMonitor(bus: .standard500).requestedDuration == 600, "the default window is still ten minutes")

// UDS DID reader: enables CAN flow control, then reads one DID per prompt.
// Multi-frame fixtures use synthetic identifier strings, never vehicle data.
// Each DID reply is one or more raw ISO-TP CAN frames (First + Consecutive),
// which the reader reassembles before classifying as value / NRC / no data.
var uds = UdsDidReader(bus: .standard500, dids: UdsDid.evProbe)
expect(uds.received(wire("OK\r>"), at: 0) == nil && uds.outcomes.isEmpty, "UDS reader captures nothing before start")
expect(uds.start(at: 1) == wire("ATCFC1\r"), "UDS read enables CAN flow control before any DID")
expect(uds.wrote(true, at: 2) == nil, "wait for the flow-control reply")
expect(uds.received(wire("ATCFC1\rOK\r>"), at: 3) == wire("22F190\r"), "flow control confirmed then read the first DID")
expect(uds.wrote(true, at: 4) == nil, "acknowledge the first DID request")
expect(uds.received(wire("7EA101462F190544553\r7EA21544652414D4530\r7EA2230303030303031\r>"), at: 5) == wire("221E4B\r"), "reassemble a multi-frame DID and advance")
expect(uds.wrote(true, at: 6) == nil, "acknowledge the second DID request")
expect(uds.received(wire("7EA037F2231\r>"), at: 7) == wire("221E88\r"), "record a single-frame negative response and keep reading")
expect(uds.wrote(true, at: 8) == nil, "acknowledge the third DID request")
expect(uds.received(wire("NO DATA\r>"), at: 9) == wire("22F18C\r"), "no data is recorded and reading continues")
expect(uds.wrote(true, at: 10) == nil, "acknowledge the fourth DID request")
expect(uds.received(wire("7EA100E62F18C53414D\r7EA21504C4530303030\r7EA2231000000000000\r>"), at: 11) == nil && uds.phase == .done && uds.promptConfirmed, "the last multi-frame DID ends the read")
expect(uds.outcomes[0].outcome == .value([0x54, 0x45, 0x53, 0x54, 0x46, 0x52, 0x41, 0x4D, 0x45, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x31]), "reassemble the 0xF190 value across three CAN frames")
expect(uds.outcomes[1].outcome == .nrc(0x31), "preserve the 0x31 negative response")
expect(uds.outcomes[2].outcome == .noData, "mark the DID that returned no data")
expect(uds.outcomes[3].outcome == .value([0x53, 0x41, 0x4D, 0x50, 0x4C, 0x45, 0x30, 0x30, 0x30, 0x30, 0x31]), "reassemble the 0xF18C value, capped at the declared length")
let udsReport = uds.report()
expect(udsReport.contains("NRC incorrectMessageDataNotAllowed (0x31)") && udsReport.contains("no data") && udsReport.contains("ATCFC1"), "export DID results, NRCs and the raw exchange")
expect(udsReport.contains("= \"TESTFRAME00000001\""), "render a VIN/serial-style value as readable ASCII")

print("Capture policy: \(checks) checks passed")
