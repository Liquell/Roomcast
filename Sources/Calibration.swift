// Speakers play short signals in turn; the Mac's microphone measures when each one arrives and how loud it is.
import Accelerate
import CoreAudio
import Foundation

enum Chirp {
    static let length = 0.06      // s
    static let slot = 0.9         // time per speaker
    static let cycles = 4
    static func total(_ speakers: Int) -> Double { Double(speakers * cycles) * slot }

    static func value(_ t: Double) -> Double {
        guard t >= 0, t < length else { return 0 }
        let phase = 2 * Double.pi * (1500 * t + 4500 * t * t / (2 * length))
        return sin(phase) * (0.5 - 0.5 * cos(2 * Double.pi * t / length))
    }
}

/// Pink noise from 300 Hz to 5 kHz, where hearing is sensitive and small speakers still play.
enum Noise {
    static let length = 0.65      // s
    static let slot = 0.9
    static let cycles = 3
    static let level = 0.06       // RMS
    static func total(_ slots: Int) -> Double { Double(slots * cycles) * slot }

    private static let rate = 48000.0
    private static let table: [Float] = {
        // Equal power per octave: tones evenly spaced on a logarithmic scale, with fixed scattered phases.
        let tones = 160
        var sum = [Double](repeating: 0, count: Int(length * rate) + 2)
        for k in 0..<tones {
            let f = 300 * pow(5000.0 / 300, (Double(k) + 0.5) / Double(tones))
            let phase = 2 * .pi * (Double(k * k) * 0.6180339887).truncatingRemainder(dividingBy: 1)
            for i in sum.indices { sum[i] += sin(2 * .pi * f * Double(i) / rate + phase) }
        }
        let rms = (sum.reduce(0) { $0 + $1 * $1 } / Double(sum.count)).squareRoot()
        return sum.enumerated().map { i, v in
            let t = Double(i) / rate
            return Float(v / rms * level * max(0, min(1, min(t, length - t) / 0.03)))
        }
    }()
    /// Computes the table ahead of time, not on the playback thread.
    static func prepare() { _ = table.count }

    static func value(_ t: Double) -> Float {
        guard t >= 0, t < length else { return 0 }
        let x = t * rate, i = Int(x), f = Float(x - Double(i))
        return table[i] + (table[i + 1] - table[i]) * f
    }
}

enum Analyzer {
    /// Loudness of each speaker as heard by the microphone (RMS). quiet: slots when nothing plays.
    /// lag is how long after the expected moment the sound arrives.
    static func levels(_ x: [Float], rate: Double, starts: [[Double]], quiet: [Double], lag: Double, names: [String]) throws -> [Double] {
        guard let top = x.map({ abs($0) }).max(), top > 0.00001 else { throw AudioError(text: "the microphone hears nothing") }
        guard top < 0.99 else { throw AudioError(text: "it is too loud for the microphone. Turn it down and try again") }
        // Fan and street rumble below the signal would distort the result.
        let y = highPass(highPass(x, rate: rate), rate: rate)
        func power(_ t: Double) -> Double? {
            let from = Int((t + lag + 0.1) * rate), to = Int((t + lag + Noise.length - 0.05) * rate)
            guard from >= 0, to <= y.count else { return nil }
            return y[from..<to].reduce(0.0) { $0 + Double($1) * Double($1) } / Double(to - from)
        }
        func middle(_ v: [Double]) -> Double { v.sorted()[v.count / 2] }
        let silence = quiet.compactMap(power)
        guard silence.count == Noise.cycles else { throw AudioError(text: "the microphone recording is too short") }
        let background = middle(silence)
        return try zip(starts, names).map { times, name in
            let found = times.compactMap(power)
            guard found.count == Noise.cycles else { throw AudioError(text: "the microphone recording is too short") }
            let median = middle(found)
            guard median > background * 4 else { throw AudioError(text: "“\(name)” is too quiet or the room is noisy") }
            // Two of three measurements must agree within 1 dB.
            guard middle(found.map { abs(10 * log10($0 / median)) }) < 1 else { throw AudioError(text: "“\(name)” is unstable. Try again in a quiet room") }
            return (median - background).squareRoot()
        }
    }

