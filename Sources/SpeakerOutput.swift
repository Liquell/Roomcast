import CoreAudio
import Foundation
import Synchronization

/// Reads the Timeline at the speaker's pace with a given delay. Lives on the playback thread once set up.
final class Reader {
    static let taps = 32
    private static let phases = 512
    let timeline: Timeline
    let rate: Double
    private let table: UnsafeMutablePointer<Float>
    private let ratio: Double

    // Parameters set on the main thread
    private(set) var delay = 0.0              // s
    private let generation = Atomic<Int>(0)

    // Playback thread state
    private(set) var position = 0.0
    private var step = 1.0
    private var started = false
    private var jumping = false
    private var fadeIn = false
    private var fadeOut = false
    private var seenGeneration = 0
    private var smoothError = 0.0
    private var clockTrim = 0.0               // learned clock error of the speaker
    private var end = 0
    private var oldest = 0

    private(set) var underruns = 0
    private(set) var jumps = 0
    private(set) var errorMs = 0.0
    private(set) var correctionPPM = 0.0
    /// Smallest delay that would have had enough data. The main thread reads and resets it.
    var need = 0.0

    init(timeline: Timeline, rate: Double) {
        self.timeline = timeline
        self.rate = rate
        ratio = timeline.rate / rate
        let taps = Reader.taps, phases = Reader.phases
        table = .allocate(capacity: (phases + 1) * taps)
        let cutoff = min(1, rate / timeline.rate) * 0.95
        for p in 0...phases {
            let frac = Double(p) / Double(phases)
            var row = [Double](repeating: 0, count: taps)
            for k in 0..<taps {
                let x = Double(k - taps / 2 + 1) - frac
                let sinc = abs(x) < 1e-12 ? cutoff : sin(.pi * cutoff * x) / (.pi * x)
                let u = x / Double(taps / 2)
                row[k] = sinc * (abs(u) >= 1 ? 0 : 0.42 + 0.5 * cos(.pi * u) + 0.08 * cos(2 * .pi * u))
            }
            let sum = row.reduce(0, +)
            for k in 0..<taps { table[p * taps + k] = Float(row[k] / sum) }
        }
    }
    deinit { table.deallocate() }

    func setDelay(_ seconds: Double) {
        guard abs(seconds - delay) > 1e-6 else { return }
        delay = seconds
        generation.wrappingAdd(1, ordering: .releasing)
    }

    /// Prepares a buffer of `frames` frames, the first of which reaches the device at `host`.
    func begin(host: Double, frames: Int) {
        let wanted = timeline.index(at: host - delay)
        let version = generation.load(ordering: .acquiring)
        fadeIn = false; fadeOut = false
        if !started || jumping {
            position = wanted
            smoothError = 0
            started = true; jumping = false; fadeIn = true
            seenGeneration = version
        } else {
            let error = wanted - position
            let changed = version != seenGeneration
            if (changed && abs(error) > timeline.rate * 0.0001) || abs(error) > timeline.rate * 0.005 {
                if !changed { jumps &+= 1 }
                fadeOut = true; jumping = true
            } else {
                seenGeneration = version
                smoothError += (error - smoothError) * 0.1
            }
        }
        errorMs = smoothError / timeline.rate * 1000
        // Slow clock tracking: at most 0.05%, with no sudden changes.
        clockTrim = max(-4e-4, min(4e-4, clockTrim + smoothError * 3e-7 * Double(frames) / rate))
        let correction = max(-5e-4, min(5e-4, smoothError * 5e-6 + clockTrim))
        correctionPPM = correction * 1e6
        step = ratio * (1 + correction)

        let half = Reader.taps / 2
        end = timeline.written.load(ordering: .acquiring)
        oldest = max(0, end - Timeline.size + 4096)
        let missing = timeline.index(at: host) - Double(end)
        // No data although the source is running: a real dropout, not a pause.
        if Int(position + Double(frames) * step) + half + 1 > end && missing < timeline.rate * 0.1 { underruns &+= 1 }
        need = max(need, (missing + Double(frames) * ratio + Double(half + 2)) / timeline.rate)
    }

    /// Smooth transition when the delay changes; t goes from 0 to 1 within a buffer.
    @inline(__always)
    func fade(_ t: Float) -> Float { fadeIn ? t : fadeOut ? 1 - t : 1 }

