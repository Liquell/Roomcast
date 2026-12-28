import SwiftUI

extension Color {
    static let leftSide = Color(red: 0.13, green: 0.68, blue: 0.70)
    static let rightSide = Color(red: 0.94, green: 0.48, blue: 0.22)
    static let bothSides = Color(red: 0.49, green: 0.50, blue: 0.86)
    /// Teal for the left channel, orange for the right, purple in the middle.
    static func side(_ pan: Double) -> Color { pan < -0.25 ? .leftSide : pan > 0.25 ? .rightSide : .bothSides }
}

extension Speaker {
    var icon: String {
        switch kind {
        case .bluetooth, .wired: "hifispeaker.fill"
        case .builtIn: "laptopcomputer"
        case .other: "speaker.wave.2.fill"
        }
    }
}

struct ContentView: View {
    @ObservedObject var model: Model

    var body: some View {
        VStack(spacing: 0) {
            toolbar.padding(.horizontal, 16).padding(.vertical, 12)
            Divider()
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 10) {
                    RoomView(model: model)
                    HStack {
                        Toggle("Automatic volume", isOn: $model.autoVolume)
                            .help("Makes speakers equally loud where you sit, using their distance and the measured volume. Identical speakers share one level and one slider position until you unlink them on their card")
                        Toggle("Surround", isOn: Binding(get: { model.surround }, set: { model.setSurround($0) }))
                            .padding(.leading, 8)
                            .help("Plays real rear channels from 5.1, 7.1 and Dolby Atmos sources such as Apple Music. Needs the free BlackHole 16ch driver")
                        Toggle("Keep in sync", isOn: $model.keepSync)
                            .padding(.leading, 8)
                            .help("While something plays, the Mac's microphone listens for speakers that drift apart and Roomcast slowly corrects them. Each speaker adds a very quiet noise under the sound for this. Nothing is saved")
                        if let signal = model.signal { Text("Now: \(signal.title)").foregroundStyle(.secondary) }
                        Spacer()
                        Button("Reset layout") { model.resetLayout() }
                    }
                }
                .padding(16)
                .disabled(model.aligning)
                Divider()
                SpeakerList(model: model).frame(width: 350)
            }
            Divider()
            HStack {
                if model.aligning { ProgressView().controlSize(.small) }
                Text(model.status).foregroundStyle(.secondary)
                Spacer()
                if model.running && model.problems > 0 { Text("Dropouts: \(model.problems)").foregroundStyle(.secondary) }
            }
            .font(.callout).padding(.horizontal, 16).padding(.vertical, 8)
        }
        .frame(minWidth: 900, minHeight: 600)
        .sheet(isPresented: $model.roomOpen) { RoomSheet(model: model) }
    }

    private var toolbar: some View {
        HStack(spacing: 12) {
            Button { model.running ? model.stop() : model.start() } label: {
                Label(model.running ? "Turn Off" : "Turn On", systemImage: "power").frame(minWidth: 96)
            }
            .buttonStyle(.borderedProminent)
            .tint(model.running ? .gray : .accentColor)
            Button(model.aligning ? "Calibrating…" : "Calibrate") { model.align() }
                .disabled(!model.running || model.aligning)
                .help("Speakers play signals in turn while the microphone measures their delay and volume. Put the chosen device where you listen")
            Picker("Calibrate with", selection: $model.phoneCalibration) {
                Text("Mac mic").tag(false)
                Text("iPhone mic").tag(true)
            }
            .labelsHidden().fixedSize().disabled(model.aligning)
            .help("Which microphone stands where you listen")
            Button(model.clicking ? "Stop clicks" : "Clicks") { model.toggleClicks() }
                .disabled(!model.running || model.aligning)
                .help("All speakers click together: if you hear several clicks, adjust the delay")
            Spacer()
            Text("Master")
            Slider(value: $model.master, in: 0...1).frame(width: 150)
            Text("\(Int((model.master * 100).rounded()))%").monospacedDigit().frame(width: 42, alignment: .trailing)
        }
    }
}

// MARK: - Room map

struct RoomView: View {
    @ObservedObject var model: Model