    /// Second-order high-pass at 200 Hz.
    private static func highPass(_ x: [Float], rate: Double) -> [Float] {
        let w = 2 * Double.pi * 200 / rate, alpha = sin(w) / 2.squareRoot(), c = cos(w), a0 = 1 + alpha
        let b0 = (1 + c) / 2 / a0, b1 = -(1 + c) / a0, a1 = -2 * c / a0, a2 = (1 - alpha) / a0
        var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
        return x.map { s in
            let v = Double(s), out = b0 * v + b1 * x1 + b0 * x2 - a1 * y1 - a2 * y2
            x2 = x1; x1 = v; y2 = y1; y1 = out
            return Float(out)
        }
    }

    static func mean(_ v: [Double]) -> Double { v.reduce(0, +) / Double(v.count) }

    /// Bluetooth speakers shift by up to 20 ms in the first seconds of playback; later they only wander by a few ms.
    static func settling(_ found: [Double]) -> Bool {
        let half = found.count / 2
        return half > 0 && abs(mean(Array(found.suffix(half))) - mean(Array(found.prefix(half)))) > 0.004
    }

    /// Lags of each speaker in seconds, one per signal. starts[k][c] is the expected moment in seconds from the start of the recording.
    static func lags(_ x: [Float], rate: Double, starts: [[Double]], names: [String]) throws -> [[Double]] {
        guard let top = x.map({ abs($0) }).max(), top > 0.00001 else {
            throw AudioError(text: "The microphone hears nothing. Check System Settings > Privacy & Security > Microphone")
        }
        let n = Int(Chirp.length * rate)
        let count = x.count - n
        guard count > 0 else { throw AudioError(text: "The microphone recording is too short") }
        let template = (0..<n).map { Float(Chirp.value(Double($0) / rate)) }
        var c = [Float](repeating: 0, count: count)
        vDSP_conv(x, 1, template, 1, &c, 1, vDSP_Length(count), vDSP_Length(n))
        c = c.map { abs($0) }
        let reach = Int(0.008 * rate)

        return try zip(starts, names).map { times, name in
            var found: [Double] = []
            for t in times {
                let from = Int(t * rate), to = Int((t + Chirp.slot - 0.05) * rate)
                guard from >= 0, to < count else { continue }
                let peak = (from..<to).max { c[$0] < c[$1] }!
                let typical = c[from..<to].sorted()[(to - from) / 2]
                guard c[peak] > typical * 10 else { continue }
                // Direct sound arrives before reflections from the walls.
                let first = (max(from + 1, peak - reach)...max(from + 1, peak)).first {
                    c[$0] >= c[peak] * 0.8 && c[$0] >= c[$0 - 1] && c[$0] >= c[$0 + 1]
                } ?? peak
                found.append(Double(first) / rate - t)
            }
            guard found.count >= 3 else { throw AudioError(text: "The microphone can barely hear “\(name)”. Turn it up or move the Mac closer") }
            let median = found.sorted()[found.count / 2]
            // Slow Bluetooth drift is normal and gets averaged; a stray noise is not.
            found.removeAll { abs($0 - median) > 0.02 }
            guard found.count >= 3 else { throw AudioError(text: "The measurement of “\(name)” is unstable. Try again in a quiet room") }
            return found
        }
    }
}

/// Records one microphone channel, tied to the Mac's clock.
final class Recorder {
    private let capacity: Int
    private let data: UnsafeMutablePointer<Float>
    private(set) var count = 0
    private(set) var startHost = 0.0
    private var procID: AudioDeviceIOProcID?
    private let device: AudioObjectID
    private let loop: Bool
    private var latest = (count: 0, host: 0.0)
    let rate: Double

    /// loop: keep only the latest seconds, for listening without an end.
    init(device: AudioObjectID, seconds: Double, loop: Bool = false) {
        self.device = device
        self.loop = loop
        let r = nominalRate(device)
        rate = r > 0 ? r : 48000
        capacity = Int(seconds * rate)
        data = .allocate(capacity: capacity)
        data.initialize(repeating: 0, count: capacity)
    }
    deinit { stop(); data.deallocate() }