    @inline(__always)
    func sample() -> (l: Float, r: Float) {
        let taps = Reader.taps, half = taps / 2, mask = Timeline.mask, ring = timeline.ring
        let base = Int(position.rounded(.down))
        guard base - half >= oldest && base + half < end else { return (0, 0) }
        let phase = (position - Double(base)) * Double(Reader.phases)
        let p = Int(phase), f = Float(phase - Double(p))
        let a = table + p * taps, b = a + taps
        var l: Float = 0, r: Float = 0
        for k in 0..<taps {
            let w = a[k] + (b[k] - a[k]) * f
            let j = (base + k - half + 1) & mask
            l += ring[j * 2] * w
            r += ring[j * 2 + 1] * w
        }
        return (l, r)
    }

    @inline(__always)
    func advance() { position += step }
}

/// Turns stereo into one rear channel: full bass, the centre at half level, and the ambience (what differs
/// between left and right) in full. The two parts are 90° apart in phase, so left and right come out about equally loud.
final class RearFilter {
    // All-pass pairs with a 90° difference across the audible range (Olli Niemitalo's coefficients).
    private static let midCoefficients: [Float] = [0.6923878, 0.9360654322959, 0.9882295226860, 0.9987488452737]
    private static let sideCoefficients: [Float] = [0.4021921162426, 0.8561710882420, 0.9722909545651, 0.9952884791278]
    static let centre: Float = 0.5

    // Per section: squared coefficient, two past inputs, two past outputs
    private let state = UnsafeMutablePointer<Float>.allocate(capacity: 8 * 5)
    private var held: Float = 0
    private var bass: Float = 0
    private let bassStep: Float

    init(rate: Double) {
        state.initialize(repeating: 0, count: 40)
        for k in 0..<4 {
            state[k * 5] = RearFilter.midCoefficients[k] * RearFilter.midCoefficients[k]
            state[(k + 4) * 5] = RearFilter.sideCoefficients[k] * RearFilter.sideCoefficients[k]
        }
        bassStep = Float(1 - exp(-2 * .pi * 150 / rate))
    }
    deinit { state.deallocate() }

    @inline(__always)
    private func pass(_ input: Float, _ first: Int) -> Float {
        var x = input
        for k in first..<first + 4 {
            let s = state + k * 5
            let y = s[0] * (x + s[4]) - s[2]
            s[2] = s[1]; s[1] = x; s[4] = s[3]; s[3] = y
            x = y
        }
        return x
    }

    @inline(__always)
    func process(mid: Float, side: Float) -> Float {
        let m = held
        held = pass(mid, 0)
        bass += (m - bass) * bassStep
        return m * RearFilter.centre + bass * (1 - RearFilter.centre) + pass(side, 4)
    }
}

/// Playback to one speaker: its own sample rate, delay, volume and left/right mix.
/// render runs in real time: no locks and no memory allocation.
final class SpeakerOutput {
    /// Which channel feeds the device's even (a, b) and odd (c, d) outputs.
    struct Mix: Equatable {
        var a: Float = 0.5, b: Float = 0.5, c: Float = 0.5, d: Float = 0.5
        static func mono(_ l: Double, _ r: Double) -> Mix { Mix(a: Float(l), b: Float(r), c: Float(l), d: Float(r)) }
        static let stereo = Mix(a: 1, b: 0, c: 0, d: 1)
    }
    /// The voice never exceeds this level, so accidental feedback is not deafening.
    static let micCeiling: Float = 0.7

    private let timeline: Timeline
    private let music: Reader
    let rate: Double

    // Parameters set on the main thread
    var mix = Mix()
    var gain: Float = 1
    var rear = false
    var micGain: Float = 0
    var testSlot = -1
    /// The microphone is switched on the fly, so the playback thread only sees an atomic pointer.
    private let micPointer = Atomic<UnsafeMutableRawPointer?>(nil)
    private(set) var mic: Reader?

    // Playback thread state
    private var current = Mix(a: 0, b: 0, c: 0, d: 0)
    private let rearFilter: RearFilter
    private var rearCurrent: Float = 0
    private var levelCurrent: Float = 0
    private var micCurrent: Float = 0
    private var micEnvelope: Float = 0

    // For the interface and tests
    private(set) var callbacks = 0
    private(set) var peak: Float = 0
    var underruns: Int { music.underruns }
    var jumps: Int { music.jumps }
    var errorMs: Double { music.errorMs }
    var correctionPPM: Double { music.correctionPPM }
    var record: UnsafeMutablePointer<Float>?
    var recordSize = 0
    var recorded = 0
    var silent = false

