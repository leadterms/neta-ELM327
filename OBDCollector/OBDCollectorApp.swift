import SwiftUI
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
    @State private var bus = CANBus.standard500

    var body: some View {
        NavigationView {
            List {
                Section("状态") {
                    Text(core.status)
                    Text("驻车后操作。只监听 OBD 口可见的 CAN；不发车辆查询。")
                        .font(.footnote).foregroundColor(.secondary)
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
                                if device.matchesHint { Text("可能是 Vgate").font(.caption).foregroundColor(.secondary) }
                                Spacer()
                                if device.rssi != 127 { Text("\(device.rssi) dBm").font(.caption).foregroundColor(.secondary) }
                            }
                        }
                        .disabled(!core.canChooseDevice)
                    }
                }
                Section("2 · CAN 采集") {
                    Button("启用接收") { core.subscribe() }
                        .disabled(!core.canSubscribe)
                    Button("读取适配器版本（ATI）") { core.send(.identify) }
                        .disabled(!core.canSend(.identify))
                    Picker("协议", selection: $bus) {
                        ForEach(CANBus.allCases) { option in Text(option.label).tag(option) }
                    }
                    .disabled(core.collectingCAN)
                    Button(core.collectingCAN ? "停止采集" : "开始采集") {
                        if core.collectingCAN { core.stopCAN() } else { core.startCAN(bus) }
                    }
                    .disabled(core.collectingCAN ? !core.canStopCAN : !core.canStartCAN)
                    Text("已记录 \(core.canFrameCount) 帧 · 每次最多 10 秒")
                        .font(.footnote).foregroundColor(.secondary)
                    if !core.services.isEmpty && core.profile == nil {
                        Text("特征不匹配时，只导出蓝牙服务列表。")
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
                Section("3 · 导出") {
                    Button("导出采集文件") {
                        document = CaptureDocument(core.report())
                        exporting = true
                    }
                    .disabled(!core.canExport)
                    Text("含逐帧记录、按 ID 汇总和适配器原文；请勿公开分享车辆原始报文。")
                        .font(.footnote).foregroundColor(.secondary)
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
        .onChange(of: scenePhase) { phase in
            if phase == .background { core.leaveForeground() }
        }
    }
}
