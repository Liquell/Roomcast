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
    private var glide = false
    private var reached = 0.0                 // playback thread: the delay right now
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

    /// slowly: change the speed by 0.2% until the new delay is reached. Not audible, unlike a jump.
    func setDelay(_ seconds: Double, slowly: Bool = false) {
        guard abs(seconds - delay) > 1e-6 else { return }
        glide = slowly
        delay = seconds
        if slowly { return }
        generation.wrappingAdd(1, ordering: .releasing)
    }

    /// Prepares a buffer of `frames` frames, the first of which reaches the device at `host`.
    func begin(host: Double, frames: Int) {
        var glided = 0.0
        if glide && started && !jumping {
            let most = 0.002 * Double(frames) / rate
            glided = max(-most, min(most, delay - reached))
        } else if !glide || !started { reached = delay }
        let wanted = timeline.index(at: host - reached)
        reached += glided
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
        step = ratio * (1 + correction) - glided * timeline.rate / Double(frames)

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
    func sample() -> (l: Float, r: Float) { sample(timeline.ring) }

    @inline(__always)
    func sample(_ ring: UnsafeMutablePointer<Float>) -> (l: Float, r: Float) {
        let taps = Reader.taps, half = taps / 2, mask = Timeline.mask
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

/// Turns stereo into one rear channel: what left and right share in full, and what differs between them a bit lower.
/// Rear sound mixed down to stereo usually ends up in both channels at once, so it must be louder than sound from
/// one side. The two parts are 90° apart in phase: nothing cancels out, and left and right come out equally loud.
final class RearFilter {
    // All-pass pairs with a 90° difference across the audible range (Olli Niemitalo's coefficients).
    private static let midCoefficients: [Float] = [0.6923878, 0.9360654322959, 0.9882295226860, 0.9987488452737]
    private static let sideCoefficients: [Float] = [0.4021921162426, 0.8561710882420, 0.9722909545651, 0.9952884791278]
    static let sideLevel: Float = 0.7

    // Per section: squared coefficient, two past inputs, two past outputs
    private let state = UnsafeMutablePointer<Float>.allocate(capacity: 8 * 5)
    private var held: Float = 0

    init() {
        state.initialize(repeating: 0, count: 40)
        for k in 0..<4 {
            state[k * 5] = RearFilter.midCoefficients[k] * RearFilter.midCoefficients[k]
            state[(k + 4) * 5] = RearFilter.sideCoefficients[k] * RearFilter.sideCoefficients[k]
        }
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
        return m + pass(side, 4) * RearFilter.sideLevel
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
    /// Music louder than this is turned down for a moment instead of being cut off, which would crackle.
    static let ceiling: Float = 0.98

    private let timeline: Timeline
    private let music: Reader
    let rate: Double

    // Parameters set on the main thread
    var mix = Mix()
    var gain: Float = 1
    var rear = false
    /// Leave most of the shared deep bass to the rear speaker, which has the better subwoofer.
    var lessBass = false
    /// How a rear speaker mixes the rear pair in surround mode.
    var backMix: (l: Float, r: Float) = (0.7071, 0.7071)
    let equalizer: Equalizer
    /// Which marker noise to add for keeping sync; -1 for none.
    var marker = -1
    var micGain: Float = 0
    var testSlot = -1
    /// The microphone is switched on the fly, so the playback thread only sees an atomic pointer.
    private let micPointer = Atomic<UnsafeMutableRawPointer?>(nil)
    private(set) var mic: Reader?

    // Playback thread state
    private var current = Mix(a: 0, b: 0, c: 0, d: 0)
    private let rearFilter = RearFilter()
    private var rearCurrent: Float = 0
    private let bassEven: BassShare, bassOdd: BassShare
    private var cutCurrent: Float = 0
    private var levelCurrent: Float = 0
    private var discreteCurrent: Float = 0
    private var micCurrent: Float = 0
    private var micEnvelope: Float = 0
    private var limiter: Float = 0
    private var markLow: (Float, Float) = (0, 0)
    private var markEnvelope: Float = 0

    // For the interface and tests
    private(set) var callbacks = 0
    private(set) var peak: Float = 0
    var loudest: Float = 0       // since the last --log line
    var underruns: Int { music.underruns }
    var jumps: Int { music.jumps }
    var errorMs: Double { music.errorMs }
    var correctionPPM: Double { music.correctionPPM }
    var delay: Double { music.delay }
    var need: Double { music.need }
    /// Largest delay needed since the last call.
    func takeNeed() -> Double { defer { music.need = 0 }; return music.need }
    var record: UnsafeMutablePointer<Float>?
    var recordSize = 0
    var recorded = 0
    var silent = false

    init(timeline: Timeline, rate: Double) {
        self.timeline = timeline
        self.rate = rate
        music = Reader(timeline: timeline, rate: rate)
        bassEven = BassShare(rate: rate)
        bassOdd = BassShare(rate: rate)
        equalizer = Equalizer(rate: rate)
    }

    func setDelay(_ seconds: Double, slowly: Bool = false) { music.setDelay(seconds, slowly: slowly) }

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
        equalizer.begin(frames: frames)
        let voice = micPointer.load(ordering: .acquiring).map { Unmanaged<Reader>.fromOpaque($0).takeUnretainedValue() }
        voice?.begin(host: host, frames: frames)
        let kind = timeline.testKind.load(ordering: .acquiring)
        let slot = testSlot

        // While measuring, a speaker plays at the same level regardless of its slider.
        let level: Float = silent ? 0 : (kind == TestSignal.chirp.rawValue || kind == TestSignal.noise.rawValue || kind == TestSignal.sweep.rawValue ? 1 : gain)
        let target = Mix(a: mix.a * level, b: mix.b * level, c: mix.c * level, d: mix.d * level)
        let from = current
        let rearFrom = rearCurrent, rearTarget: Float = rear ? 1 : 0, levelFrom = levelCurrent
        let discreteFrom = discreteCurrent, discreteTarget: Float = timeline.surround?.active == true ? 1 : 0, back = timeline.back, backMix = backMix
        let cutFrom = cutCurrent, cutTarget: Float = lessBass && !rear ? 1 : 0
        let micFrom = micCurrent, micTarget: Float = silent || voice == nil ? 0 : micGain
        let release = Float(exp(-1 / (0.15 * rate)))
        let scale = 1 / Float(frames)
        let mark = marker, marks = Marker.tables
        let markFilter = Float(1 - exp(-2 * .pi * 2000 / rate)), markAttack = Float(1 - exp(-1 / (0.003 * rate))), markRelease = Float(1 - exp(-1 / (0.05 * rate)))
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
                if cutFrom + cutTarget > 0 {
                    let cut = cutFrom + (cutTarget - cutFrom) * t
                    let both = (l + r) * (levelFrom + (level - levelFrom) * t)
                    even += (bassEven.process(even, opposite: both - even) - even) * cut
                    odd += (bassOdd.process(odd, opposite: both - odd) - odd) * cut
                }
                if rearFrom + rearTarget > 0 {
                    // The mix is mono here, so the even output already is the middle of the rear channel.
                    var v = rearFilter.process(mid: even, side: (l - r) * 0.5 * (levelFrom + (level - levelFrom) * t))
                    if let back, discreteFrom + discreteTarget > 0 {
                        // Real rear channels replace the one made from stereo.
                        let s = music.sample(back)
                        let real = (s.l * backMix.l + s.r * backMix.r) * (levelFrom + (level - levelFrom) * t)
                        v += (real - v) * (discreteFrom + (discreteTarget - discreteFrom) * t)
                    }
                    let part = rearFrom + (rearTarget - rearFrom) * t
                    even += (v - even) * part
                    odd += (v - odd) * part
                }
                (even, odd) = equalizer.process((even * fade, odd * fade))
                limiter = max(abs(even), abs(odd), limiter * release)
                if limiter > SpeakerOutput.ceiling { even *= SpeakerOutput.ceiling / limiter; odd *= SpeakerOutput.ceiling / limiter }
                if mark >= 0, let marks {
                    // Loudness above 2 kHz: bass would not hide the noise.
                    let x = (even + odd) * 0.5
                    markLow.0 += (x - markLow.0) * markFilter
                    markLow.1 += (x - markLow.0 - markLow.1) * markFilter
                    let high = abs(x - markLow.0 - markLow.1)
                    markEnvelope += (high - markEnvelope) * (high > markEnvelope ? markAttack : markRelease)
                    let v = Marker.value(marks, mark, at: music.position) * markEnvelope * Marker.level * fade
                    even += v; odd += v
                }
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
        cutCurrent = cutTarget
        discreteCurrent = discreteTarget
        levelCurrent = level
        micCurrent = micTarget
        peak = top
        loudest = max(loudest, top)
    }
}