    func start() throws {
        try check(AudioDeviceCreateIOProcIDWithBlock(&procID, device, nil) { [unowned self] _, input, time, _, _ in
            let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            guard let buffer = list.first, let src = buffer.mData?.assumingMemoryBound(to: Float.self) else { return }
            if self.count == 0 { self.startHost = HostClock.seconds(time.pointee) }
            let ch = max(1, Int(buffer.mNumberChannels))
            if self.loop {
                let n = Int(buffer.mDataByteSize) / 4 / ch
                for i in 0..<n { self.data[(self.count + i) % self.capacity] = src[i * ch] }
                self.latest = (self.count, HostClock.seconds(time.pointee))
                self.count += n
                return
            }
            let frames = min(Int(buffer.mDataByteSize) / 4 / ch, self.capacity - self.count)
            for i in 0..<max(0, frames) { self.data[self.count + i] = src[i * ch] }
            self.count += max(0, frames)
        }, "Microphone")
        try check(AudioDeviceStart(device, procID), "Starting the microphone")
    }

    func stop() {
        guard let procID else { return }
        AudioDeviceStop(device, procID)
        AudioDeviceDestroyIOProcID(device, procID)
        self.procID = nil
    }

    /// The last seconds of a looped recording and the moment they begin.
    func last(_ seconds: Double) -> ([Float], Double)? {
        // The recording thread may be changing the pair right now: take it only when two reads agree.
        var a = latest, b = latest
        for _ in 0..<100 where a != b || a.count == 0 { usleep(200); a = latest; usleep(200); b = latest }
        let n = Int(seconds * rate)
        guard a == b, a.count >= n, HostClock.now - a.host < 1 else { return nil }
        return ((a.count - n..<a.count).map { data[$0 % capacity] }, a.host - Double(n) / rate)
    }

    var samples: [Float] { Array(UnsafeBufferPointer(start: data, count: count)) }
}

/// The Mac's own microphone: a speaker's mic would switch it to call mode.
func builtInMicrophone() -> AudioObjectID? {
    readIDs(systemObject, address(kAudioHardwarePropertyDevices)).first { id in
        readValue(id, address(kAudioDevicePropertyTransportType), UInt32(0)) == kAudioDeviceTransportTypeBuiltIn
            && !readIDs(id, address(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput)).isEmpty
    }
}

/// Plays a test signal while recording. Returns the recording and the moment the signal began, in seconds from its start.
func record(_ timeline: Timeline, _ kind: TestSignal, slots: Int, seconds: Double, microphone: AudioObjectID? = nil) throws -> (Recorder, Double) {
    guard let mic = microphone ?? builtInMicrophone() else { throw AudioError(text: "Mac microphone not found. Open the laptop lid") }
    let recorder = Recorder(device: mic, seconds: seconds + 14)
    try recorder.start()
    defer { recorder.stop(); timeline.setTest(.none) }
    // An iPhone needs a few seconds to start sending audio.
    for _ in 0..<(microphone == nil ? 60 : 200) where recorder.count == 0 { usleep(50_000) }
    guard recorder.count > 0 else { throw AudioError(text: "The microphone did not start") }
    timeline.setTest(kind, slots: slots)
    let beginHost = timeline.host(of: timeline.testStart)
    Thread.sleep(forTimeInterval: seconds + 1.2)
    return (recorder, beginHost - recorder.startHost)
}

/// Blocks the thread; do not call on the main one. Speakers must already have testSlot 0, 1, 2…
func measureLags(_ timeline: Timeline, names: [String], microphone: AudioObjectID? = nil) throws -> [[Double]] {
    let (recorder, begin) = try record(timeline, .chirp, slots: names.count, seconds: Chirp.total(names.count), microphone: microphone)
    let starts = names.indices.map { k in (0..<Chirp.cycles).map { c in begin + Double(c * names.count + k) * Chirp.slot } }
    let lags = try Analyzer.lags(recorder.samples, rate: recorder.rate, starts: starts, names: names)
    if CommandLine.arguments.contains("--log") {
        for (name, found) in zip(names, lags) { print("lags of \(name), ms:", found.map { String(format: "%.1f", $0 * 1000) }.joined(separator: " ")) }
    }
    return lags
}

/// The same for loudness. The last slot of each cycle stays silent to measure the background noise.
func measureLevels(_ timeline: Timeline, names: [String], lag: Double, microphone: AudioObjectID? = nil) throws -> [Double] {
    let slots = names.count + 1
    let (recorder, begin) = try record(timeline, .noise, slots: slots, seconds: Noise.total(slots), microphone: microphone)
    let starts = (0..<slots).map { k in (0..<Noise.cycles).map { c in begin + Double(c * slots + k) * Noise.slot } }
    return try Analyzer.levels(recorder.samples, rate: recorder.rate, starts: Array(starts.dropLast()), quiet: starts[slots - 1], lag: lag, names: names)
}