    var body: some View {
        GeometryReader { geo in
            let scale = min(geo.size.width / Room.width, geo.size.height / Room.height)
            let size = CGSize(width: Room.width * scale, height: Room.height * scale)
            ZStack {
                RoundedRectangle(cornerRadius: 14).fill(Color.primary.opacity(0.04))
                grid(scale, size)
                ForEach(model.shown) { s in
                    Path { p in p.move(to: spot(model.listener, scale, size)); p.addLine(to: spot(s.position, scale, size)) }
                        .stroke(Color.side(Placement.pan(s, model.listener)).opacity(0.45), style: StrokeStyle(lineWidth: 1.5, dash: [5, 5]))
                }
                listener.position(spot(model.listener, scale, size))
                    .gesture(drag(scale, size) { model.listener = $0 })
                ForEach(model.shown) { s in
                    SpeakerPin(speaker: s, distance: s.position.distance(to: model.listener), pan: Placement.pan(s, model.listener),
                               rear: model.rears.contains(s.uid), connected: model.connected[s.uid] != nil, selected: model.selected == s.uid, meters: model.meters)
                        .position(spot(s.position, scale, size))
                        .gesture(drag(scale, size) { p in
                            model.selected = s.uid
                            model.update(s.uid) { $0.position = p }
                        })
                }
            }
            .coordinateSpace(name: "room")
            .frame(width: size.width, height: size.height)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.primary.opacity(0.15)))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var listener: some View {
        VStack(spacing: 2) {
            Image(systemName: "person.fill").font(.system(size: 18))
                .frame(width: 40, height: 40)
                .background(Circle().fill(Color(nsColor: .windowBackgroundColor)))
                .overlay(Circle().stroke(Color.primary.opacity(0.5), lineWidth: 1.5))
            Text("You").font(.callout.weight(.medium))
        }
        .contentShape(Rectangle())
        .help("Drag to where you sit")
    }

    private func grid(_ scale: Double, _ size: CGSize) -> some View {
        ZStack {
            Path { p in
                for m in stride(from: -2.0, through: 2, by: 1) {
                    p.move(to: CGPoint(x: size.width / 2 + m * scale, y: 0)); p.addLine(to: CGPoint(x: size.width / 2 + m * scale, y: size.height))
                    p.move(to: CGPoint(x: 0, y: size.height / 2 + m * scale)); p.addLine(to: CGPoint(x: size.width, y: size.height / 2 + m * scale))
                }
            }
            .stroke(Color.primary.opacity(0.07))
            Text("Front").position(x: size.width / 2, y: 14)
            Text("1 square = 1 m").position(x: 70, y: size.height - 14)
        }
        .font(.caption).foregroundStyle(.secondary).allowsHitTesting(false)
    }

    private func spot(_ p: Point, _ scale: Double, _ size: CGSize) -> CGPoint {
        CGPoint(x: size.width / 2 + p.x * scale, y: size.height / 2 - p.y * scale)
    }

    private func drag(_ scale: Double, _ size: CGSize, _ move: @escaping (Point) -> Void) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named("room")).onChanged { g in
            // A plain click only selects a speaker and does not move it.
            let moved = hypot(g.translation.width, g.translation.height) > 3
            let at = moved ? g.location : nil
            if let at { move(Room.clamp(Point(x: (at.x - size.width / 2) / scale, y: (size.height / 2 - at.y) / scale))) }
        }
    }
}

struct SpeakerPin: View {
    let speaker: Speaker
    let distance: Double
    let pan: Double
    let rear: Bool
    let connected: Bool
    let selected: Bool
    @ObservedObject var meters: Meters

    var body: some View {
        let tint = connected ? Color.side(pan) : .gray
        let level = Double(min(1, meters.levels[speaker.uid] ?? 0))
        VStack(spacing: 3) {
            Image(systemName: speaker.icon).font(.system(size: 20)).foregroundStyle(.white)
                .frame(width: 46, height: 46)
                .background(RoundedRectangle(cornerRadius: 12).fill(tint))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary, lineWidth: selected ? 2 : 0))
                .background(RoundedRectangle(cornerRadius: 18).fill(tint.opacity(0.35)).padding(-4 - level * 12))
            Text(speaker.name).font(.callout.weight(.medium)).lineLimit(1).frame(maxWidth: 130)
            Text(String(format: "%.1f m", distance) + (rear ? " · Rear" : "")).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                .padding(.horizontal, 4).background(Capsule().fill(Color(nsColor: .windowBackgroundColor)))
        }
        .opacity(connected && !speaker.muted ? 1 : 0.55)
        .contentShape(Rectangle())
    }
}

