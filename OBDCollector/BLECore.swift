import Combine
import CoreBluetooth
import Foundation

struct NearbyAdapter: Identifiable {
    let id: UUID
    let name: String
    let rssi: Int
    let matchesHint: Bool
}

/// All public operations and CoreBluetooth delegate callbacks use the main queue.
final class BLECore: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    private enum Phase {
        case idle, waitingForBluetooth, scanning, connecting, discovering, ready, subscribing, listening, disconnecting
    }
    private struct Channel {
        let receive: CBCharacteristic
        let transmit: CBCharacteristic
        let writeType: CBCharacteristicWriteType
    }

    @Published private(set) var status = "点「扫描」开始。"
    @Published private(set) var devices: [NearbyAdapter] = []
    @Published private(set) var services: [ServiceSpec] = []
    @Published private(set) var profile: CollectorProfile?
    @Published private(set) var capture = CaptureSession()
    @Published private var phase: Phase = .idle
    @Published private(set) var collectingCAN = false
    @Published private(set) var canFrameCount = 0

    private var manager: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var discovered: [UUID: CBPeripheral] = [:]
    private var cbServices: [CBService] = []
    private var remainingServices: Set<ObjectIdentifier> = []
    private var failedDiscovery = false
    private var channel: Channel?
    private var epoch: TimeInterval = 0
    private var timeout: DispatchWorkItem?
    private var timeoutKey = UUID()
    private var disconnectMessage = "已断开。"
    private var monitor: CANMonitor?
    private var disconnectAfterMonitor = false
    private var lastCountUpdate = 0

    var canScan: Bool { phase == .idle }
    var scanning: Bool { phase == .scanning || phase == .waitingForBluetooth }
    var canChooseDevice: Bool { (phase == .idle || phase == .scanning) && manager?.state == .poweredOn }
    var canDisconnect: Bool { peripheral != nil && phase != .disconnecting }
    var canSubscribe: Bool { phase == .ready && profile != nil }
    var canExport: Bool { !collectingCAN && (!services.isEmpty || !capture.chunks.isEmpty || monitor != nil) }
    var canStartCAN: Bool {
        phase == .listening && channel?.receive.isNotifying == true && channel?.writeType == .withResponse
            && capture.allows(.supportedPIDs) && (monitor == nil || monitor?.promptConfirmed == true)
    }
    var canStopCAN: Bool { collectingCAN && monitor?.stopRequested == false && monitor?.phase != .stopping }

    func canSend(_ probe: CaptureProbe) -> Bool {
        probe == .identify && monitor == nil && phase == .listening
            && channel?.receive.isNotifying == true && capture.allows(probe)
    }

    func scan() {
        guard canScan else { return }
        devices.removeAll()
        discovered.removeAll()
        phase = .waitingForBluetooth
        status = "等待蓝牙权限或状态。"
        armTimeout(12) { $0.stopScan(message: "蓝牙未就绪。开启蓝牙后再点扫描。") }
        if manager == nil { manager = CBCentralManager(delegate: self, queue: .main) }
        if let manager { updateState(manager) }
    }

    func stopScan() { stopScan(message: "扫描已停止。") }

    func connect(_ id: UUID) {
        guard canChooseDevice, let manager, let peer = discovered[id] else { return }
        if manager.isScanning { manager.stopScan() }
        clearTimeout()
        peripheral = peer
        peer.delegate = self
        services.removeAll()
        cbServices.removeAll()
        remainingServices.removeAll()
        failedDiscovery = false
        channel = nil
        profile = nil
        capture = CaptureSession()
        monitor = nil
        collectingCAN = false
        canFrameCount = 0
        lastCountUpdate = 0
        disconnectAfterMonitor = false
        epoch = ProcessInfo.processInfo.systemUptime
        phase = .connecting
        status = "正在连接适配器…"
        armTimeout(12) { $0.close(message: "连接超时，未重试。") }
        manager.connect(peer, options: nil)
    }

    func disconnect() {
        if monitor?.running == true {
            disconnectAfterMonitor = true
            stopCAN(.disconnect)
        } else {
            close(message: "已断开，可导出本次记录。")
        }
    }

    func leaveForeground() {
        if scanning { stopScan(message: "已退出前台，扫描停止。") }
        guard peripheral != nil else { return }
        if monitor?.phase == .listening, let peer = peripheral, peer.state == .connected,
           let channel, let bytes = monitor?.stop(.background, at: elapsed) {
            // Best effort only: the link is closed immediately on backgrounding.
            peer.writeValue(Data(bytes), for: channel.transmit, type: .withResponse)
        }
        monitor?.abort("left_foreground_prompt_unconfirmed")
        close(message: "已退出前台并断开。若适配器未停，请驻车后重新插拔。")
    }

    func subscribe() {
        guard canSubscribe, let peer = peripheral, peer.state == .connected, let profile,
              cbServices.indices.contains(profile.service),
              let chars = cbServices[profile.service].characteristics,
              chars.indices.contains(profile.receive), chars.indices.contains(profile.transmit) else { return }
        let receive = chars[profile.receive]
        let transmit = chars[profile.transmit]
        channel = Channel(receive: receive, transmit: transmit,
                          writeType: profile.acknowledgeWrite ? .withResponse : .withoutResponse)
        phase = .subscribing
        status = "正在启用接收…"
        armTimeout(8) { $0.close(message: "启用接收超时，未发送请求。") }
        peer.setNotifyValue(true, for: receive)
    }

    func send(_ probe: CaptureProbe) {
        guard canSend(probe), let peer = peripheral, let channel, peer.state == .connected else { return }
        if channel.writeType == .withoutResponse && !peer.canSendWriteWithoutResponse {
            status = "适配器写入繁忙。未发送；稍后手动再点。"
            return
        }
        guard let bytes = capture.begin(probe, acknowledgeWrite: channel.writeType == .withResponse, at: elapsed) else { return }
        status = "已提交 \(probe.rawValue)，等待完整回包…"
        armTimeout(6) { core in
            core.finish(core.capture.abort(), interrupted: "等待回包超时。可导出；需要手动重连后再读。")
        }
        peer.writeValue(Data(bytes), for: channel.transmit, type: channel.writeType)
    }

    func startCAN(_ bus: CANBus) {
        guard canStartCAN else { return }
        monitor = CANMonitor(bus: bus)
        canFrameCount = 0
        lastCountUpdate = elapsed
        disconnectAfterMonitor = false
        stepCAN { $0.start(at: $1) }
    }

    func stopCAN(_ reason: CANStop = .manual) {
        guard monitor?.running == true else { return }
        stepCAN { $0.stop(reason, at: $1) }
    }

    private func stepCAN(_ input: (inout CANMonitor, Int) -> [UInt8]?) {
        guard phase == .listening, monitor != nil else { return }
        let hadStop = monitor!.stopRequested
        let ms = elapsed
        let bytes = input(&monitor!, ms)
        guard let state = monitor else { return }
        if collectingCAN != state.running { collectingCAN = state.running }
        if canFrameCount != state.frames.count, ms - lastCountUpdate >= 200 || state.phase == .done {
            lastCountUpdate = ms
            canFrameCount = state.frames.count
        }
        if state.phase == .done {
            clearTimeout()
            let count = state.frames.count
            let message: String
            if state.endReason.hasPrefix("setup_rejected_") {
                let command = state.endReason.dropFirst("setup_rejected_".count)
                message = "适配器未确认 \(command)，未开始监听。请导出日志。"
            } else if state.bufferFull {
                message = "适配器报告缓冲区已满：已保留 \(count) 帧，可能丢帧。请导出。"
            } else if !state.promptConfirmed {
                message = "采集已中断，未确认适配器停机：保留 \(count) 帧。导出后可驻车重插适配器。"
            } else if count == 0 {
                message = "未收到可识别 CAN 帧。请导出日志；可能无广播或所选协议不匹配。"
            } else {
                message = "已结束，保留 \(count) 帧。请先导出，下一次采集会替换本次记录。"
            }
            if disconnectAfterMonitor || !state.promptConfirmed {
                disconnectAfterMonitor = false
                close(message: message)
            } else { status = message }
            return
        }
        guard let bytes else {
            if !hadStop && state.stopRequested {
                status = "等待蓝牙写入确认后停止…"
                armTimeout(2) { $0.failCAN("stop_write_ack_timeout") }
            }
            return
        }
        guard let peer = peripheral, peer.state == .connected, let channel,
              channel.receive.isNotifying, channel.writeType == .withResponse else {
            failCAN("can_link_lost")
            return
        }
        switch state.phase {
        case .setup:
            status = "正在确认静默监听设置…"
            armTimeout(4) { $0.failCAN("setup_timeout") }
        case .listening:
            status = "正在监听 CAN · 最长 10 秒"
            armTimeout(10) { $0.stopCAN(.duration) }
        case .stopping:
            status = "正在停止，等待适配器提示符…"
            armTimeout(2) { $0.failCAN("stop_prompt_timeout") }
        case .idle, .done: return
        }
        peer.writeValue(Data(bytes), for: channel.transmit, type: .withResponse)
    }

    private func failCAN(_ reason: String) {
        stepCAN { state, _ in state.abort(reason); return nil }
    }

    func report() -> String {
        let adapter = capture.report(services: services, profile: profile)
        if let monitor { return monitor.report() + "\n" + adapter }
        return adapter
    }

    private var elapsed: Int { max(0, Int((ProcessInfo.processInfo.systemUptime - epoch) * 1000)) }

    private func stopScan(message: String) {
        guard scanning else { return }
        clearTimeout()
        if manager?.isScanning == true { manager?.stopScan() }
        phase = .idle
        status = message
    }

    private func clearTimeout() {
        timeout?.cancel()
        timeout = nil
        timeoutKey = UUID()
    }

    private func armTimeout(_ seconds: TimeInterval, _ handler: @escaping (BLECore) -> Void) {
        clearTimeout()
        let key = timeoutKey
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.timeoutKey == key else { return }
            self.timeout = nil
            handler(self)
        }
        timeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func close(message: String) {
        guard let peer = peripheral, phase != .disconnecting else { return }
        _ = capture.abort()
        monitor?.abort("connection_closing_prompt_unconfirmed")
        collectingCAN = false
        canFrameCount = monitor?.frames.count ?? 0
        clearTimeout()
        disconnectMessage = message
        status = "正在断开…"
        phase = .disconnecting
        channel = nil
        if let manager, manager.state == .poweredOn, peer.state != .disconnected {
            manager.cancelPeripheralConnection(peer)
        } else {
            finishConnection(message)
        }
    }

    private func finishConnection(_ message: String) {
        _ = capture.abort()
        monitor?.abort("connection_lost_prompt_unconfirmed")
        collectingCAN = false
        canFrameCount = monitor?.frames.count ?? 0
        clearTimeout()
        peripheral?.delegate = nil
        peripheral = nil
        channel = nil
        cbServices.removeAll()
        remainingServices.removeAll()
        phase = .idle
        status = message
    }

    private func finish(_ outcome: CaptureOutcome?, interrupted: String = "读取中断。可导出后手动重连。") {
        guard let outcome else { return }
        clearTimeout()
        switch outcome {
        case .identified: status = "已识别适配器。选择 CAN 协议后手动开始采集。"
        case .unsupportedAdapter: status = "无法识别适配器版本。不会开始监听，可导出。"
        case .vehicleReply: status = "已收到完整回复。请导出原始记录。"
        case .interrupted: status = interrupted
        case .writeFailed: status = "蓝牙写入未确认。没有重试，可导出后手动重连。"
        case .limitExceeded: status = "达到采集上限，已停止；请保存已有记录。"
        }
    }

    private func updateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            guard phase == .waitingForBluetooth else { return }
            phase = .scanning
            status = "正在扫描附近蓝牙设备…"
            armTimeout(10) { $0.stopScan(message: "扫描结束。请点适配器名称。") }
            central.scanForPeripherals(withServices: nil, options: nil)
        case .unknown, .resetting:
            if phase != .waitingForBluetooth && phase != .idle { finishConnection("蓝牙状态变化，操作停止。") }
        case .poweredOff:
            finishConnection("蓝牙未开启。开启后手动扫描。")
        case .unauthorized:
            finishConnection("未授权使用蓝牙。请在设置中打开权限。")
        case .unsupported:
            finishConnection("此设备不支持所需的蓝牙功能。")
        @unknown default:
            finishConnection("蓝牙不可用。")
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central === manager else { return }
        updateState(central)
    }

    func centralManager(_ central: CBCentralManager, didDiscover peer: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard central === manager, phase == .scanning else { return }
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peer.name ?? "未命名设备"
        let lower = name.lowercased()
        let hint = lower.contains("ios-vlink") || lower.contains("vgate")
        guard discovered[peer.identifier] != nil || discovered.count < (hint ? 128 : 64) else { return }
        discovered[peer.identifier] = peer
        let row = NearbyAdapter(id: peer.identifier, name: name, rssi: RSSI.intValue, matchesHint: hint)
        if let pos = devices.firstIndex(where: { $0.id == row.id }) { devices[pos] = row }
        else { devices.append(row) }
        devices.sort {
            if $0.matchesHint != $1.matchesHint { return $0.matchesHint }
            if $0.rssi != $1.rssi { return $0.rssi > $1.rssi }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peer: CBPeripheral) {
        guard central === manager, peer === peripheral, phase == .connecting else { return }
        phase = .discovering
        status = "已连接，读取蓝牙服务…"
        armTimeout(12) { $0.close(message: "读取服务超时，保留已发现的项目。") }
        peer.discoverServices(nil)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peer: CBPeripheral, error: Error?) {
        guard central === manager, peer === peripheral else { return }
        finishConnection(phase == .disconnecting ? disconnectMessage : "连接失败。请检查适配器供电及其他诊断 App 是否已断开。")
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peer: CBPeripheral, error: Error?) {
        guard central === manager, peer === peripheral else { return }
        finishConnection(phase == .disconnecting ? disconnectMessage : "连接已断开。不会自动重连。")
    }

    func peripheral(_ peer: CBPeripheral, didDiscoverServices error: Error?) {
        guard peer === peripheral, phase == .discovering else { return }
        if error != nil { close(message: "读取蓝牙服务失败。未发送请求。"); return }
        cbServices = peer.services ?? []
        services = cbServices.map { ServiceSpec(uuid: $0.uuid.uuidString, characteristics: []) }
        remainingServices = Set(cbServices.map { ObjectIdentifier($0) })
        if remainingServices.isEmpty { discoveryComplete(); return }
        for service in cbServices { peer.discoverCharacteristics(nil, for: service) }
    }

    func peripheral(_ peer: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard peer === peripheral, phase == .discovering,
              let index = cbServices.firstIndex(where: { $0 === service }),
              remainingServices.remove(ObjectIdentifier(service)) != nil else { return }
        if error != nil { failedDiscovery = true }
        services[index] = ServiceSpec(uuid: service.uuid.uuidString,
                                      characteristics: (service.characteristics ?? []).map(Self.spec))
        if remainingServices.isEmpty { discoveryComplete() }
    }

    private func discoveryComplete() {
        clearTimeout()
        profile = failedDiscovery ? nil : CollectorProfile.match(services)
        phase = .ready
        status = profile == nil ? "只记录蓝牙结构：未确认 2S 读写特征，不发送请求。" : "发现 2S 读写特征。请点「启用接收」。"
    }

    func peripheral(_ peer: CBPeripheral, didUpdateNotificationStateFor char: CBCharacteristic, error: Error?) {
        guard peer === peripheral, let channel, char === channel.receive,
              phase == .subscribing || phase == .listening else { return }
        guard error == nil, char.isNotifying else { close(message: "接收未启用，未重试。"); return }
        if phase == .subscribing {
            clearTimeout()
            phase = .listening
            status = "接收已启用。请点「读取适配器版本」。"
        }
    }

    func peripheral(_ peer: CBPeripheral, didWriteValueFor char: CBCharacteristic, error: Error?) {
        guard peer === peripheral, phase == .listening, let channel, char === channel.transmit else { return }
        if monitor?.running == true { stepCAN { $0.wrote(error == nil, at: $1) } }
        else { finish(capture.writeCompleted(success: error == nil)) }
    }

    func peripheral(_ peer: CBPeripheral, didUpdateValueFor char: CBCharacteristic, error: Error?) {
        guard peer === peripheral, phase == .listening, let channel, char === channel.receive else { return }
        if monitor?.running == true {
            if error != nil { failCAN("ble_receive_failed"); return }
            if let data = char.value { stepCAN { $0.received(Array(data), at: $1) } }
            return
        }
        guard capture.waiting else { return }
        if error != nil { finish(capture.abort()); return }
        if let data = char.value { finish(capture.receive(Array(data), at: elapsed)) }
    }

    func peripheral(_ peer: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        guard peer === peripheral, !invalidatedServices.isEmpty else { return }
        close(message: "蓝牙服务变化。未重试，请手动重新连接。")
    }

    private static func spec(_ char: CBCharacteristic) -> CharacteristicSpec {
        let p = char.properties
        let known: [(String, CBCharacteristicProperties)] = [
            ("read", .read), ("write", .write), ("writeWithoutResponse", .writeWithoutResponse),
            ("notify", .notify), ("indicate", .indicate), ("broadcast", .broadcast),
            ("authenticatedSignedWrites", .authenticatedSignedWrites), ("extendedProperties", .extendedProperties),
            ("notifyEncryptionRequired", .notifyEncryptionRequired), ("indicateEncryptionRequired", .indicateEncryptionRequired),
        ]
        let label = known.filter { p.contains($0.1) }.map { $0.0 }.joined(separator: ", ")
        let flags = String(p.rawValue, radix: 16, uppercase: true)
        return CharacteristicSpec(uuid: char.uuid.uuidString, notifies: p.contains(.notify),
                                  indicates: p.contains(.indicate), writes: p.contains(.write),
                                  writesWithoutResponse: p.contains(.writeWithoutResponse),
                                  properties: "\(label.isEmpty ? "—" : label) [0x\(flags)]")
    }
}
