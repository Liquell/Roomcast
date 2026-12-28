// Tone controls, room correction filters and night mode.
import Foundation

/// Decibels added to each part of the sound.
struct Tone: Codable, Equatable {
    static let limit = 10.0
    var bass = 0.0, voice = 0.0, treble = 0.0
    var flat: Bool { self == Tone() }
}

/// What every speaker shares.
struct SoundSettings: Codable, Equatable {
    var tone = Tone()
    /// Quiet parts louder, loud parts quieter.
    var night = false
    /// Use the filters found by the room measurement.
    var room = true

    enum Preset: String, CaseIterable, Identifiable {
        case flat, movie, music, night
        var id: String { rawValue }
        var title: String { rawValue.capitalized }
        var tone: Tone {
            switch self {
            case .flat: Tone()
            case .movie: Tone(bass: 3, voice: 2, treble: 0)
            case .music: Tone(bass: 2, voice: 0, treble: 1)
            case .night: Tone(bass: 2, voice: 3, treble: 1)
            }
        }
    }
    /// The preset that matches the current settings; nil after manual changes.
    var preset: Preset? {
        get { Preset.allCases.first { $0.tone == tone && ($0 == .night) == night } }
        set { if let newValue { tone = newValue.tone; night = newValue == .night } }
    }
}

/// One filter of the room correction.
struct RoomBand: Codable, Equatable {
    var frequency: Double, q: Double, db: Double

    /// What the filter does at frequency f, in decibels.
    func response(_ f: Double, rate: Double = 48000) -> Double {
        let c = Equalizer.coefficients(.peak, f: frequency, q: q, db: db, rate: rate), w = 2 * Double.pi * f / rate
        func power(_ a: Double, _ b: Double, _ d: Double) -> Double {
            let re = a + b * cos(w) + d * cos(2 * w), im = b * sin(w) + d * sin(2 * w)
            return re * re + im * im
        }
        return 10 * log10(power(c.b0, c.b1, c.b2) / power(1, c.a1, c.a2))
    }
}

/// A chain of filters whose settings change smoothly during playback.
/// The main thread sets targets, the playback thread moves towards them: no locks, no allocation.
final class Equalizer {
    enum Kind { case low, peak, high }
    struct Coefficients { var b0 = 1.0, b1 = 0.0, b2 = 0.0, a1 = 0.0, a2 = 0.0 }
    private struct Band {
        var kind = Kind.peak
        var f = 1000.0, q = 1.0, db = 0.0
        var wantedF = 1000.0, wantedQ = 1.0, wantedDB = 0.0
        var on = false
        var c = Coefficients()
        var even = (0.0, 0.0), odd = (0.0, 0.0)
    }
    static let roomBands = 6
    static let bassFrequency = 100.0, voiceFrequency = 2200.0, trebleFrequency = 7000.0
    private static let count = 3 + roomBands
    private let bands = UnsafeMutablePointer<Band>.allocate(capacity: count)
    private let rate: Double

    init(rate: Double) {
        self.rate = rate
        bands.initialize(repeating: Band(), count: Equalizer.count)
        for (k, v) in [(Kind.low, Equalizer.bassFrequency, 0.707), (.peak, Equalizer.voiceFrequency, 0.7), (.high, Equalizer.trebleFrequency, 0.707)].enumerated() {
            bands[k].kind = v.0
            bands[k].f = v.1; bands[k].wantedF = v.1
            bands[k].q = v.2; bands[k].wantedQ = v.2
        }
    }
    deinit { bands.deallocate() }

    func set(_ tone: Tone, room: [RoomBand]) {
        for (k, db) in [tone.bass, tone.voice, tone.treble].enumerated() { bands[k].wantedDB = max(-15, min(15, db)) }
        for k in 0..<Equalizer.roomBands {
            // An unused filter keeps its frequency and fades to nothing.
            if k < room.count { bands[3 + k].wantedF = room[k].frequency; bands[3 + k].wantedQ = room[k].q }
            bands[3 + k].wantedDB = k < room.count ? max(-15, min(6, room[k].db)) : 0
        }
    }

