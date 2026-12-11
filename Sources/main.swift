import AppKit
import ServiceManagement
import SwiftUI

private enum ReadState: Equatable {
    case loading, disconnected, unavailable
    case connected(DockSnapshot)

    var dock: DockSnapshot? {
        if case .connected(let dock) = self { return dock }
        return nil
    }

    var title: String {
        switch self {
        case .loading: "读取中"
        case .disconnected: "未连接"
        case .unavailable: "读取失败"
        case .connected: "已连接"
        }
    }
}

@MainActor
private final class DockMenu: NSObject, NSApplicationDelegate, NSPopoverDelegate, ObservableObject {
    @Published private(set) var state = ReadState.loading
    @Published private(set) var loginStatus = SMAppService.Status.notRegistered
    @Published var loginError: String?
    @Published private(set) var controls: [Data: MonitorControls] = [:]
    @Published private(set) var probingDisplays = false
    @Published private(set) var controlFailures: Set<Data> = []
    @Published private(set) var panelHeightLimit: CGFloat = 650
    @Published var showSettings = false

    static let managerURL = URL(fileURLWithPath: "/Applications/AnkerDockManager.app")

    private let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let popover = NSPopover()
    private let worker = DispatchQueue(label: "dock.snapshot", qos: .utility)
    private let ddcWorker = DispatchQueue(label: "dock.ddc", qos: .userInitiated)
    private var refreshing = false
    private var probeGeneration = 0
    private var probeInFlight = false
    private var pendingBrightness: [Data: Task<Void, Never>] = [:]
    private var previousApplication: NSRunningApplication?
    private var outsideClickMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        popover.behavior = .transient
        popover.delegate = self
        popover.contentViewController = NSHostingController(rootView: DockPanel(model: self))
        status.button?.target = self
        status.button?.action = #selector(togglePanel)
        status.button?.setAccessibilityLabel("Anker 坞站")
        updateIcon()
        refresh()

