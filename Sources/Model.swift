import AppKit
import AVFoundation
import CoreAudio
import AudioToolbox
import SwiftUI

/// Sound levels are separate, so the whole window is not redrawn 15 times per second.
final class Meters: ObservableObject {
    @Published var levels: [String: Float] = [:]
    @Published var mic: Float = 0
}

final class Model: ObservableObject {
    @Published var speakers: [Speaker] = [] { didSet { changed() } }
    @Published var listener = Point(x: 0, y: -1) { didSet { changed() } }
    @Published var autoVolume = true {
        didSet {
            if autoVolume && !oldValue && ready { speakers = Placement.matchVolumes(speakers, separate: separate) }
            changed()
        }
    }
    /// Models whose identical speakers have independent sliders.
    @Published private(set) var separate: Set<String> = [] { didSet { changed() } }
    /// Takes up to 7.1.4 from a virtual device instead of the usual stereo.
    @Published private(set) var surround = false
    @Published private(set) var signal: SurroundMix.Format? { didSet { changed() } }
    @Published var sound = SoundSettings() { didSet { changed() } }
    /// Corrects the delays while something plays.
    @Published var keepSync = false { didSet { if keepSync != oldValue { changed(); restartSync() } } }
    /// Calibrate with the iPhone at the listening spot instead of the Mac.
    @Published var phoneCalibration = false { didSet { changed() } }
    @Published var roomOpen = false
    /// One entry per measured seat, by speaker.
    @Published private(set) var seats: [[String: SeatResponse]] = []
    @Published private(set) var roomError: String?
    @Published var master = 1.0 { didSet { changed() } }
    @Published var mic = MicSettings() { didSet { micChanged(oldValue) } }
    @Published private(set) var microphones: [InputDevice] = []
    @Published private(set) var micOn = false
    @Published private(set) var micLatencyMs: ClosedRange<Int>?
    @Published private(set) var micWaiting = false
    @Published private(set) var micError: String?
    @Published private(set) var connected: [String: OutputDevice] = [:]
    @Published private(set) var delaysMs: [String: Double] = [:]
    @Published private(set) var errors: [String: String] = [:]
    @Published private(set) var running = false
    // The rear delay is switched off while speakers are being compared, so both flags affect the outputs.
    @Published private(set) var aligning = false { didSet { changed() } }
    @Published private(set) var clicking = false { didSet { changed() } }
    @Published private(set) var rears: Set<String> = []
    @Published private(set) var problems = 0
    @Published var status = ""
    @Published var selected: String?
    let meters = Meters()

    private let engine = Engine()
    private var ear: SyncListener?
    private var judge = SyncJudge()
    private var gliding = false
    private var syncAfter = 0.0
    private let demo: Bool
    private var ready = false
    private var ticks = 0
    private var margin = 0.0         // extra headroom if captured audio keeps arriving late
    private var lateSeconds = 0
    private var lateBefore = 0
    private var timer: Timer?
    private var saveWork: DispatchWorkItem?
    private var volumeListeners: [(AudioObjectID, AudioObjectPropertyListenerBlock)] = []
    private var linkedIDs: Set<AudioObjectID> = []

    private struct Saved: Codable {
        var speakers: [Speaker]
        var listener: Point
        var autoVolume: Bool?    // missing in layouts saved before 1.1
        var separate: Set<String>?
        var surround: Bool?
        var master: Double
        var mic: MicSettings?
        var sound: SoundSettings?
        var keepSync: Bool?
        var phoneCalibration: Bool?
    }

