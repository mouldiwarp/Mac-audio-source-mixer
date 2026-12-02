import AppKit
import AudioIO
import SwiftUI

struct MixerView: View {
    @EnvironmentObject var model: MixerModel

    var body: some View {
        VStack(spacing: 0) {
            if let err = model.engineError {
                banner(err, color: Theme.danger,
                       action: model.driverState == .missing && !model.driverInstalling ? ("Install Driver…", { model.installDriver() }) : nil)
            } else if model.driverState == .outdated && !model.driverInstalling {
                banner("This version of Mixdeck includes a newer audio driver.", color: Theme.warn,
                       action: ("Update Driver…", { model.installDriver() }))
            }
            ForEach(model.notices) { n in
                banner(n.message, color: Theme.warn, dismiss: { model.dismissNotice(n.id) })
            }
            if !model.microphoneAuthorized {
                banner("Mixdeck needs Microphone access to read input devices.", color: Theme.warn,
                       action: ("Allow…", { model.requestMicrophone() }))
            }
            let layout = StripLayout.fit(count: model.settings.strips.count)
            HStack(alignment: .top, spacing: 0) {
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: StripLayout.spacing) {
                        ForEach(Array(model.settings.strips.enumerated()), id: \.element.id) { i, strip in
                            StripView(strip: strip, index: i, width: layout.stripWidth)
                        }
                        if model.settings.strips.count < 8 {
                            Button { model.addStrip() } label: {
                                Image(systemName: "plus").font(.title2).frame(width: 44, height: 44)
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(Theme.gold)
                            .gmCard(radius: 22)
                            .help("Add strip")
                            .accessibilityLabel("Add strip")
                        }
                    }
                    .padding(10)
                }
                .scrollDisabled(!layout.needsScroll)
                // The window sizes itself to the strips (see StripLayout); it only
                // scrolls if even the narrowest strips do not fit on the screen.
                .frame(width: layout.areaWidth)
                Rectangle().fill(Theme.gold.opacity(0.22)).frame(width: 1).padding(.vertical, 14)
                BusSection().padding(10)
            }
            footer
        }
        .background(Backdrop())
        .background(WindowTint())
        .foregroundStyle(Theme.text)
        .tint(Theme.accent)
        .preferredColorScheme(.dark)
        // The mixer has one natural size. The window is set to it whenever it changes (see
        // AppDelegate.fitWindow), so a frame restored from an older, larger layout can't leave
        // empty space around it.
        .fixedSize()
        .animation(.easeInOut(duration: 0.2), value: model.settings.strips.count)
    }

    private var footer: some View {
        HStack(spacing: 14) {
            RecorderBar()
            Divider().frame(height: 18)
            ScenesMenu()
            BalanceButton()
            Spacer()
            Text(String(format: "Engine load %.1f%%", model.load * 100)).foregroundStyle(Theme.dim)
            SettingsLink { Image(systemName: "gearshape") }
                .buttonStyle(.plain)
                .help("Recording, remote control, MIDI and shortcuts")
                .accessibilityLabel("Settings")
            Toggle("Launch at login", isOn: Binding(get: { model.settings.launchAtLogin },
                                                    set: { model.setLaunchAtLogin($0) }))
                .toggleStyle(.checkbox)
        }
        .font(.caption)
        .lineLimit(1)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Theme.obsidian.opacity(0.88))
        .overlay(alignment: .top) { Rectangle().fill(Theme.gold.opacity(0.4)).frame(height: 1) }
    }

    private func banner(_ text: String, color: Color, action: (String, () -> Void)? = nil,
                        dismiss: (() -> Void)? = nil) -> some View {
        HStack {
            Image(systemName: "exclamationmark.triangle.fill")
            Text(text).lineLimit(3).help(text).textSelection(.enabled)
            Spacer()
            if let action { Button(action.0, action: action.1) }
            if let dismiss {
                Button(action: dismiss) { Image(systemName: "xmark") }
                    .buttonStyle(.plain)
                    .help("Dismiss")
                    .accessibilityLabel("Dismiss")
            }
        }
        .font(.callout)
        .foregroundStyle(.black)
        .padding(8)
        .background(color)
    }
}

/// Strip widths that make the mixer window fit its strips on the current screen.
struct StripLayout {
    static let fullWidth: CGFloat = 132
    static let minWidth: CGFloat = 104
    static let spacing: CGFloat = 8
    static let addButton: CGFloat = 44
    static let busSection: CGFloat = 6 * 78 + 5 * 6 + 20
    static let padding: CGFloat = 20