        let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        timer.tolerance = 15
        RunLoop.main.add(timer, forMode: .common)
        NotificationCenter.default.addObserver(self, selector: #selector(refresh),
                                                name: NSApplication.didChangeScreenParametersNotification,
                                                object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(refresh),
                                                            name: NSWorkspace.didWakeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(windowDidResize),
                                                name: NSWindow.didResizeNotification, object: nil)
    }

    func popoverDidShow(_ notification: Notification) {
        alignPopover()
        popover.contentViewController?.view.window?.makeKey()
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown,
                                                                           .otherMouseDown]) { [weak self] _ in
            guard let self, self.popover.isShown else { return }
            // The clicked application should receive focus instead of the previously active one.
            self.previousApplication = nil
            self.popover.performClose(nil)
        }
    }

    func popoverDidClose(_ notification: Notification) {
        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
            self.outsideClickMonitor = nil
        }
        let previous = previousApplication
        previousApplication = nil
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.popover.isShown, let previous, !previous.isTerminated,
                  NSWorkspace.shared.frontmostApplication == NSRunningApplication.current else { return }
            NSApp.yieldActivation(to: previous)
            previous.activate(options: [])
        }
    }

    @objc private func windowDidResize(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              window === popover.contentViewController?.view.window else { return }
        DispatchQueue.main.async { [weak self] in self?.alignPopover() }
    }

    private func alignPopover() {
        guard popover.isShown, let button = status.button, let anchor = button.window,
              let window = popover.contentViewController?.view.window else { return }
        let screenRect = anchor.convertToScreen(button.convert(button.bounds, to: nil))
        let top = screenRect.minY
        if abs(window.frame.maxY - top) > 1 {
            window.setFrameTopLeftPoint(NSPoint(x: window.frame.minX, y: top))
        }
    }

    @objc private func togglePanel() {
        guard let button = status.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            let frontmost = NSWorkspace.shared.frontmostApplication
            previousApplication = frontmost == NSRunningApplication.current ? nil : frontmost
            showSettings = false
            loginStatus = SMAppService.mainApp.status
            if let screen = button.window?.screen ?? NSScreen.main {
                panelHeightLimit = max(160, screen.visibleFrame.height - 32)
            }
            if let controller = popover.contentViewController as? NSHostingController<DockPanel> {
                let naturalSize = controller.sizeThatFits(in: NSSize(width: 354, height: panelHeightLimit))
                popover.contentSize = NSSize(width: 354, height: min(panelHeightLimit, max(100, naturalSize.height)))
            }
            NSApp.activate()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
            refresh()
            probeDisplays()
        }
    }

    @objc private func refresh() {
        guard !refreshing else { return }
        refreshing = true
        let previous = state.dock
        worker.async { [weak self] in
            let result: ReadState
            do {
                result = try DockSnapshot.read(previous: previous).map(ReadState.connected) ?? .disconnected
            } catch {
                result = .unavailable
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.refreshing = false
                guard self.state != result else { return }
                let topologyChanged = self.state.dock?.displays != result.dock?.displays
                self.state = result
                self.updateIcon()
                if topologyChanged, self.popover.isShown { self.probeDisplays() }
            }
        }
    }

    private func probeDisplays() {
        let displays = state.dock?.displays ?? []
        guard !displays.isEmpty else {
            probeGeneration += 1
            probingDisplays = false
            controls = [:]
            return
        }
        guard !probeInFlight else { return }
        probeInFlight = true
        probingDisplays = true
        probeGeneration += 1
        let generation = probeGeneration
        let previous = controls
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, self.probeGeneration == generation else { return }
            self.probingDisplays = false
        }
        ddcWorker.async { [weak self] in
            var results: [Data: MonitorControls] = [:]
            for display in displays {
                guard let edid = display.edid else { continue }
                let cached = previous[edid]?.availableInputs ?? MonitorInputCache.read(edid)
                if let value = MonitorDDC.read(display, knownInputs: cached, queryCapabilities: false) {
                    results[edid] = value
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.probeGeneration == generation else { return }
                        if self.pendingBrightness[edid] == nil { self.controls[edid] = value }
                    }
                }
            }
            let values = results
            DispatchQueue.main.async { [weak self] in
                guard let self, self.probeGeneration == generation else { return }
                for display in displays {
                    guard let edid = display.edid, values[edid] == nil, self.pendingBrightness[edid] == nil
                    else { continue }
                    self.controls.removeValue(forKey: edid)
                }
                self.controlFailures = []
                self.probingDisplays = false
                for display in displays {
                    guard let edid = display.edid, values[edid]?.input != nil else { continue }
                    self.refreshCapabilities(display, edid: edid, generation: generation, attempt: 0)
                }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.probeInFlight = false
                if self.popover.isShown, self.state.dock?.displays ?? [] != displays { self.probeDisplays() }
            }
        }
    }

    private func refreshCapabilities(_ display: DockDisplay, edid: Data, generation: Int, attempt: Int) {
        let delays = [0.0, 0.25, 0.75]
        guard popover.isShown, probeGeneration == generation, attempt < delays.count else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + delays[attempt]) { [weak self] in
            guard let self, self.popover.isShown, self.probeGeneration == generation else { return }
            self.ddcWorker.async { [weak self] in
                let inputs = MonitorDDC.capabilities(display)
                if let inputs { MonitorInputCache.save(inputs, for: edid) }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.probeGeneration == generation else { return }
                    if let inputs {
                        self.controls[edid]?.availableInputs = inputs
                    } else {
                        self.refreshCapabilities(display, edid: edid, generation: generation, attempt: attempt + 1)
                    }
                }
            }
        }
    }

    func scheduleBrightness(_ value: Int, on display: DockDisplay) {
        guard let edid = display.edid, controls[edid]?.brightness != value else { return }
        controls[edid]?.brightness = value
        pendingBrightness[edid]?.cancel()
        pendingBrightness[edid] = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(180))
            guard let self, !Task.isCancelled else { return }
            self.pendingBrightness[edid] = nil
            self.performControl(on: display) { MonitorDDC.setBrightness(value, on: display) }
        }
    }

    func switchInput(_ input: MonitorInput, on display: DockDisplay) {
        performControl(on: display) { MonitorDDC.setInput(input, on: display) }
    }

    private func performControl(on display: DockDisplay, operation: @escaping () -> Bool) {
        guard let edid = display.edid, state.dock?.displays?.contains(display) == true else { return }
        ddcWorker.async { [weak self] in
            let success = operation()
            let actual = success ? nil : MonitorDDC.read(display)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.state.dock?.displays?.contains(display) == true else { return }
                if success {
                    self.controlFailures.remove(edid)
                } else {
                    self.controlFailures.insert(edid)
                    if self.pendingBrightness[edid] == nil, let actual {
                        var refreshed = actual
                        refreshed.availableInputs = actual.availableInputs ?? self.controls[edid]?.availableInputs
                        self.controls[edid] = refreshed
                    }
                }
            }
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            loginError = nil
        } catch {
            loginError = error.localizedDescription
        }
        loginStatus = SMAppService.mainApp.status
    }

    private func updateIcon() {
        let connected = state.dock != nil
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
            NSColor.black.setStroke()
            let body = NSBezierPath(roundedRect: NSRect(x: 1.5, y: 5, width: 15, height: 8),
                                    xRadius: 2, yRadius: 2)
            body.lineWidth = 1.3
            body.stroke()
            NSColor.black.setFill()
            for x in [4.0, 8.0, 12.0] {
                NSBezierPath(roundedRect: NSRect(x: x, y: 8.2, width: 2, height: 1.6),
                             xRadius: 0.5, yRadius: 0.5).fill()
            }
            if !connected {
                let slash = NSBezierPath()
                slash.move(to: NSPoint(x: 2, y: 16))
                slash.line(to: NSPoint(x: 16, y: 2))
                slash.lineWidth = 1.5
                slash.stroke()
            }
            return true
        }
        image.isTemplate = true
        status.button?.image = image
        status.button?.toolTip = "Anker 坞站 · " + state.title
    }
}