    init(demo: Bool = false) {
        self.demo = demo
        if demo { return }
        if let data = UserDefaults.standard.data(forKey: "layout"), let saved = try? JSONDecoder().decode(Saved.self, from: data) {
            speakers = saved.speakers
            listener = saved.listener
            autoVolume = saved.autoVolume ?? true
            separate = saved.separate ?? []
            surround = saved.surround ?? false
            master = saved.master
            mic = saved.mic ?? MicSettings()
            sound = saved.sound ?? SoundSettings()
            keepSync = saved.keepSync ?? false
            phoneCalibration = saved.phoneCalibration ?? false
        }
        restoreOutput()   // in case the app was killed in surround mode
        refresh()
        ready = true
        changed()
        idleStatus()
        var a = address(kAudioHardwarePropertyDevices)
        AudioObjectAddPropertyListenerBlock(systemObject, &a, .main) { [weak self] _, _ in self?.refresh() }
        // For restarting during development without losing the sound.
        if CommandLine.arguments.contains("--on") { DispatchQueue.main.async { [weak self] in self?.start() } }
        if CommandLine.arguments.contains("--calibrate") { DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.align() } }
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 15, repeats: true) { [weak self] _ in self?.tick() }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            self?.engine.stop()
            self?.restoreOutput()
            self?.saveNow()
        }
    }

    // MARK: Speaker list

    var active: [Speaker] { speakers.filter { $0.enabled && connected[$0.uid] != nil } }
    var shown: [Speaker] { speakers.filter(\.enabled) }
    var available: [Speaker] { speakers.filter { !$0.enabled && connected[$0.uid] != nil } }

    private func refresh() {
        let devices = outputDevices()
        connected = Dictionary(devices.map { ($0.uid, $0) }, uniquingKeysWith: { a, _ in a })
        var list = speakers
        let old = list.isEmpty ? UserDefaults.standard.persistentDomain(forName: "local.hkstereo") : nil
        for d in devices {
            if let i = list.firstIndex(where: { $0.uid == d.uid }) {
                list[i].name = d.name
                list[i].model = d.model
                if list[i].kind != d.kind {
                    list[i].kind = d.kind
                    // Version 1.0 took a speaker in the headphone jack for the Mac's own speakers.
                    if d.kind == .wired { list[i].channel = .auto }
                }
            } else {
                list.append(newSpeaker(d, among: list, old: old))
            }
        }
        if autoVolume { list = Placement.matchVolumes(list, separate: separate) }
        if list != speakers { speakers = list }
        if running { syncOutputs() }
        let inputs = inputDevices()
        if inputs != microphones { microphones = inputs }
        if micOn, engine.micDevice?.id != microphone?.id || engine.micDevice?.rate != microphone?.rate {
            // The phone disconnected or changed mode.
            if microphone?.uid == engine.micDevice?.uid { startMic() } else { stopMic(); micError = "The microphone disconnected" }
        }
    }

    private func newSpeaker(_ d: OutputDevice, among list: [Speaker], old: [String: Any]?) -> Speaker {
        var s = Speaker(uid: d.uid, name: d.name, kind: d.kind)
        s.model = d.model
        // Settings from the early two-speaker prototype: sides, volume and measured delay.
        let delay = old?["delay"] as? Double ?? 0
        if d.uid == old?["left"] as? String {
            s.enabled = true; s.position = Point(x: -1.5, y: 1)
            s.volume = old?["gainL"] as? Double ?? 1
            s.calibration = max(0, delay) / 1000
            s.calibratedDistance = s.position.distance(to: listener)
        } else if d.uid == old?["right"] as? String {
            s.enabled = true; s.position = Point(x: 1.5, y: 1)
            s.volume = old?["gainR"] as? Double ?? 1
            s.calibration = max(0, -delay) / 1000
            s.calibratedDistance = s.position.distance(to: listener)
        } else if d.kind == .builtIn {
            s.position = Point(x: 0, y: 0.4)
            s.channel = .stereo
        } else {
            let hk = list.filter { $0.enabled }.count
            s.enabled = d.isHarman
            s.position = d.isHarman && hk < 2 ? Point(x: hk == 0 ? -1.5 : 1.5, y: 1) : Point(x: hk % 2 == 0 ? -2 : 2, y: -1)
        }
        return s
    }

    func update(_ uid: String, _ change: (inout Speaker) -> Void) {
        guard let i = speakers.firstIndex(where: { $0.uid == uid }) else { return }
        var s = speakers[i]
        change(&s)
        guard s != speakers[i] else { return }
        var list = speakers
        let moved = s.volume != list[i].volume
        list[i] = s
        // With automatic volume, one slider moves all identical speakers unless they are unlinked.
        if moved, autoVolume, let id = s.model, !separate.contains(id) {
            for k in list.indices where list[k].enabled && list[k].model == id { list[k].volume = s.volume }
        }
        if s.enabled && autoVolume { list = Placement.matchVolumes(list, separate: separate) }
        speakers = list
    }

    /// Whether the slider is linked to identical speakers; nil if there is nothing to link.
    func linked(_ s: Speaker) -> Bool? {
        guard autoVolume, let id = s.model, shown.contains(where: { $0.uid != s.uid && $0.model == id }) else { return nil }
        return !separate.contains(id)
    }

    /// Unlinking changes no volume; linking again moves the sliders to the lowest one.
    func toggleLink(_ s: Speaker) {
        guard let id = s.model else { return }
        if separate.remove(id) == nil { separate.insert(id) }
        if autoVolume { speakers = Placement.matchVolumes(speakers, separate: separate) }
    }

    func setEnabled(_ uid: String, _ on: Bool) {
        update(uid) { $0.enabled = on }
        if on { selected = uid } else if selected == uid { selected = nil }
        if running { syncOutputs() }
    }

    func resetLayout() {
        listener = Point(x: 0, y: -1)
        var list = speakers, side = 0
        for i in list.indices where list[i].enabled {
            if list[i].kind == .builtIn { list[i].position = Point(x: 0, y: 0.4); continue }
            list[i].position = [Point(x: -1.5, y: 1), Point(x: 1.5, y: 1), Point(x: -1.3, y: -2), Point(x: 1.3, y: -2)][side % 4]
            side += 1
        }
        speakers = list
    }

    // MARK: Applying settings

    private func changed() {
        guard ready || demo else { return }
        let list = active
        let back = Placement.rears(list, listener)
        if back != rears { rears = back }
        var delays = Placement.delays(list, latency: connected.mapValues(\.latency), listener: listener)
        // The delay sets a rear channel made from stereo apart from the front; real rear channels need none, and with it the shared bass would cancel out.
        if !aligning && !clicking && (signal ?? .stereo) == .stereo { for uid in back { delays[uid, default: 0] += Placement.rearDelay } }
        delaysMs = delays.mapValues { $0 * 1000 }
        let balance = autoVolume ? Placement.balance(list, listener: listener) : [:]
        engine.timeline?.surround?.rears = back.count
        engine.timeline?.night.on = sound.night
        // A film has its voices in the centre channel, so there the slider raises only them. Stereo gets an equalizer.
        var shared = sound.tone
        let centre = (signal ?? .stereo) != .stereo
        engine.timeline?.surround?.voice = centre ? Float(pow(10, shared.voice / 20)) : 1
        if centre { shared.voice = 0 }
        // The side speakers only support the deep bass, unless nothing plays behind.
        let sub = list.contains { back.contains($0.uid) && !$0.muted }
        for s in list {
            guard let out = engine.outputs[s.uid]?.output else { continue }
            out.mix = Placement.mix(s, listener)
            out.rear = back.contains(s.uid)
            out.lessBass = sub
            out.backMix = Placement.backMix(s, listener)
            out.gain = s.muted ? 0 : Float(s.volume * master * (balance[s.uid] ?? 1))
            let own = s.tone ?? Tone()
            out.equalizer.set(Tone(bass: shared.bass + own.bass, voice: shared.voice + own.voice, treble: shared.treble + own.treble), room: sound.room ? s.room ?? [] : [])
            out.setDelay(Engine.headroom + margin + (delays[s.uid] ?? 0), slowly: gliding)
        }
        guard !demo else { return }
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.saveNow() }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    private func saveNow() {
        guard ready else { return }
        let saved = Saved(speakers: speakers, listener: listener, autoVolume: autoVolume, separate: separate, surround: surround, master: master, mic: mic, sound: sound, keepSync: keepSync, phoneCalibration: phoneCalibration)
        if let data = try? JSONEncoder().encode(saved) { UserDefaults.standard.set(data, forKey: "layout") }
    }

    private func syncOutputs() {
        errors = engine.sync(active.compactMap { connected[$0.uid] })
        changed()
        linkVolumes()
        restartSync()
        if engine.outputs.isEmpty {
            stop()
            status = "No speakers connected. Turn on at least one"
        } else if running && !aligning {
            status = "Playing on \(engine.outputs.count) speaker\(engine.outputs.count == 1 ? "" : "s")"
        }
    }

    private func idleStatus() {
        status = active.isEmpty ? "Add a speaker from the Available list" : "Ready. Click Turn On"
    }

    // MARK: Controls

    func start() {
        guard !active.isEmpty else { idleStatus(); return }
        let me = ProcessInfo.processInfo.processIdentifier
        let others = ["local.hkstereo", "local.hkstereo.dev"].flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0) }
        if others.contains(where: { $0.processIdentifier != me }) {
            status = "Close the other copy of Roomcast: two at once interfere with each other"
            return
        }
        do {
            if surround {
                guard let loop = SurroundDevice.find() else { throw AudioError(text: "Surround needs the free BlackHole 16ch driver. Install it and restart the Mac, or turn Surround off") }
                try engine.start(source: .surround(loop))
                playInto(loop)
            } else {
                try engine.start()
            }
            running = true
            margin = 0; lateSeconds = 0; lateBefore = 0
            syncOutputs()
        } catch {
            running = false
            engine.stop()
            restoreOutput()
            status = error.localizedDescription
        }
    }

    func setSurround(_ on: Bool) {
        if on && SurroundDevice.find() == nil {
            status = "Surround needs the free BlackHole 16ch driver. Install it, restart the Mac and turn this on again"
            NSWorkspace.shared.open(SurroundDevice.page)
            return
        }
        let wasRunning = running
        if wasRunning { stop() }
        surround = on
        changed()
        if wasRunning { start() }
    }

    /// Apps follow the default output, so it points to the virtual device while surround is on.
    private func playInto(_ loop: AudioObjectID) {
        if let uid = readString(SurroundDevice.output, kAudioDevicePropertyDeviceUID), !SurroundDevice.isVirtual(uid) {
            UserDefaults.standard.set(uid, forKey: "outputBefore")
        }
        SurroundDevice.output = loop
    }

    private func restoreOutput() {
        // Nothing saved means the user chose the virtual device, not Roomcast.
        guard let before = UserDefaults.standard.string(forKey: "outputBefore") else { return }
        UserDefaults.standard.removeObject(forKey: "outputBefore")
        guard SurroundDevice.isVirtual(readString(SurroundDevice.output, kAudioDevicePropertyDeviceUID)) else { return }
        let devices = outputDevices()
        if let d = devices.first(where: { $0.uid == before }) ?? devices.first(where: { $0.kind == .wired || $0.kind == .builtIn }) { SurroundDevice.output = d.id }
    }

    func stop() {
        ear?.stop(); ear = nil
        unlinkVolumes()
        engine.stop()
        restoreOutput()
        signal = nil
        running = false
        clicking = false
        micOn = false
        micLatencyMs = nil
        problems = 0
        meters.levels = [:]
        meters.mic = 0
        status = "Off. Sound plays as usual"
    }

    func beep(_ uid: String) {
        clicking = false
        for (id, r) in engine.outputs { r.output.testSlot = id == uid ? 0 : -1 }
        engine.timeline?.setTest(.beep)
    }

    func toggleClicks() {
        clicking.toggle()
        for r in engine.outputs.values { r.output.testSlot = 0 }
        engine.timeline?.setTest(clicking ? .clicks : .none)
    }

    /// Lasting dropouts mean that audio arrives later than the headroom allows: give all speakers a bit more time.
    private func watchDropouts() {
        let outputs = engine.outputs.values.map(\.output)
        let late = outputs.reduce(0) { $0 + $1.underruns }
        let missing = outputs.map { $0.takeNeed() - $0.delay }.max() ?? 0
        lateSeconds = late - lateBefore > 2 ? lateSeconds + 1 : 0
        lateBefore = late
        guard lateSeconds >= 3, !aligning, missing > 0, margin < 0.2 else { return }
        margin = min(0.2, margin + missing + 0.01)
        lateSeconds = 0
        changed()
    }

    /// Once a second with --log: what each speaker's playback is doing, for finding dropouts.
    private func log() {
        for s in active {
            guard let o = engine.outputs[s.uid]?.output else { continue }
            print(String(format: "%6.0f %@ peak %.3f underruns %d jumps %d error %+.2f ms correction %+.0f ppm need %.1f ms delay %.1f ms", ProcessInfo.processInfo.systemUptime,
                         s.name, o.loudest, o.underruns, o.jumps, o.errorMs, o.correctionPPM, o.need * 1000, o.delay * 1000))
            o.loudest = 0
        }
        print("resyncs \(engine.timeline?.resyncs ?? 0) \(status) \(engine.timeline?.surround?.format.title ?? "")")
        fflush(stdout)
    }

    private func tick() {
        guard running else { return }
        ticks += 1
        var levels: [String: Float] = [:]
        for (uid, r) in engine.outputs { levels[uid] = max(r.output.peak, (meters.levels[uid] ?? 0) * 0.8) }
        meters.levels = levels
        if micOn { tuneMic() }
        if ticks % 15 == 0 {
            let heard = engine.timeline?.surround?.format
            if heard != signal { signal = heard }
            if problems != engine.problems { problems = engine.problems }
            if CommandLine.arguments.contains("--log") { log() }
            watchDropouts()
            // The speaker may have changed its sample rate, for example during a call using its mic.
            if !aligning, engine.outputs.values.contains(where: { nominalRate($0.device.id) != $0.device.rate }) { refresh() }
        }
    }

    // MARK: Microphone to speakers

    /// The chosen microphone, or the iPhone if none is chosen.
    var microphone: InputDevice? {
        if let uid = mic.uid { return microphones.first { $0.uid == uid } }
        return microphones.first(where: \.isPhone)
    }

    func toggleMic() {
        micError = nil
        if micOn { stopMic(); return }
        guard microphone != nil else { micError = "iPhone not found. Unlock it near the Mac"; return }
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] ok in
            DispatchQueue.main.async {
                guard let self else { return }
                guard ok else { self.micError = "Permission needed: System Settings > Privacy & Security > Microphone"; return }
                if !self.running { self.start() }
                if self.running { self.startMic() }
            }
        }
    }

    private func startMic() {
        guard let device = microphone else { return }
        micLatencyMs = nil
        do {
            try engine.startMic(device)
            micOn = true
        } catch {
            micOn = false
            micError = error.localizedDescription
        }
    }

    private func stopMic() {
        engine.stopMic()
        micOn = false
        micLatencyMs = nil
        meters.mic = 0
    }

    private func micChanged(_ old: MicSettings) {
        if micOn && old.uid != mic.uid { startMic() }
        changed()
    }

    private func tuneMic() {
        var gains: [String: Float] = [:]
        // The voice is muted during alignment so it does not disturb the measurement.
        for s in active where !aligning { gains[s.uid] = (engine.outputs[s.uid]?.output.gain ?? 0) * Float(mic.gain) }
        let total = engine.tuneMic(offsets: mic.together ? delaysMs.mapValues { $0 / 1000 } : [:], extra: mic.extraMs / 1000, gains: gains,
                                   latency: Placement.realLatency(active, reported: connected.mapValues(\.latency)))
        let shown = total.map { Int(($0.lowerBound * 1000).rounded())...Int(($0.upperBound * 1000).rounded()) }
        if engine.micWaiting != micWaiting { micWaiting = engine.micWaiting }
        if shown != micLatencyMs { micLatencyMs = shown }
        meters.mic = engine.micPeak
    }

    // MARK: Calibration

    private var phone: AudioObjectID? { microphones.first(where: \.isPhone)?.id }

    func align() {
        guard running, !aligning else { return }
        guard !phoneCalibration || phone != nil else { status = "iPhone not found. Unlock it near the Mac"; return }
        guard engine.outputs.count > 1 else { status = "Calibration needs at least two speakers"; return }
        if phoneCalibration && micOn { stopMic() }
        clicking = false
        aligning = true
        restartSync()
        status = "Waiting for microphone permission…"
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] ok in
            DispatchQueue.main.async {
                guard let self else { return }
                if ok {
                    self.equalizeVolumes()
                    // Bluetooth speakers take a moment to apply a new volume.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.settle() }
                } else {
                    self.finishAlign("Permission needed: System Settings > Privacy & Security > Microphone")
                }
            }
        }
    }

    private func finishAlign(_ text: String) {
        aligning = false
        status = text
        restartSync()
    }

    /// Bluetooth delay is not steady for the first seconds after a speaker starts playing.
    private func settle() {
        guard running else { finishAlign("Calibration was interrupted"); return }
        let left = engine.outputs.values.filter { $0.device.kind == .bluetooth }.map { 25 - (HostClock.now - $0.started) }.max() ?? 0
        guard left > 0 else { alignRound(1, retries: 3); return }
        status = "Waiting for the Bluetooth speakers to settle, \(Int(left.rounded(.up))) s…"
        DispatchQueue.main.asyncAfter(deadline: .now() + min(1, left)) { self.settle() }
    }

    private static let alignRounds = 3

    /// Bluetooth delay wanders by a few ms all the time, so several rounds are averaged instead of trusting the last one.
    private func alignRound(_ round: Int, retries: Int) {
        let list = active.filter { engine.outputs[$0.uid] != nil }
        guard running, let timeline = engine.timeline, list.count > 1 else { finishAlign("Calibration was interrupted"); return }
        for (k, s) in list.enumerated() { engine.outputs[s.uid]?.output.testSlot = k }
        let microphone = phoneCalibration ? phone : nil
        // Without this the Mac's microphone would silently take over halfway.
        if phoneCalibration && microphone == nil { finishAlign("The iPhone disconnected"); return }
        status = "Measuring delay, \(round) of \(Model.alignRounds). Please stay quiet for about \(Int(Chirp.total(list.count) + 2)) s…"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try measureLags(timeline, names: list.map(\.name), microphone: microphone) }
            DispatchQueue.main.async {
                guard let self else { return }
                guard self.running, self.engine.timeline === timeline else { self.finishAlign(self.status); return }
                switch result {
                case .failure(let error): self.finishAlign(error.localizedDescription)
                case .success(let found):
                    if retries > 0, let k = found.firstIndex(where: Analyzer.settling) {
                        self.status = "“\(list[k].name)” is still settling, measuring again…"
                        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.alignRound(round, retries: retries - 1) }
                        return
                    }
                    let lags = found.map(Analyzer.mean)
                    self.speakers = Placement.aligned(self.speakers, lags: Dictionary(uniqueKeysWithValues: zip(list.map(\.uid), lags)),
                                                      weight: 1 / Double(round), listener: self.listener)
                    if round < Model.alignRounds {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.alignRound(round + 1, retries: retries) }
                    } else {
                        let drift = (lags.max()! - lags.min()!) * 1000
                        self.volumeStep(drift < 2 ? "Delay aligned" : "Delay aligned, Bluetooth drifts by about \(Int(drift.rounded())) ms", lag: lags.max()!)
                    }
                }
            }
        }
    }

    /// The Mac's own speakers are right next to its microphone, so they are balanced by distance only.
    private func volumeStep(_ timing: String, lag: Double) {
        let list = active.filter { engine.outputs[$0.uid] != nil && ($0.kind != .builtIn || phoneCalibration) }
        let microphone = phoneCalibration ? phone : nil
        guard autoVolume, list.count > 1, let timeline = engine.timeline, !phoneCalibration || microphone != nil else { finishAlign(timing); return }
        for r in engine.outputs.values { r.output.testSlot = -1 }
        for (k, s) in list.enumerated() { engine.outputs[s.uid]?.output.testSlot = k }
        status = "Measuring volume, about \(Int(Noise.total(list.count + 1) + 2)) s more…"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try measureLevels(timeline, names: list.map(\.name), lag: lag, microphone: microphone) }
            DispatchQueue.main.async {
                guard let self else { return }
                guard self.running, self.engine.timeline === timeline else { self.finishAlign(self.status); return }
                switch result {
                case .failure(let error): self.finishAlign("\(timing). Volume not measured: \(error.localizedDescription)")
                case .success(let levels):
                    self.apply(levels: levels, to: list.map(\.uid))
                    let spread = 20 * log10(levels.max()! / levels.min()!)
                    self.finishAlign("\(timing). Volume balanced, the difference was \(String(format: "%.1f", spread)) dB")
                }
            }
        }
    }

    private func apply(levels: [Double], to uids: [String]) {
        var list = speakers
        // Manual volume differences are now covered by the measurement.
        let volume = list.filter { uids.contains($0.uid) }.map(\.volume).max() ?? 1
        for (uid, level) in zip(uids, levels) {
            guard let i = list.firstIndex(where: { $0.uid == uid }) else { continue }
            list[i].loudness = level * Placement.reach(list[i], listener)
            // Unlinked speakers were set apart by hand, so their sliders stay.
            if !separate.contains(list[i].model ?? "") { list[i].volume = volume }
        }
        speakers = list
    }

    // MARK: Keeping sync during playback

    private func restartSync() {
        ear?.stop(); ear = nil
        judge.forget()
        for r in engine.outputs.values { r.output.marker = -1 }
        // The Mac's own speakers are too close to its microphone and would drown the others.
        let list = active.filter { engine.outputs[$0.uid] != nil && $0.kind != .builtIn && !$0.muted }
        guard keepSync, running, !aligning, let timeline = engine.timeline, list.count > 1, list.count <= Marker.slots else { return }
        let uids = list.map(\.uid)
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] ok in
            DispatchQueue.main.async {
                guard let self, self.keepSync, self.running, !self.aligning, self.ear == nil, self.engine.timeline === timeline else { return }
                guard ok else { self.status = "Permission needed: System Settings > Privacy & Security > Microphone"; return }
                Marker.prepare(rate: timeline.rate)
                for (k, uid) in uids.enumerated() { self.engine.outputs[uid]?.output.marker = k }
                do {
                    self.ear = try SyncListener(timeline: timeline, speakers: uids.count, playing: { [weak self] in
                        guard let self else { return false }
                        return HostClock.now > self.syncAfter && self.engine.timeline?.testKind.load(ordering: .relaxed) == 0 && uids.allSatisfy { (self.meters.levels[$0] ?? 0) > 0.002 }
                    }) { [weak self] in self?.heard($0, uids) }
                } catch { self.status = error.localizedDescription }
            }
        }
    }

    private func heard(_ found: [Double?], _ uids: [String]) {
        if CommandLine.arguments.contains("--log") {
            print("sync, ms:", zip(uids, found).map { uid, lag in "\(speakers.first { $0.uid == uid }?.name ?? "") " + (lag.map { String(format: "%.1f", $0 * 1000) } ?? "unclear") }.joined(separator: ", "))
        }
        // The rear delay is there on purpose.
        let shift = (signal ?? .stereo) == .stereo ? Placement.rearDelay : 0
        let lags = zip(uids, found).compactMap { uid, lag in lag.map { $0 - (rears.contains(uid) ? shift : 0) } }
        guard lags.count == uids.count, HostClock.now > syncAfter, let fix = judge.hear(lags) else { return }
        // A difference this large is a mistake, not drift.
        let drift = fix.max()! - fix.min()!
        guard drift < 0.15 else { return }
        gliding = true
        // Same as calibration, but the result is reached slowly and trims set by hand stay.
        var list = speakers
        for (uid, lag) in zip(uids, fix) { if let i = list.firstIndex(where: { $0.uid == uid }) { list[i].calibration += fix.max()! - lag } }
        speakers = list
        gliding = false
        syncAfter = HostClock.now + drift / 0.002 + 5
        status = "Playing on \(engine.outputs.count) speakers. Sync corrected by \(Int((drift * 1000).rounded())) ms"
    }

    // MARK: Room measurement

    var roomMicrophone: String { microphones.first(where: \.isPhone)?.name ?? "the Mac's microphone" }

    func measureSeat() {
        guard !aligning else { return }
        guard running else { roomError = "Turn Roomcast on first"; return }
        roomError = nil
        if micOn { stopMic() }
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] ok in
            DispatchQueue.main.async {
                guard let self else { return }
                guard ok else { self.roomError = "Permission needed: System Settings > Privacy & Security > Microphone"; return }
                let list = self.active.filter { self.engine.outputs[$0.uid] != nil && !$0.muted }
                guard self.running, !self.aligning, let timeline = self.engine.timeline, !list.isEmpty else { return }
                let phone = self.microphones.first(where: \.isPhone)?.id ?? builtInMicrophone()
                guard let phone else { self.roomError = "No microphone found"; return }
                self.clicking = false
                self.aligning = true
                self.restartSync()
                for r in self.engine.outputs.values { r.output.testSlot = -1 }
                for (k, s) in list.enumerated() { self.engine.outputs[s.uid]?.output.testSlot = k }
                self.status = "Measuring seat \(self.seats.count + 1), about \(Int(Sweep.total(list.count) + 3)) s…"
                DispatchQueue.global(qos: .userInitiated).async {
                    let result = Result { try measureRoom(timeline, names: list.map(\.name), microphone: phone) }
                    DispatchQueue.main.async {
                        switch result {
                        case .failure(let error): self.roomError = error.localizedDescription
                        case .success(let found):
                            self.seats.append(Dictionary(uniqueKeysWithValues: zip(list.map(\.uid), found)))
                            if CommandLine.arguments.contains("--log") {
                                for (s, r) in zip(list, found) { print("room \(s.name): reverb \(r.reverb ?? 0) s, filters \(RoomAnalyzer.filters([r]))") }
                            }
                        }
                        self.finishAlign(self.running ? "Playing on \(self.engine.outputs.count) speakers" : self.status)
                    }
                }
            }
        }
    }

    func openRoom() { seats = []; roomError = nil; roomOpen = true }

    /// Turns the measured seats into filters.
    func applyRoom() {
        var list = speakers, count = 0
        for i in list.indices {
            let heard = seats.compactMap { $0[list[i].uid] }
            if heard.isEmpty { continue }
            list[i].room = RoomAnalyzer.filters(heard)
            count += list[i].room!.count
        }
        speakers = list
        sound.room = true
        status = count == 0 ? "The room needs no correction" : "Room tuned for \(seats.count) seat\(seats.count == 1 ? "" : "s"): \(count) corrections"
        roomOpen = false
    }

    // MARK: Volume keys change one speaker, so mirror the change to the others

    private var volumeAddress: AudioObjectPropertyAddress {
        address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioObjectPropertyScopeOutput)
    }

    /// The keys set the same volume everywhere, so measure in that state too. Only turns speakers down.
    private func equalizeVolumes() {
        let volumes = engine.outputs.values.compactMap { r in readValue(r.device.id, volumeAddress, Float32(0)).map { (r.device.id, $0) } }
        guard var common = volumes.map(\.1).filter({ $0 > 0.05 }).min() else { return }
        for (id, v) in volumes where v - common > 0.01 {
            var addr = volumeAddress
            AudioObjectSetPropertyData(id, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &common)
        }
    }

    private func linkVolumes() {
        let ids = Set(engine.outputs.values.map(\.device.id))
        guard ids != linkedIDs else { return }
        unlinkVolumes()
        linkedIDs = ids
        for from in ids {
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                guard let self, var v = readValue(from, self.volumeAddress, Float32(0)) else { return }
                for to in ids where to != from {
                    guard let other = readValue(to, self.volumeAddress, Float32(0)), abs(v - other) > 0.02 else { continue }
                    var addr = self.volumeAddress
                    AudioObjectSetPropertyData(to, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &v)
                }
            }
            var addr = volumeAddress
            if AudioObjectAddPropertyListenerBlock(from, &addr, .main, block) == noErr { volumeListeners.append((from, block)) }
        }
    }

    private func unlinkVolumes() {
        for (id, block) in volumeListeners {
            var addr = volumeAddress
            AudioObjectRemovePropertyListenerBlock(id, &addr, .main, block)
        }
        volumeListeners = []
        linkedIDs = []
    }

    // MARK: Sample data for screenshots

    static func sample() -> Model {
        let m = Model(demo: true)
        func device(_ id: UInt32, _ uid: String, _ name: String, _ kind: OutputDevice.Kind, _ latency: Double) -> OutputDevice {
            OutputDevice(id: id, uid: uid, name: name, kind: kind, isHarman: kind == .bluetooth, rate: 44100, latency: latency)
        }
        let list = [device(1, "a", "Left Speaker", .bluetooth, 0.124), device(2, "b", "Right Speaker", .bluetooth, 0.124),
                    device(3, "c", "MacBook Air Speakers", .builtIn, 0.01), device(4, "d", "TV", .other, 0)]
        m.connected = Dictionary(uniqueKeysWithValues: list.map { ($0.uid, $0) })
        m.speakers = [
            Speaker(uid: "a", name: "Left Speaker", kind: .bluetooth, enabled: true, position: Point(x: -1.5, y: 1), volume: 0.8, model: "pair"),
            Speaker(uid: "b", name: "Right Speaker", kind: .bluetooth, enabled: true, position: Point(x: 1.9, y: 0.6), volume: 0.8, model: "pair"),
            Speaker(uid: "c", name: "MacBook Air Speakers", kind: .builtIn, enabled: true, position: Point(x: 0, y: 0.4), volume: 0.45, channel: .stereo),
            Speaker(uid: "d", name: "TV", kind: .other),
        ]
        m.running = true
        m.sound = SoundSettings(tone: SoundSettings.Preset.movie.tone)
        for i in 0..<2 { m.speakers[i].room = [RoomBand(frequency: 62, q: 4, db: -6), RoomBand(frequency: 140, q: 3, db: -4)] }
        m.microphones = [InputDevice(id: 9, uid: "m", name: "iPhone Microphone", isPhone: true, rate: 48000, latency: 0)]
        m.micOn = true
        m.micLatencyMs = 165...362
        m.mic.together = false
        m.meters.mic = 0.4
        m.selected = "a"
        m.status = "Playing on 3 speakers"
        m.meters.levels = ["a": 0.5, "b": 0.35, "c": 0.2]
        return m
    }
}
