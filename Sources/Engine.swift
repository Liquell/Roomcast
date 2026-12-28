import CoreAudio
import Foundation

/// Captures system audio and distributes it to any number of speakers.
final class Engine {
    enum Source { case silence, system, surround(AudioObjectID), process(AudioObjectID) }
    /// Margin that lets captured audio reach the fastest speaker in time.
    static let headroom = 0.07

    final class Running {
        let device: OutputDevice
        let output: SpeakerOutput
        let started = HostClock.now
        var proc: AudioDeviceIOProcID?
        // Margin the microphone needs: recent measurements and the chosen delay
        var needs: [Double] = []
        var floor = 0.0
        init(_ device: OutputDevice, _ output: SpeakerOutput) { self.device = device; self.output = output }
    }

    private(set) var timeline: Timeline?
    private(set) var outputs: [String: Running] = [:]
    private var tapID = unknownObject
    private var captureID = unknownObject
    private var loopID = unknownObject
    private var captureProc: AudioDeviceIOProcID?
    private(set) var micTimeline: Timeline?
    private(set) var micDevice: InputDevice?
    private(set) var micPeak: Float = 0
    private var micProc: AudioDeviceIOProcID?

    var problems: Int { outputs.values.reduce(timeline?.resyncs ?? 0) { $0 + $1.output.underruns + $1.output.jumps } }

    func start(source: Source = .system) throws {
        stop()
        HostClock.prepare()
        do {
            switch source {
            case .silence:
                timeline = Timeline(rate: 48000)
            case .process(let id):
                try capture(CATapDescription(stereoMixdownOfProcesses: [id]))
            case .surround(let id):
                try listen(id)
            case .system:
                // Without excluding ourselves, our own output would loop back.
                guard let me = processObject(getpid()) else {
                    throw AudioError(text: "Could not exclude the app's own sound from capture")
                }
                try capture(CATapDescription(stereoGlobalTapButExcludeProcesses: [me]))
            }
        } catch { stop(); throw error }
    }

    /// Surround needs no process tap: apps play into the virtual device, and its input has every channel.
    private func listen(_ id: AudioObjectID) throws {
        let labels = SurroundDevice.prepare(id), rate = nominalRate(id)
        guard rate > 0 else { throw AudioError(text: "Unknown surround sample rate") }
        let timeline = Timeline(rate: rate, surround: SurroundMix(labels: labels, rate: rate))
        self.timeline = timeline
        try check(AudioDeviceCreateIOProcIDWithBlock(&captureProc, id, nil) { _, input, time, _, _ in
            let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            if let b = list.first { timeline.write(b, host: HostClock.seconds(time.pointee)) }
        }, "Surround stream")
        loopID = id
        try check(AudioDeviceStart(id, captureProc), "Starting surround capture")
    }