private struct ActivePanelMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .popover
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

private struct DockPanel: View {
    @ObservedObject var model: DockMenu
    @State private var copiedSerial: String?
    @State private var requestedInput: (DockDisplay, MonitorInput)?
    @State private var detailsHeight: CGFloat = 0
    @State private var settingsHeight: CGFloat = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            let maxHeight = max(57, model.panelHeightLimit - 70 - (model.showSettings ? settingsHeight : 0))
            ScrollView {
                details.fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 8)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { detailsHeight = $0 }
            }
            .scrollDisabled(detailsHeight <= maxHeight)
            .scrollIndicators(detailsHeight <= maxHeight ? .hidden : .automatic)
            .frame(height: min(maxHeight, max(57, ceil(detailsHeight))))
            if model.showSettings {
                settings
                    .padding(.bottom, 8)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { settingsHeight = $0 }
            }
            footer
                .padding(.top, 6)
        }
        .padding(16)
        .frame(width: 354)
        .fixedSize(horizontal: true, vertical: true)
        .background(ActivePanelMaterial())
        .environment(\.appearsActive, true)
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if let dock = model.state.dock {
                facts(dock)
                displayCard(dock.displays)
                usbCard(dock.usbDevices)
            }
        }
    }

    private var settings: some View {
        card("设置", symbol: "gearshape") {
            HStack {
                Text("开机自启").accessibilityHidden(true)
                Spacer()
                Toggle("开机自启", isOn: Binding(
                    get: { model.loginStatus == .enabled || model.loginStatus == .requiresApproval },
                    set: model.setLaunchAtLogin
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .contextMenu {
                    if model.loginStatus == .requiresApproval {
                        Button("打开系统登录项设置") { SMAppService.openSystemSettingsLoginItems() }
                    }
                }
            }
        }
        .alert("无法更改开机自启", isPresented: Binding(
            get: { model.loginError != nil },
            set: { if !$0 { model.loginError = nil } }
        )) {
            Button("好", role: .cancel) {}
        } message: {
            Text(model.loginError ?? "")
        }
    }

    private var header: some View {
        HStack(spacing: 11) {
            Image(systemName: "macmini")
                .font(.system(size: 25, weight: .medium))
                .frame(width: 49, height: 49)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text("Anker Prime Docking Station").font(.headline)
                HStack(spacing: 6) {
                    let connected = model.state.dock != nil
                    Label(model.state.title, systemImage: "circle.fill")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(connected ? Color.green : Color.secondary)
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background((connected ? Color.green : Color.gray).opacity(0.15), in: Capsule())
                    if let dock = model.state.dock {
                        badge([dock.mode == "TB5 / USB4 v2" ? "TB5" : dock.mode, dock.speed]
                            .compactMap { $0 }.joined(separator: " · "))
                            .help(dock.mode)
                    }
                }
            }
        }
    }

    private func facts(_ dock: DockSnapshot) -> some View {
        card("设备信息", symbol: "info.circle") {
            Grid(alignment: .leading, horizontalSpacing: 13, verticalSpacing: 6) {
                GridRow {
                    factLabel("序列号")
                    if let serial = dock.serial {
                        VStack(alignment: .leading, spacing: 2) {
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(serial, forType: .string)
                                copiedSerial = serial
                            } label: {
                                Label(serial, systemImage: copiedSerial == serial ? "checkmark" : "doc.on.doc")
                                    .font(.caption.monospacedDigit())
                                    .lineLimit(1)
                            }
                            .buttonStyle(.borderless)
                            .foregroundStyle(.primary)
                            .help("复制序列号")
                            if dock.serialIsInterfaceLabel {
                                Text("USB Billboard · 可能不完整")
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    } else {
                        Text("系统未提供").font(.caption)
                    }
                }
                GridRow {
                    factLabel("坞站固件")
                    Text(dock.usbVersion ?? "系统未提供").font(.caption).monospacedDigit()
                }
                GridRow {
                    factLabel("雷电控制器固件")
                    Text(dock.thunderboltFirmware ?? "系统未提供").font(.caption).monospacedDigit()
                }
            }
        }
    }

    private func displayCard(_ displays: [DockDisplay]?) -> some View {
        card("显示器", symbol: "display") {
            if let displays, !displays.isEmpty {
                ForEach(displays.indices, id: \.self) { index in
                    let display = displays[index]
                    HStack(spacing: 8) {
                        rowIcon("display")
                        Text(display.name).font(.subheadline.weight(.medium))
                        Spacer(minLength: 0)
                        if let pixels = display.pixels {
                            badge(pixels == "3840 x 2160" ? "4K" : pixels).help(pixels)
                        }
                        if let refresh = display.refresh {
                            badge(refresh)
                        }
                    }
                    monitorSettings(display)
                    if index != displays.indices.last { Divider().padding(.vertical, 2) }
                }
            } else {
                emptyRow(displays == nil ? "系统未提供可用拓扑" : "未检测到显示器")
            }
        }
    }

    private func monitorSettings(_ display: DockDisplay) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            if let edid = display.edid, let control = model.controls[edid] {
                if let brightness = control.brightness, let maximum = control.maximum {
                    HStack {
                        Text("亮度").font(.caption).foregroundStyle(.secondary)
                        Slider(value: Binding(get: { Double(model.controls[edid]?.brightness ?? brightness) },
                                              set: { model.scheduleBrightness(Int($0.rounded()), on: display) }),
                               in: 0...Double(maximum))
                            .tint(Color(nsColor: .controlAccentColor))
                            .accessibilityLabel("\(display.name) 亮度")
                        Text("\(Int((Double(brightness) * 100 / Double(maximum)).rounded()))%")
                            .font(.caption.monospacedDigit())
                            .frame(width: 34, alignment: .trailing)
                    }
                }
                if let input = control.input {
                    HStack {
                        Text("输入源").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        let options = control.availableInputs ?? MonitorInput.standard
                        Menu(MonitorInput(value: input).name(for: display) +
                             (control.availableInputs == nil ? " · 未确认" : "")) {
                            ForEach(options, id: \.value) { option in
                                Button {
                                    requestedInput = (display, option)
                                } label: {
                                    if option.value == input {
                                        Label(option.name(for: display), systemImage: "checkmark")
                                    } else { Text(option.name(for: display)) }
                                }
                                .disabled(option.value == input)
                            }
                        }
                        .fixedSize()
                        .disabled(options.isEmpty)
                    }
                } else {
                    emptyRow("输入源不可读 · 未确认")
                        .help("标准候选：DP1、DP2、HDMI1、HDMI2、USB-C")
                }
                if let (target, input) = requestedInput, target == display {
                    Text("切到 \(input.name(for: display)) 后，这台显示器可能从 Mac 消失。请用显示器按键切回。")
                        .font(.caption)
                    HStack {
                        Button("取消") { requestedInput = nil }
                        Button("确认切换", role: .destructive) {
                            requestedInput = nil
                            model.switchInput(input, on: display)
                        }
                    }
                }
                if model.controlFailures.contains(edid) { emptyRow("显示器未接受设置") }
            } else {
                emptyRow(model.probingDisplays ? "正在读取显示器控制" : "此显示器不支持调节")
            }
        }
        .controlSize(.small)
        .padding(.leading, 28)
    }

    private func usbCard(_ devices: [String]?) -> some View {
        card("USB 设备", symbol: "cable.connector") {
            if let devices, !devices.isEmpty {
                ForEach(devices.indices, id: \.self) { index in
                    let name = devices[index]
                    HStack(spacing: 8) {
                        rowIcon(usbSymbol(name))
                        Text(usbName(name)).font(.subheadline)
                    }
                }
            } else {
                emptyRow(devices == nil ? "系统未提供可用拓扑" : "未检测到 USB 设备")
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Button {
                NSWorkspace.shared.openApplication(at: DockMenu.managerURL, configuration: .init())
            } label: {
                Label("Anker Dock Manager", systemImage: "arrow.up.right.square")
            }
            .disabled(!FileManager.default.fileExists(atPath: DockMenu.managerURL.path))
            Spacer(minLength: 0)
            Button { model.showSettings.toggle() } label: { Image(systemName: "gearshape") }
                .help("设置")
                .accessibilityLabel("设置")
            Button { NSApp.terminate(nil) } label: { Image(systemName: "power") }
                .help("退出")
                .accessibilityLabel("退出")
        }
        .controlSize(.small)
    }

    private func card<Content: View>(_ title: String, symbol: String,
                                    @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                rowIcon(symbol)
                Text(title)
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .accessibilityAddTraits(.isHeader)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 10))
    }

    private func factLabel(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary)
    }

    private func rowIcon(_ symbol: String) -> some View {
        Image(systemName: symbol).frame(width: 20).foregroundStyle(.secondary)
            .accessibilityHidden(true)
    }

    private func badge(_ text: String) -> some View {
        Text(text).font(.caption2.weight(.medium)).monospacedDigit()
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(.quaternary, in: Capsule())
    }

    private func emptyRow(_ message: String) -> some View {
        Text(message).font(.subheadline).foregroundStyle(.secondary)
    }

    private func usbName(_ name: String) -> String {
        name == "USB 10_100_1G_2_5G LAN" ? "USB 10/100/1G/2.5G LAN" : name
    }

    private func usbSymbol(_ name: String) -> String {
        let value = name.lowercased()
        if ["arctis", "headset", "headphone", "audio"].contains(where: value.contains) { return "headphones" }
        if ["ethernet", "lan", "network"].contains(where: value.contains) { return "cable.connector.horizontal" }
        if ["storage", "disk", "reader"].contains(where: value.contains) { return "externaldrive" }
        return "cable.connector"
    }
}

if CommandLine.arguments.contains("--snapshot") {
    do {
        if let dock = try DockSnapshot.read() {
            print(dock)
        } else {
            print("Anker 坞站未连接")
        }
    } catch {
        FileHandle.standardError.write(Data("无法读取系统设备信息\n".utf8))
        exit(1)
    }
} else {
    MainActor.assumeIsolated {
        let application = NSApplication.shared
        let delegate = DockMenu()
        application.delegate = delegate
        application.run()
    }
}