// MARK: - Speaker list

struct SpeakerList: View {
    @ObservedObject var model: Model

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                SoundCard(model: model)
                MicCard(model: model, meters: model.meters)
                ForEach(model.shown) { SpeakerCard(model: model, speaker: $0) }
                if !model.available.isEmpty {
                    Text("Available").font(.headline).padding(.top, 4)
                    ForEach(model.available) { s in
                        HStack {
                            Image(systemName: s.icon).frame(width: 22).foregroundStyle(.secondary)
                            Text(s.name).lineLimit(1)
                            Spacer()
                            Button("Add") { model.setEnabled(s.uid, true) }
                        }
                    }
                }
            }
            .padding(16)
        }
        .disabled(model.aligning)
    }
}

/// Bass, voice and treble sliders.
struct ToneSliders: View {
    @Binding var tone: Tone

    var body: some View {
        row("Bass", $tone.bass, "Below 100 Hz")
        row("Voice", $tone.voice, "Makes speech clearer. In 5.1 and Atmos films raises only the centre channel")
        row("Treble", $tone.treble, "Above 7 kHz")
    }

    private func row(_ title: String, _ value: Binding<Double>, _ help: String) -> some View {
        HStack {
            Text(title).foregroundStyle(.secondary)
            Spacer(minLength: 8)
            // Rounded here, not with a step, which would draw tick marks.
            Slider(value: Binding(get: { value.wrappedValue }, set: { value.wrappedValue = $0.rounded() }), in: -Tone.limit...Tone.limit).accessibilityLabel(title).frame(width: 162)
            Text(value.wrappedValue == 0 ? "0 dB" : String(format: "%+.0f dB", value.wrappedValue)).monospacedDigit().frame(width: 50, alignment: .trailing)
        }
        .help(help)
    }
}

struct SoundCard: View {
    @ObservedObject var model: Model

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Image(systemName: "slider.horizontal.3").frame(width: 22).foregroundStyle(.secondary)
                Text("Sound").font(.headline)
                Spacer()
                Button("Tune room…") { model.openRoom() }
                    .disabled(!model.running)
                    .help("Measures at every seat how the room changes the bass and evens it out")
            }
            Picker("Preset", selection: $model.sound.preset) {
                ForEach(SoundSettings.Preset.allCases) { Text($0.title).tag(SoundSettings.Preset?.some($0)) }
            }
            .labelsHidden().pickerStyle(.segmented)
            ToneSliders(tone: $model.sound.tone)
            HStack {
                Toggle("Night mode", isOn: $model.sound.night).help("Quiet voices get louder, explosions quieter")
                if model.shown.contains(where: { $0.room != nil }) {
                    Toggle("Room correction", isOn: $model.sound.room).padding(.leading, 8).help("Switch off to compare")
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.04)))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.08)))
    }
}

struct RoomSheet: View {
    @ObservedObject var model: Model

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Tune room").font(.title2.weight(.semibold))
            Text("Put the phone where a listener's head would be, with the microphone pointing up. Every speaker plays a rising tone for 4 seconds. Repeat for each seat, or for a few spots 30 cm apart if you watch alone. Keep the room quiet.")
                .fixedSize(horizontal: false, vertical: true)
            Text("Microphone: \(model.roomMicrophone)").foregroundStyle(.secondary)
            ForEach(Array(model.seats.enumerated()), id: \.offset) { k, seat in
                HStack {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    Text("Seat \(k + 1)")
                    Spacer()
                    if let echo = echo(seat) { Text(String(format: "Reverberation %.1f s", echo)).foregroundStyle(.secondary).monospacedDigit() }
                }
            }
            if let error = model.roomError { Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            if model.aligning {
                HStack { ProgressView().controlSize(.small); Text(model.status).foregroundStyle(.secondary) }
            }
            HStack {
                Button("Cancel") { model.roomOpen = false }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(model.seats.isEmpty ? "Measure" : "Measure next seat") { model.measureSeat() }
                Button("Apply") { model.applyRoom() }.buttonStyle(.borderedProminent).disabled(model.seats.isEmpty)
            }
            .disabled(model.aligning)
        }
        .padding(20).frame(width: 440)
    }

    private func echo(_ seat: [String: SeatResponse]) -> Double? {
        let all = seat.values.compactMap(\.reverb)
        return all.isEmpty ? nil : all.reduce(0, +) / Double(all.count)
    }
}