    private func capture(_ tap: CATapDescription) throws {
        tap.name = "Roomcast"
        tap.isPrivate = true
        tap.muteBehavior = .mutedWhenTapped
        try check(AudioHardwareCreateProcessTap(tap, &tapID), "System audio capture")
        let desc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Roomcast Capture",
            kAudioAggregateDeviceUIDKey: "roomcast-capture-" + UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapListKey: [
                [kAudioSubTapUIDKey: tap.uuid.uuidString, kAudioSubTapDriftCompensationKey: false] as [String: Any]
            ],
        ]
        try check(AudioHardwareCreateAggregateDevice(desc as CFDictionary, &captureID), "Capture device")
        for _ in 0..<40 where readIDs(captureID, address(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput)).isEmpty {
            usleep(50_000)
        }
        var rate = nominalRate(captureID)
        if rate <= 0 { rate = readValue(tapID, address(kAudioTapPropertyFormat), AudioStreamBasicDescription())?.mSampleRate ?? 0 }
        guard rate > 0 else { throw AudioError(text: "Unknown system audio sample rate") }
        let timeline = Timeline(rate: rate)
        self.timeline = timeline
        try check(AudioDeviceCreateIOProcIDWithBlock(&captureProc, captureID, nil) { _, input, time, _, _ in
            let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            if let b = list.last { timeline.write(b, host: HostClock.seconds(time.pointee)) }
        }, "Capture stream")
        try check(AudioDeviceStart(captureID, captureProc), "Starting capture")
    }

    /// Adds and removes speakers on the fly without interrupting the others. Returns errors by UID.
    func sync(_ devices: [OutputDevice]) -> [String: String] {
        guard let timeline else { return [:] }
        var errors: [String: String] = [:]
        for (uid, running) in outputs {
            let now = devices.first { $0.uid == uid }
            if now?.id != running.device.id || now?.rate != running.device.rate { remove(uid) }
        }
        for device in devices where outputs[device.uid] == nil {
            guard device.rate > 0 else { errors[device.uid] = "Unknown sample rate"; continue }
            let output = SpeakerOutput(timeline: timeline, rate: device.rate)
            let running = Running(device, output)
            var status = AudioDeviceCreateIOProcIDWithBlock(&running.proc, device.id, nil) { _, _, _, data, time in
                output.render(UnsafeMutableAudioBufferListPointer(data), host: HostClock.seconds(time.pointee))
            }
            if status == noErr { status = AudioDeviceStart(device.id, running.proc) }
            if let micTimeline { attachMic(running, micTimeline) }
            outputs[device.uid] = running
            if status != noErr { remove(device.uid); errors[device.uid] = "Failed to start (\(status))" }
        }
        return errors
    }

    private func remove(_ uid: String) {
        guard let running = outputs.removeValue(forKey: uid), let proc = running.proc else { return }
        AudioDeviceStop(running.device.id, proc)
        AudioDeviceDestroyIOProcID(running.device.id, proc)
    }

    // MARK: Microphone

    func startMic(_ device: InputDevice) throws {
        stopMic()
        guard device.rate > 0 else { throw AudioError(text: "Unknown microphone sample rate") }
        let timeline = Timeline(rate: device.rate)
        setBuffer(device.id, 128)
        try check(AudioDeviceCreateIOProcIDWithBlock(&micProc, device.id, nil) { [unowned self] _, input, time, _, _ in
            let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            guard let b = list.first, let data = b.mData?.assumingMemoryBound(to: Float.self) else { return }
            var top: Float = 0
            for i in 0..<Int(b.mDataByteSize) / 4 { top = max(top, abs(data[i])) }
            self.micPeak = max(top, self.micPeak * 0.97)
            timeline.write(b, host: HostClock.seconds(time.pointee))
        }, "Microphone")
        micDevice = device
        let status = AudioDeviceStart(device.id, micProc)
        if status != noErr { stopMic(); try check(status, "Starting the microphone") }
        micTimeline = timeline
        for r in outputs.values { attachMic(r, timeline) }
    }

    private func attachMic(_ r: Running, _ timeline: Timeline) {
        setBuffer(r.device.id, 256)
        r.output.setMic(timeline)
        r.needs = []; r.floor = 0
    }

    /// The microphone is on, but audio has not started yet or has stopped.
    var micWaiting: Bool {
        guard let t = micTimeline, t.live else { return true }
        return HostClock.now - t.host(of: Double(t.written.load(ordering: .acquiring))) > 1
    }

    func stopMic() {
        for r in outputs.values { r.output.setMic(nil) }
        if let micDevice, let micProc {
            AudioDeviceStop(micDevice.id, micProc)
            AudioDeviceDestroyIOProcID(micDevice.id, micProc)
        }
        micProc = nil; micDevice = nil; micTimeline = nil; micPeak = 0
    }

    /// Keeps the voice delay as low as possible without dropouts. Call about 15 times per second.
    /// offsets: how long each speaker waits for the slowest one; empty if each plays immediately.
    /// latency: actual speaker latency, if measured.
    /// Returns the lowest and highest mic-to-sound delay in seconds, or nil while still tuning.
    func tuneMic(offsets: [String: Double], extra: Double, gains: [String: Float], latency: [String: Double]) -> ClosedRange<Double>? {
        guard let micDevice, !micWaiting, !outputs.isEmpty else { return nil }
        for r in outputs.values {
            guard let reader = r.output.mic else { continue }
            let need = reader.need
            reader.need = 0
            // Above 0.4 s this is a stalled microphone, not a margin.
            guard need > 0, need < 0.4 else { continue }
            r.needs.append(need)
            if r.needs.count > 150 { r.needs.removeFirst() }
            guard r.needs.count >= 8, let worst = r.needs.max() else { continue }
            let wanted = worst + 0.002
            if wanted > r.floor || (r.needs.count == 150 && r.floor - wanted > 0.004) { r.floor = wanted }
        }
        guard outputs.values.allSatisfy({ $0.floor > 0 }) else { return nil }
        let base = outputs.map { $1.floor - (offsets[$0] ?? 0) }.max() ?? 0
        var totals: [Double] = []
        for (uid, r) in outputs {
            let delay = extra + (offsets.isEmpty ? r.floor : base + (offsets[uid] ?? 0))
            r.output.mic?.setDelay(delay)
            r.output.micGain = gains[uid] ?? 0
            totals.append(delay + (latency[uid] ?? r.device.latency) + micDevice.latency)
        }
        return totals.min()!...totals.max()!
    }

    func stop() {
        stopMic()
        for uid in Array(outputs.keys) { remove(uid) }
        if loopID != unknownObject, let captureProc {
            AudioDeviceStop(loopID, captureProc)
            AudioDeviceDestroyIOProcID(loopID, captureProc)
        }
        loopID = unknownObject
        if captureID != unknownObject {
            if let captureProc {
                AudioDeviceStop(captureID, captureProc)
                AudioDeviceDestroyIOProcID(captureID, captureProc)
            }
            AudioHardwareDestroyAggregateDevice(captureID)
        }
        if tapID != unknownObject { AudioHardwareDestroyProcessTap(tapID) }
        captureProc = nil
        captureID = unknownObject
        tapID = unknownObject
        timeline = nil
    }
}