    let stripWidth: CGFloat
    let areaWidth: CGFloat
    let needsScroll: Bool

    static func fit(count: Int) -> StripLayout {
        let screen = (NSScreen.main?.visibleFrame.width ?? 1440) - 40
        let n = CGFloat(max(count, 1))
        let extra = (count < 8 ? addButton + spacing : 0) + padding
        func area(_ w: CGFloat) -> CGFloat { n * w + (n - 1) * spacing + extra }
        let available = screen - busSection
        if area(fullWidth) <= available {
            return StripLayout(stripWidth: fullWidth, areaWidth: area(fullWidth), needsScroll: false)
        }
        let w = floor((available - extra - (n - 1) * spacing) / n)
        if w >= minWidth { return StripLayout(stripWidth: w, areaWidth: area(w), needsScroll: false) }
        return StripLayout(stripWidth: minWidth, areaWidth: max(available, 200), needsScroll: true)
    }
}

struct StripView: View {
    @EnvironmentObject var model: MixerModel
    let strip: StripSetting
    let index: Int
    var width: CGFloat = StripLayout.fullWidth
    @State private var showFx = false

    var body: some View {
        let meter = model.stripMeters[index]
        VStack(spacing: 6) {
            HStack(spacing: 2) {
                TextField("Name", text: Binding(get: { strip.name }, set: { v in model.update(strip.id) { $0.name = v } }))
                    .textFieldStyle(.plain)
                    .font(Theme.heading(12.5))
                    .multilineTextAlignment(.center)
                Button { model.setBalanceSelected(strip.id, !strip.balanceSelected) } label: {
                    Text("⚖").font(.system(size: 11)).foregroundStyle(strip.balanceSelected ? Theme.warn : Theme.dim)
                }
                .buttonStyle(.plain)
                .help(strip.balanceSelected ? "In the level-balance group" : "Add to the level-balance group")
                .accessibilityLabel(strip.balanceSelected ? "Remove from balance" : "Add to balance")
                Button { model.removeStrip(strip.id) } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 12))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.dim)
                .help("Remove strip")
                .accessibilityLabel("Remove strip \(strip.name)")
            }
            SourcePicker(strip: strip)
            statusLine
            if case .file = strip.source { PlayerRow(strip: strip) }
            fxRow
            HStack(alignment: .bottom, spacing: 6) {
                MeterView(l: meter.l, r: meter.r)
                Fader(dB: Binding(get: { strip.gainDB }, set: { v in model.update(strip.id) { $0.gainDB = v } }))
            }
            .frame(height: 210)
            LedReadout(text: FaderLaw.label(strip.gainDB) + " dB")
            if strip.balanceSelected { TrimRow(strip: strip) }
            PanControl(pan: Binding(get: { strip.pan }, set: { v in model.update(strip.id) { $0.pan = v } }))
            HStack(spacing: 3) {
                LatchButton(title: "MONO", on: strip.mono) { model.update(strip.id) { $0.mono.toggle() } }
                LatchButton(title: "S", on: strip.solo, tint: Theme.warn) { model.update(strip.id) { $0.solo.toggle() } }
                LatchButton(title: "M", on: strip.mute, tint: Theme.danger) { model.update(strip.id) { $0.mute.toggle() } }
            }
        }
        .padding(8)
        .frame(width: width)
        .gmCard()
        .contextMenu {
            Button("Remove strip", role: .destructive) { model.removeStrip(strip.id) }
        }
    }

    /// FX button plus the gate and compressor indicators.
    private var fxRow: some View {
        let fx = strip.fx, m = model.stripFx[index]
        return HStack(spacing: 5) {
            LatchButton(title: "FX", on: fx.anyStripBlockOn || strip.inserts.contains { !$0.bypass }) { showFx.toggle() }
                .frame(width: 34)
                .help("Voice processing: denoiser, gate, EQ, compressor, limiter")
                .popover(isPresented: $showFx, arrowEdge: .trailing) {
                    StripFxEditor(stripID: strip.id, index: index).environmentObject(model)
                }
            LedDot(on: fx.gateOn, color: m.gateOpen ? Theme.ok : Theme.danger)
                .help(fx.gateOn ? (m.gateOpen ? "Gate open" : "Gate closed") : "Gate off")
                .accessibilityLabel(fx.gateOn ? (m.gateOpen ? "Gate open" : "Gate closed") : "Gate off")
            ReductionBar(dB: fx.compOn ? m.compGainReductionDB : 0)
                .help(String(format: "Compressor reduction %.1f dB", m.compGainReductionDB))
        }
    }

    @ViewBuilder private var statusLine: some View {
        switch model.status[strip.id] ?? .empty {
        case .ok:
            let u = model.stripUnderruns[index]
            Text(u == 0 ? "live" : "live · \(u) dropouts").font(.caption2).foregroundStyle(u == 0 ? Theme.ok : Theme.warn)
        case .empty: Text("no source").font(.caption2).foregroundStyle(Theme.dim)
        case .missing: Text("missing; waiting").font(.caption2).foregroundStyle(Theme.warn)
        case .error(let e): Text(e).font(.caption2).foregroundStyle(Theme.danger).lineLimit(2).help(e)
        }
    }
}