struct MicCard: View {
    @ObservedObject var model: Model
    @ObservedObject var meters: Meters

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Image(systemName: model.micOn ? "mic.fill" : "mic").frame(width: 22).foregroundStyle(model.micOn ? .red : .secondary)
                Text("Mic to speakers").font(.headline).lineLimit(1)
                Spacer()
                Button(model.micOn ? "Turn Off" : "Turn On") { model.toggleMic() }
                    .help("The microphone plays on all active speakers along with the music")
            }
            if let error = model.micError { Text(error).font(.callout).foregroundStyle(.red) }
            row("Source") {
                Picker("Source", selection: $model.mic.uid) {
                    Text(model.microphones.first(where: \.isPhone)?.name ?? "iPhone (not found)").tag(String?.none)
                    ForEach(model.microphones.filter { !$0.isPhone }) { Text($0.name).tag(String?.some($0.uid)) }
                }
                .labelsHidden().frame(width: 220)
            }
            row("Volume") {
                Slider(value: $model.mic.gain, in: 0...3).accessibilityLabel("Microphone volume").frame(width: 170)
                Text("\(Int((model.mic.gain * 100).rounded()))%").monospacedDigit().frame(width: 42, alignment: .trailing)
            }
            GeometryReader { geo in
                let part = min(1, Double(meters.mic).squareRoot())
                Capsule().fill(Color.primary.opacity(0.08))
                Capsule().fill(part > 0.9 ? Color.red : .green).frame(width: geo.size.width * part)
            }
            .frame(height: 4).accessibilityHidden(true)
            row("Mode") {
                Picker("Mode", selection: $model.mic.together) {
                    Text("In sync").tag(true)
                    Text("Fastest").tag(false)
                }
                .labelsHidden().pickerStyle(.segmented).frame(width: 220)
                .help("In sync: all speakers play at once, waiting for the slowest. Fastest: each plays immediately, but Bluetooth lags behind the Mac speakers")
            }
            row("Delay") {
                Slider(value: $model.mic.extraMs, in: 0...500).help("Added to the lowest possible delay. 0 means as fast as possible").accessibilityLabel("Extra microphone delay").frame(width: 146)
                Text("+\(Int(model.mic.extraMs.rounded())) ms").monospacedDigit().frame(width: 66, alignment: .trailing)
            }
            if model.micOn {
                Text(latencyText)
                    .font(.callout).foregroundStyle(.secondary).monospacedDigit()
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.04)))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(model.micOn ? Color.red.opacity(0.5) : Color.primary.opacity(0.08)))
    }

    private var latencyText: String {
        if model.micWaiting { return "Waiting for microphone audio…" }
        guard let ms = model.micLatencyMs else { return "Finding the lowest delay…" }
        // In sync gives every speaker the same time; any spread is only estimation error.
        return ms.upperBound - ms.lowerBound < 15 || model.mic.together ? "Voice delay: about \(ms.upperBound) ms"
            : "Voice delay: \(ms.lowerBound)–\(ms.upperBound) ms"
    }

    private func row(_ title: String, @ViewBuilder _ content: () -> some View) -> some View {
        HStack { Text(title).foregroundStyle(.secondary); Spacer(minLength: 8); content() }
    }
}

struct SpeakerCard: View {
    @ObservedObject var model: Model
    let speaker: Speaker
    @State private var toneOpen = false