    /// Moves every filter a little closer to its target, at most 30 dB per second.
    func begin(frames: Int) {
        let step = 30 * Double(frames) / rate
        for k in 0..<Equalizer.count {
            let b = bands + k
            let same = b.pointee.f == b.pointee.wantedF && b.pointee.q == b.pointee.wantedQ
            let goal = same ? b.pointee.wantedDB : 0   // the frequency changes only while the filter does nothing
            if b.pointee.db == goal {
                if !same { b.pointee.f = b.pointee.wantedF; b.pointee.q = b.pointee.wantedQ }
                if goal == 0 { b.pointee.on = false; b.pointee.even = (0, 0); b.pointee.odd = (0, 0) }
                continue
            }
            b.pointee.db += max(-step, min(step, goal - b.pointee.db))
            b.pointee.c = Equalizer.coefficients(b.pointee.kind, f: b.pointee.f, q: b.pointee.q, db: b.pointee.db, rate: rate)
            b.pointee.on = true
        }
    }

    @inline(__always)
    func process(_ x: (Float, Float)) -> (Float, Float) {
        var l = Double(x.0), r = Double(x.1)
        for k in 0..<Equalizer.count where bands[k].on {
            let b = bands + k, c = b.pointee.c
            let y = c.b0 * l + b.pointee.even.0
            b.pointee.even.0 = c.b1 * l - c.a1 * y + b.pointee.even.1
            b.pointee.even.1 = c.b2 * l - c.a2 * y
            l = y
            let z = c.b0 * r + b.pointee.odd.0
            b.pointee.odd.0 = c.b1 * r - c.a1 * z + b.pointee.odd.1
            b.pointee.odd.1 = c.b2 * r - c.a2 * z
            r = z
        }
        return (Float(l), Float(r))
    }

    /// Formulas from the Audio EQ Cookbook.
    static func coefficients(_ kind: Kind, f: Double, q: Double, db: Double, rate: Double) -> Coefficients {
        let a = pow(10, db / 40), w = 2 * Double.pi * f / rate, c = cos(w), alpha = sin(w) / (2 * q), k = 2 * a.squareRoot() * alpha
        let b0, b1, b2, a0, a1, a2: Double
        switch kind {
        case .peak:
            b0 = 1 + alpha * a; b1 = -2 * c; b2 = 1 - alpha * a
            a0 = 1 + alpha / a; a1 = -2 * c; a2 = 1 - alpha / a
        case .low:
            b0 = a * ((a + 1) - (a - 1) * c + k); b1 = 2 * a * ((a - 1) - (a + 1) * c); b2 = a * ((a + 1) - (a - 1) * c - k)
            a0 = (a + 1) + (a - 1) * c + k; a1 = -2 * ((a - 1) + (a + 1) * c); a2 = (a + 1) + (a - 1) * c - k
        case .high:
            b0 = a * ((a + 1) + (a - 1) * c + k); b1 = -2 * a * ((a - 1) + (a + 1) * c); b2 = a * ((a + 1) + (a - 1) * c - k)
            a0 = (a + 1) - (a - 1) * c + k; a1 = 2 * ((a - 1) - (a + 1) * c); a2 = (a + 1) - (a - 1) * c - k
        }
        return Coefficients(b0: b0 / a0, b1: b1 / a0, b2: b2 / a0, a1: a1 / a0, a2: a2 / a0)
    }
}

/// Night mode. Works on the shared buffer, so every speaker changes together and the balance between them stays.
final class NightMode {
    var on = false               // set on the main thread
    private var amount: Float = 0
    private var power: Float = 0
    private let attack: Float, release: Float, blend: Float

    init(rate: Double) {
        attack = Float(1 - exp(-1 / (0.015 * rate)))
        release = Float(1 - exp(-1 / (0.6 * rate)))
        blend = Float(1 - exp(-1 / (0.3 * rate)))
    }

    /// Quiet speech gets 8 dB; above −30 dB every extra 10 dB comes out as 4. Near-silence is left alone so noise does not rise.
    static func gain(_ level: Float) -> Float {
        level < -60 ? 0 : level < -50 ? (level + 60) * 0.8 : level < -30 ? 8 : 8 - (level + 30) * 0.6
    }

    /// Gain for one frame, given its power.
    @inline(__always)
    func next(_ now: Float) -> Float {
        if !on && amount == 0 { return 1 }
        amount += ((on ? 1 : 0) - amount) * blend
        if !on && amount < 0.0005 { amount = 0; power = 0; return 1 }
        power += (now - power) * (now > power ? attack : release)
        return pow(10, NightMode.gain(10 * log10(power + 1e-9)) * amount / 20)
    }
}
