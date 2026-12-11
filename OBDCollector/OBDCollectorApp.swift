import SwiftUI
import UIKit
import UniformTypeIdentifiers

@main
struct OBDCollectorApp: App {
    var body: some Scene { WindowGroup { CollectorView() } }
}

private struct CaptureDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.plainText] }
    let text: String

    init(_ text: String) { self.text = text }
    init(configuration: ReadConfiguration) throws {
        self.text = String(decoding: configuration.file.regularFileContents ?? Data(), as: UTF8.self)
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}

private struct CollectorView: View {
    @StateObject private var core = BLECore()
    @Environment(\.scenePhase) private var scenePhase
    @State private var document = CaptureDocument("")
    @State private var exporting = false
    @State private var exportFailed = false
    @State private var choice = ELMProtocolChoice.automatic

    var body: some View {
        NavigationView {
            List {
                Section("状态") {
                    Text(core.status)
                }
                Section("1 · 连接适配器") {
                    Button(core.scanning ? "停止扫描" : "扫描") {
                        if core.scanning { core.stopScan() } else { core.scan() }
                    }
                    .disabled(!core.scanning && !core.canScan)
                    if core.canDisconnect { Button("断开连接", role: .destructive) { core.disconnect() } }
                    ForEach(core.devices) { device in
                        Button {
                            core.connect(device.id)
                        } label: {
                            HStack {
                                Text(device.name)
                                Spacer()
                                if device.rssi != 127 { Text("\(device.rssi) dBm").font(.caption).foregroundColor(.secondary) }
                            }
                        }
                        .disabled(!core.canChooseDevice)
                    }
                }
                Section("2 · 初始化并读车") {
                    Picker("车端协议", selection: $choice) {
                        ForEach(ELMProtocolChoice.allCases) { option in Text(option.label).tag(option) }
                    }
                    .disabled(!core.canInitializeELM)
                    Button("初始化 ELM327 并读取") { core.startELM(choice) }
                        .disabled(!core.canInitializeELM)
                    if let version = core.capture.adapterVersion { Text("适配器：\(version)") }
                    if let bus = core.capture.bus { Text("适配器报告：\(bus.label)") }
                    if let speed = core.capture.speedsKmh.first { Text("标准车速样本：\(speed) km/h") }
                    if let step = core.capture.failureCommand { Text("未确认步骤：\(step)").font(.footnote) }
                }
                if core.canDisconnect {
                    Section("读取 UDS 数据项") {
                        Button(core.canStopUDS ? "停止 UDS 读取" : "读取 UDS 数据项") {
                            if core.canStopUDS { core.stopUDS() } else { core.startUDS() }
                        }
                        .disabled(!core.canStartUDS && !core.canStopUDS)
                        if !core.udsValues.isEmpty {
                            ForEach(core.udsValues, id: \.self) { line in
                                Text(line).font(.caption).textSelection(.enabled)
                            }
                        } else {
                            Text("初始化完成后点按：开启 CAN 流控，逐项读取 0x22 数据标识符。")
                                .font(.footnote).foregroundColor(.secondary)
                        }
                    }
                }
                Section("3 · 静默监听") {
                    Picker("采集时长", selection: $core.monitorDuration) {
                        ForEach(BLECore.monitorDurationOptions, id: \.self) { seconds in
                            Text("\(seconds / 60) 分钟").tag(seconds)
                        }
                    }
                    .disabled(core.collectingCAN)
                    Button(core.collectingCAN ? "停止监听" : "开始监听") {
                        if core.collectingCAN { core.stopCAN() } else { core.startCAN() }
                    }
                    .disabled(core.collectingCAN ? !core.canStopCAN : !core.canStartCAN)
                    Text("已记录 \(core.canFrameCount) 帧 · 最长 \(core.monitorDuration / 60) 分钟（65,536 帧 / 4 MiB 上限）")
                        .font(.footnote).foregroundColor(.secondary)
                    if core.collectingCAN {
                        Text("监听时屏幕保持常亮。手动锁屏或切到其他应用会停止采集。")
                            .font(.footnote).foregroundColor(.secondary)
                    }
                }
                if !core.services.isEmpty {
                    Section("蓝牙服务与特征") {
                        ForEach(Array(core.services.enumerated()), id: \.offset) { indexed in
                            let service = indexed.element
                            DisclosureGroup(service.uuid) {
                                ForEach(Array(service.characteristics.enumerated()), id: \.offset) { item in
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(item.element.uuid).font(.system(.caption, design: .monospaced))
                                        Text(item.element.summary).font(.caption2).foregroundColor(.secondary)
                                    }
                                }
                                if service.characteristics.isEmpty { Text("未发现特征").font(.caption) }
                            }
                        }
                    }
                }
                if !core.capture.chunks.isEmpty {
                    Section("原始收发 · \(core.capture.chunks.count) 段") {
                        ForEach(core.capture.chunks.suffix(16).reversed()) { chunk in
                            VStack(alignment: .leading, spacing: 4) {
                                Text("\(chunk.milliseconds) ms · \(chunk.direction.rawValue) · \(chunk.bytes.count) 字节").font(.caption2)
                                Text(String(chunk.ascii.prefix(140)))
                                    .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                            }
                        }
                    }
                }
                Section("4 · 导出") {
                    Button("导出采集文件") {
                        document = CaptureDocument(core.report())
                        exporting = true
                    }
.disabled(!core.canExport)
                }
            }
            .navigationTitle("CAN 采集")
            .fileExporter(isPresented: $exporting, document: document, contentType: .plainText,
                          defaultFilename: "can_capture") { result in
                if case .failure = result { exportFailed = true }
            }
            .alert("无法导出记录", isPresented: $exportFailed) { Button("好", role: .cancel) {} }
        }
        .navigationViewStyle(.stack)
        .onChange(of: scenePhase == .active && core.collectingCAN) { keepAwake in
            UIApplication.shared.isIdleTimerDisabled = keepAwake
        }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
        .onChange(of: scenePhase) { phase in
            if phase == .background { core.leaveForeground() }
        }
    }
}
