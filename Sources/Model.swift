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
    @Published var autoVolume = true { didSet { changed() } }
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
    private let demo: Bool
    private var ready = false
    private var ticks = 0
    private var timer: Timer?
    private var saveWork: DispatchWorkItem?
    private var volumeListeners: [(AudioObjectID, AudioObjectPropertyListenerBlock)] = []
    private var linkedIDs: Set<AudioObjectID> = []

    private struct Saved: Codable {
        var speakers: [Speaker]
        var listener: Point
        var autoVolume: Bool?    // missing in layouts saved before 1.1
        var master: Double
        var mic: MicSettings?
    }

    init(demo: Bool = false) {
        self.demo = demo
        if demo { return }
        if let data = UserDefaults.standard.data(forKey: "layout"), let saved = try? JSONDecoder().decode(Saved.self, from: data) {
            speakers = saved.speakers
            listener = saved.listener
            autoVolume = saved.autoVolume ?? true
            master = saved.master
            mic = saved.mic ?? MicSettings()
        }
        refresh()
        ready = true
        changed()
        idleStatus()
        var a = address(kAudioHardwarePropertyDevices)
        AudioObjectAddPropertyListenerBlock(systemObject, &a, .main) { [weak self] _, _ in self?.refresh() }
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 15, repeats: true) { [weak self] _ in self?.tick() }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            self?.engine.stop()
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
                if list[i].kind != d.kind {
                    list[i].kind = d.kind
                    // Version 1.0 took a speaker in the headphone jack for the Mac's own speakers.
                    if d.kind == .wired { list[i].channel = .auto }
                }
            } else {
                list.append(newSpeaker(d, among: list, old: old))
            }
        }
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
        if s != speakers[i] { speakers[i] = s }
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
        if !aligning && !clicking { for uid in back { delays[uid, default: 0] += Placement.rearDelay } }
        delaysMs = delays.mapValues { $0 * 1000 }
        let balance = autoVolume ? Placement.balance(list, listener: listener) : [:]
        for s in list {
            guard let out = engine.outputs[s.uid]?.output else { continue }
            out.mix = Placement.mix(s, listener)
            out.rear = back.contains(s.uid)
            out.gain = s.muted ? 0 : Float(s.volume * master * (balance[s.uid] ?? 1))
            out.setDelay(Engine.headroom + (delays[s.uid] ?? 0))
        }
        guard !demo else { return }
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.saveNow() }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    private func saveNow() {
        guard ready else { return }
        let saved = Saved(speakers: speakers, listener: listener, autoVolume: autoVolume, master: master, mic: mic)
        if let data = try? JSONEncoder().encode(saved) { UserDefaults.standard.set(data, forKey: "layout") }
    }

    private func syncOutputs() {
        errors = engine.sync(active.compactMap { connected[$0.uid] })
        changed()
        linkVolumes()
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
            try engine.start()
            running = true
            syncOutputs()
        } catch {
            running = false
            status = error.localizedDescription
        }
    }

    func stop() {
        unlinkVolumes()
        engine.stop()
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

    private func tick() {
        guard running else { return }
        ticks += 1
        var levels: [String: Float] = [:]
        for (uid, r) in engine.outputs { levels[uid] = max(r.output.peak, (meters.levels[uid] ?? 0) * 0.8) }
        meters.levels = levels
        if micOn { tuneMic() }
        if ticks % 15 == 0 {
            if problems != engine.problems { problems = engine.problems }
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

    func align() {
        guard running, !aligning else { return }
        guard engine.outputs.count > 1 else { status = "Calibration needs at least two speakers"; return }
        clicking = false
        aligning = true
        status = "Waiting for microphone permission…"
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] ok in
            DispatchQueue.main.async {
                guard let self else { return }
                if ok {
                    self.equalizeVolumes()
                    // Bluetooth speakers take a moment to apply a new volume.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.alignStep(1) }
                } else {
                    self.finishAlign("Permission needed: System Settings > Privacy & Security > Microphone")
                }
            }
        }
    }

    private func finishAlign(_ text: String) {
        aligning = false
        status = text
    }

    private func alignStep(_ step: Int) {
        let list = active.filter { engine.outputs[$0.uid] != nil }
        guard running, let timeline = engine.timeline, list.count > 1 else { finishAlign("Calibration was interrupted"); return }
        for (k, s) in list.enumerated() { engine.outputs[s.uid]?.output.testSlot = k }
        let seconds = Int(Chirp.total(list.count) + 2)
        status = step == 1 ? "Measuring delay. Please stay quiet for about \(seconds) s…" : "Checking delay, about \(seconds) s more…"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try measureLags(timeline, names: list.map(\.name)) }
            DispatchQueue.main.async {
                guard let self else { return }
                guard self.running, self.engine.timeline === timeline else { self.finishAlign(self.status); return }
                switch result {
                case .failure(let error): self.finishAlign(error.localizedDescription)
                case .success(let lags): self.apply(lags, to: list.map(\.uid), step: step)
                }
            }
        }
    }

    private func apply(_ lags: [Double], to uids: [String], step: Int) {
        let spread = (lags.max()! - lags.min()!) * 1000
        let text = String(format: "%.1f", spread)
        if step > 1 && spread <= 1 { volumeStep("Delay aligned to \(text) ms", lag: lags.max()!); return }
        if step == 3 { volumeStep("Delay still \(text) ms apart, Bluetooth is drifting: try again", lag: lags.max()!); return }
        var list = speakers
        for (uid, lag) in zip(uids, lags) {
            guard let i = list.firstIndex(where: { $0.uid == uid }) else { continue }
            let distance = list[i].position.distance(to: listener)
            // The current delay with its trims becomes the measured one, plus the difference.
            list[i].calibration += list[i].trimMs / 1000 + (list[i].calibratedDistance - distance) / Placement.soundSpeed + lags.max()! - lag
            list[i].trimMs = 0
            list[i].calibratedDistance = distance
        }
        speakers = list
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.alignStep(step + 1) }
    }

    /// The Mac's own speakers are right next to its microphone, so they are balanced by distance only.
    private func volumeStep(_ timing: String, lag: Double) {
        let list = active.filter { engine.outputs[$0.uid] != nil && $0.kind != .builtIn }
        guard autoVolume, list.count > 1, let timeline = engine.timeline else { finishAlign(timing); return }
        for r in engine.outputs.values { r.output.testSlot = -1 }
        for (k, s) in list.enumerated() { engine.outputs[s.uid]?.output.testSlot = k }
        status = "Measuring volume, about \(Int(Noise.total(list.count + 1) + 2)) s more…"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try measureLevels(timeline, names: list.map(\.name), lag: lag) }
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
            list[i].volume = volume
        }
        speakers = list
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
            Speaker(uid: "a", name: "Left Speaker", kind: .bluetooth, enabled: true, position: Point(x: -1.5, y: 1), volume: 0.8),
            Speaker(uid: "b", name: "Right Speaker", kind: .bluetooth, enabled: true, position: Point(x: 1.9, y: 0.6)),
            Speaker(uid: "c", name: "MacBook Air Speakers", kind: .builtIn, enabled: true, position: Point(x: 0, y: 0.4), volume: 0.45, channel: .stereo),
            Speaker(uid: "d", name: "TV", kind: .other),
        ]
        m.running = true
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