struct SourcePicker: View {
    @EnvironmentObject var model: MixerModel
    let strip: StripSetting

    var body: some View {
        Menu {
            Section("Input devices") {
                ForEach(model.inputs, id: \.uid) { dev in
                    if dev.inputChannels <= 2 {
                        Button(dev.name) { pick(dev, 1, dev.inputChannels >= 2 ? 2 : 1) }
                    } else {
                        Menu(dev.name) {
                            ForEach(Array(stride(from: 1, through: dev.inputChannels - 1, by: 2)), id: \.self) { c in
                                Button("Channels \(c)-\(c + 1)") { pick(dev, c, c + 1) }
                            }
                            Divider()
                            ForEach(1...dev.inputChannels, id: \.self) { c in
                                Button("Channel \(c) (mono)") { pick(dev, c, c) }
                            }
                        }
                    }
                }
            }
            Section("Computer audio") {
                Button("System audio (all apps)") { model.setSource(strip.id, .systemAudio) }
                Menu("App") {
                    ForEach(model.apps, id: \.bundleID) { app in
                        Button(app.name) { model.setSource(strip.id, .app(bundleIDs: [app.bundleID], name: app.name)) }
                    }
                    Divider()
                    Button("Refresh list") { model.refreshDevices() }
                }
            }
            Section("File") {
                Button("Audio file…") { model.chooseFile(for: strip.id) }
            }
            Divider()
            Button("None") { model.setSource(strip.id, nil) }
        } label: {
            Text(strip.source?.label ?? "Choose source…").font(.caption).lineLimit(1)
        }
        .menuStyle(.borderlessButton)
        .accessibilityLabel("Source")
    }

    private func pick(_ dev: AudioDevice, _ a: Int, _ b: Int) {
        model.setSource(strip.id, .device(uid: dev.uid, name: dev.name, channelA: a, channelB: b))
    }
}

/// The outputs (three hardware outputs, three virtual mics) and, below them, the routing
/// matrix that decides which strips feed which outputs.
struct BusSection: View {
    @EnvironmentObject var model: MixerModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("OUTPUTS").font(Theme.caption(11)).tracking(2.4).foregroundStyle(Theme.gold)
            HStack(alignment: .top, spacing: 6) {
                ForEach(0..<6, id: \.self) { b in BusView(bus: b) }
            }
            Text("ROUTING").font(Theme.caption(11)).tracking(2.4).foregroundStyle(Theme.gold).padding(.top, 6)
            RoutingMatrix()
        }
    }
}

/// One row per strip, one column per output: a lit pad sends the strip to that output.
struct RoutingMatrix: View {
    @EnvironmentObject var model: MixerModel
    static let labelWidth: CGFloat = 90
    static let cellWidth: CGFloat = 64