    private func bind<T>(_ path: WritableKeyPath<Speaker, T>) -> Binding<T> {
        Binding(get: { speaker[keyPath: path] }, set: { v in model.update(speaker.uid) { $0[keyPath: path] = v } })
    }

    var body: some View {
        let connected = model.connected[speaker.uid] != nil
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Image(systemName: speaker.icon).frame(width: 22)
                    .foregroundStyle(connected ? Color.side(Placement.pan(speaker, model.listener)) : .gray)
                Text(speaker.name).font(.headline).lineLimit(1)
                Spacer()
                Button("Test") { model.beep(speaker.uid) }.disabled(!model.running || !connected)
                Button { model.setEnabled(speaker.uid, false) } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless).help("Remove speaker").accessibilityLabel("Remove speaker")
            }
            if !connected {
                Text("Not connected").font(.callout).foregroundStyle(.secondary)
            } else if let error = model.errors[speaker.uid] {
                Text(error).font(.callout).foregroundStyle(.red)
            }
            HStack(spacing: 8) {
                Button { model.update(speaker.uid) { $0.muted.toggle() } } label: {
                    Image(systemName: speaker.muted ? "speaker.slash.fill" : "speaker.wave.2.fill").frame(width: 22)
                }
                .buttonStyle(.borderless).help(speaker.muted ? "Unmute" : "Mute")
                .accessibilityLabel(speaker.muted ? "Unmute" : "Mute")
                Slider(value: bind(\.volume), in: 0...1).accessibilityLabel("\(speaker.name) volume")
                Text("\(Int((speaker.volume * 100).rounded()))%").monospacedDigit().frame(width: 42, alignment: .trailing)
                if let linked = model.linked(speaker) {
                    Toggle(isOn: Binding(get: { linked }, set: { _ in model.toggleLink(speaker) })) { Image(systemName: "link") }
                        .toggleStyle(.button).controlSize(.small)
                        .help(linked ? "Unlink volume from identical speakers" : "Link volume with identical speakers")
                        .accessibilityLabel("Link volume with identical speakers")
                }
            }
            HStack {
                Text("Channel").foregroundStyle(.secondary)
                Spacer()
                Picker("Channel", selection: bind(\.channel)) { ForEach(Channel.allCases) { Text($0.title).tag($0) } }
                    .labelsHidden().frame(width: 170)
            }
            HStack {
                Text("Delay").foregroundStyle(.secondary)
                Spacer()
                Text("\(Int((model.delaysMs[speaker.uid] ?? 0).rounded())) ms").monospacedDigit().foregroundStyle(.secondary)
                Stepper(value: bind(\.trimMs), in: -500...500, step: 1) {
                    Text(String(format: "%+.0f", speaker.trimMs)).monospacedDigit().frame(width: 42, alignment: .trailing)
                }
                .help("Manual trim in milliseconds")
            }
            DisclosureGroup(isExpanded: $toneOpen) {
                VStack(spacing: 9) {
                    ToneSliders(tone: Binding(get: { speaker.tone ?? Tone() }, set: { t in model.update(speaker.uid) { $0.tone = t.flat ? nil : t } }))
                }
                .padding(.top, 9)
            } label: {
                HStack {
                    Text("Tone").foregroundStyle(.secondary)
                    Spacer()
                    Text(toneText).foregroundStyle(.secondary)
                }
                .contentShape(Rectangle()).onTapGesture { toneOpen.toggle() }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.04)))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(model.selected == speaker.uid ? Color.accentColor : Color.primary.opacity(0.08),
                                                           lineWidth: model.selected == speaker.uid ? 2 : 1))
        .onTapGesture { model.selected = speaker.uid }
    }

    private var toneText: String {
        let t = speaker.tone ?? Tone()
        var parts = [("Bass", t.bass), ("Voice", t.voice), ("Treble", t.treble)].filter { $0.1 != 0 }.map { String(format: "%@ %+.0f", $0.0, $0.1) }
        if model.sound.room, let n = speaker.room?.count, n > 0 { parts.append("Room") }
        return parts.isEmpty ? "Flat" : parts.joined(separator: ", ")
    }
}