    init(timeline: Timeline, rate: Double) {
        self.timeline = timeline
        self.rate = rate
        music = Reader(timeline: timeline, rate: rate)
        rearFilter = RearFilter(rate: rate)
    }

    func setDelay(_ seconds: Double) { music.setDelay(seconds) }

    func setMic(_ source: Timeline?) {
        let old = mic
        mic = source.map { Reader(timeline: $0, rate: rate) }
        micGain = 0
        micPointer.store(mic.map { Unmanaged.passUnretained($0).toOpaque() }, ordering: .releasing)
        // The playback thread may still be using the old object.
        if let old { DispatchQueue.main.asyncAfter(deadline: .now() + 2) { withExtendedLifetime(old) {} } }
    }

    /// host: the moment the first frame of this buffer reaches the device.
    func render(_ output: UnsafeMutableAudioBufferListPointer, host: Double) {
        callbacks &+= 1
        guard let first = output.first, first.mNumberChannels > 0 else { return }
        let frames = Int(first.mDataByteSize) / 4 / Int(first.mNumberChannels)
        guard frames > 0 else { return }

        music.begin(host: host, frames: frames)
        let voice = micPointer.load(ordering: .acquiring).map { Unmanaged<Reader>.fromOpaque($0).takeUnretainedValue() }
        voice?.begin(host: host, frames: frames)
        let kind = timeline.testKind.load(ordering: .acquiring)
        let slot = testSlot

        // While measuring, a speaker plays at the same level regardless of its slider.
        let level: Float = silent ? 0 : (kind == TestSignal.chirp.rawValue || kind == TestSignal.noise.rawValue ? 1 : gain)
        let target = Mix(a: mix.a * level, b: mix.b * level, c: mix.c * level, d: mix.d * level)
        let from = current
        let rearFrom = rearCurrent, rearTarget: Float = rear ? 1 : 0, levelFrom = levelCurrent
        let micFrom = micCurrent, micTarget: Float = silent || voice == nil ? 0 : micGain
        let release = Float(exp(-1 / (0.15 * rate)))
        let scale = 1 / Float(frames)
        var top: Float = 0

        for i in 0..<frames {
            let t = Float(i) * scale
            let fade = music.fade(t)
            var even: Float, odd: Float
            if kind != 0, let v = timeline.testValue(kind, slot: slot, at: music.position) {
                if let record, recorded < recordSize { record[recorded] = v; recorded += 1 }
                even = v * level * fade; odd = even
            } else {
                let (l, r) = music.sample()
                if let record, recorded < recordSize { record[recorded] = l; recorded += 1 }
                even = l * (from.a + (target.a - from.a) * t) + r * (from.b + (target.b - from.b) * t)
                odd = l * (from.c + (target.c - from.c) * t) + r * (from.d + (target.d - from.d) * t)
                if rearFrom + rearTarget > 0 {
                    // The mix is mono here, so the even output already is the middle of the rear channel.
                    let v = rearFilter.process(mid: even, side: (l - r) * 0.5 * (levelFrom + (level - levelFrom) * t))
                    let part = rearFrom + (rearTarget - rearFrom) * t
                    even = max(-1, min(1, even + (v - even) * part))
                    odd = max(-1, min(1, odd + (v - odd) * part))
                }
                even *= fade; odd *= fade
                if let voice {
                    var v = voice.sample().l * voice.fade(t) * (micFrom + (micTarget - micFrom) * t)
                    micEnvelope = max(abs(v), micEnvelope * release)
                    if micEnvelope > SpeakerOutput.micCeiling { v *= SpeakerOutput.micCeiling / micEnvelope }
                    even = max(-1, min(1, even + v))
                    odd = max(-1, min(1, odd + v))
                }
            }
            top = max(top, max(abs(even), abs(odd)))
            for buffer in output {
                guard let dst = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
                let ch = Int(buffer.mNumberChannels)
                for c in 0..<ch { dst[i * ch + c] = c & 1 == 0 ? even : odd }
            }
            music.advance()
            voice?.advance()
        }
        current = target
        rearCurrent = rearTarget
        levelCurrent = level
        micCurrent = micTarget
        peak = top
    }
}