    var body: some View {
        let strips = model.settings.strips
        Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 2) {
            GridRow {
                Color.clear.frame(width: Self.labelWidth, height: 1)
                ForEach(0..<6, id: \.self) { b in
                    Text(model.settings.outputName(b))
                        .font(Theme.caption(10.5)).tracking(0.6)
                        .foregroundStyle(tint(b))
                        .lineLimit(1).truncationMode(.tail)
                        .frame(width: Self.cellWidth)
                        .help(AppSettings.isMic(b) ? "Heard in other apps as “\(AppSettings.micDeviceName(b))”" : model.settings.outputName(b))
                }
            }
            Rectangle().fill(Theme.gold.opacity(0.25)).frame(height: 1).gridCellColumns(7)
            if strips.isEmpty {
                Text("Add a strip to route it here.").font(.caption).foregroundStyle(Theme.dim).padding(.vertical, 4)
            }
            ForEach(Array(strips.enumerated()), id: \.element.id) { _, strip in
                GridRow {
                    Text(strip.name.isEmpty ? "Strip" : strip.name)
                        .font(Theme.heading(11.5)).lineLimit(1).truncationMode(.tail)
                        .frame(width: Self.labelWidth, alignment: .leading)
                    ForEach(0..<6, id: \.self) { b in
                        RoutePad(on: strip.assign[b], tint: tint(b)) { model.update(strip.id) { $0.assign[b].toggle() } }
                            .frame(width: Self.cellWidth)
                            .accessibilityLabel("Send \(strip.name) to \(model.settings.outputName(b))")
                            .accessibilityAddTraits(strip.assign[b] ? .isSelected : [])
                    }
                }
            }
        }
        .fixedSize()
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .gmCard()
    }

    private func tint(_ b: Int) -> Color { AppSettings.isMic(b) ? Theme.virtualBus : Theme.hardwareBus }
}

/// A round pad in the routing matrix: a glowing lamp when on, an empty ring when off.
struct RoutePad: View {
    let on: Bool
    let tint: Color
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().strokeBorder(on ? tint : (hover ? tint.opacity(0.6) : Theme.steel.opacity(0.45)), lineWidth: 1.2)
                if on {
                    Circle().fill(tint).padding(3)
                        .overlay(Circle().fill(LinearGradient(colors: [.white.opacity(0.45), .clear], startPoint: .top, endPoint: .center)).padding(3))
                        .shadow(color: tint.opacity(0.85), radius: 5)
                }
            }
            .frame(width: 18, height: 18)
            .frame(maxWidth: .infinity, minHeight: 22)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

struct BusView: View {
    @EnvironmentObject var model: MixerModel
    let bus: Int
    @State private var showFx = false

    var body: some View {
        let s = model.settings.buses[bus]
        let meter = model.busMeters[bus]
        let tint = AppSettings.isMic(bus) ? Theme.virtualBus : Theme.hardwareBus
        VStack(spacing: 6) {
            TextField(AppSettings.outputs[bus], text: Binding(get: { s.name ?? "" },
                                                              set: { v in model.updateBus(bus) { $0.name = v.isEmpty ? nil : v } }))
                .textFieldStyle(.plain)
                .font(Theme.headingBold(12.5))
                .multilineTextAlignment(.center)
                .foregroundStyle(tint)
                .shadow(color: tint.opacity(0.5), radius: 4)
                .help("Click to rename")
                .accessibilityLabel("Output name")
            if !AppSettings.isMic(bus) {
                Menu {
                    Button("None") { model.setBusDevice(bus, nil) }
                    Divider()
                    ForEach(model.outputs, id: \.uid) { dev in Button(dev.name) { model.setBusDevice(bus, dev) } }
                } label: {
                    Text(s.deviceName ?? "No device").font(.caption2).lineLimit(1)
                }
                .menuStyle(.borderlessButton)
                .frame(width: 70)
                if let st = model.busStatus[bus] { Text(st).font(.caption2).foregroundStyle(Theme.warn).lineLimit(1) }
            } else {
                Text(AppSettings.micDeviceName(bus)).font(.system(size: 9.5)).minimumScaleFactor(0.8)
                    .foregroundStyle(Theme.dim).lineLimit(1)
                    .frame(height: 17)
                    .help("The microphone other apps (Zoom, Meet, OBS…) see for this output")
            }
            HStack(alignment: .bottom, spacing: 4) {
                MeterView(l: meter.l, r: meter.r)
                Fader(dB: Binding(get: { s.gainDB }, set: { v in model.updateBus(bus) { $0.gainDB = v } }), tint: tint)
            }
            .frame(height: 210)
            LedReadout(text: FaderLaw.label(s.gainDB))
            LatchButton(title: "M", on: s.mute, tint: Theme.danger) { model.updateBus(bus) { $0.mute.toggle() } }
                .accessibilityLabel("Mute \(model.settings.outputName(bus))")
            LatchButton(title: s.fx.monoOut ? "FX·MONO" : "FX", on: s.fx.anyBusBlockOn || s.inserts.contains { !$0.bypass }) { showFx.toggle() }
                .accessibilityLabel("Processing for \(model.settings.outputName(bus))")
                .popover(isPresented: $showFx, arrowEdge: .leading) { BusFxEditor(bus: bus).environmentObject(model) }
        }
        .padding(6)
        .frame(width: 78)
        .gmCard()
    }
}
