// Room correction: each speaker plays a sweep, a microphone at each seat records it, and filters tame the bass the room makes boom.
import CoreAudio
import Foundation

/// Rising tone from 25 Hz to 16 kHz, evenly on a logarithmic scale.
enum Sweep {
    static let length = 4.0       // s
    static let slot = 5.6         // the rest is for the room to fall silent
    static let low = 25.0, high = 16000.0
    static let level = 0.22
    static func total(_ speakers: Int) -> Double { Double(speakers) * slot }

    static func value(_ t: Double) -> Double {
        guard t >= 0, t < length else { return 0 }
        let k = log(high / low)
        return sin(2 * .pi * low * length / k * (exp(t / length * k) - 1)) * max(0, min(1, t / 0.08, (length - t) / 0.02))
    }
}

/// One speaker heard from one seat.
struct SeatResponse {
    var level: [Double]          // dB on Room.grid
    var noise: [Double]          // dB, the same scale
    var reverb: Double?          // s until the sound fades by 60 dB; nil if the room is too noisy to tell
}

enum RoomAnalyzer {
    /// 24 points per octave. Higher up the response changes from one head position to the next, so correcting it does harm.
    static let grid: [Double] = (0...Int(24 * log2(1000.0 / 30))).map { 30 * pow(2, Double($0) / 24) }
    static let lowest = 35.0, highest = 300.0
    static let deepest = 10.0     // dB, the largest cut

    /// x starts at the moment the sweep was sent; the sound may arrive up to 1 s later.
    static func response(_ x: ArraySlice<Float>, rate: Double, name: String) throws -> SeatResponse {
        guard let top = x.map({ abs($0) }).max(), top > 0.0001 else { throw AudioError(text: "The microphone hears nothing") }
        guard top < 0.99 else { throw AudioError(text: "“\(name)” is too loud for the microphone. Turn it down and try again") }
        let n = 1 << Int(ceil(log2((Sweep.slot + 2) * rate)))
        var yr = [Double](repeating: 0, count: n), yi = yr, sr = yr, si = yr
        for (k, v) in x.enumerated() where k < n { yr[k] = Double(v) }
        for k in 0..<min(n, Int(Sweep.length * rate) + 1) { sr[k] = Sweep.value(Double(k) / rate) }
        FFT.run(&yr, &yi); FFT.run(&sr, &si)
        let bin = rate / Double(n)
        var hr = [Double](repeating: 0, count: n), hi = hr, mr = hr, mi = hr
        let middle = pow(abs(sr[Int(1000 / bin)]), 2) + pow(si[Int(1000 / bin)], 2)
        for k in 0..<n {
            let f = Double(min(k, n - k)) * bin
            // Fades at the ends of the sweep, where nothing was played.
            let edge = max(0, min(1, (f - 18) / 10, (15000 - f) / 2000))
            guard edge > 0 else { continue }
            let p = sr[k] * sr[k] + si[k] * si[k] + middle * 1e-4
            hr[k] = (yr[k] * sr[k] + yi[k] * si[k]) / p * edge
            hi[k] = (yi[k] * sr[k] - yr[k] * si[k]) / p * edge
            if f > 500 && f < 2000 { mr[k] = hr[k]; mi[k] = hi[k] }
        }
        FFT.run(&hr, &hi, inverse: true); FFT.run(&mr, &mi, inverse: true)
        // The direct sound is the largest peak within the first second.
        let peak = (0..<Int(rate)).max { abs(hr[$0]) < abs(hr[$1]) }!
        let noiseRMS = (stride(from: n / 2, to: n / 2 + Int(rate), by: 1).reduce(0) { $0 + hr[$1] * hr[$1] } / rate).squareRoot()
        guard abs(hr[peak]) > noiseRMS * 12 else { throw AudioError(text: "The microphone can barely hear “\(name)”. Turn it up or make the room quieter") }

        let heard = spectrum(hr, from: peak - Int(0.005 * rate), rate: rate)
        // Before the direct sound there is only noise and distortion.
        let noise = spectrum(hr, from: peak - Int(0.41 * rate), rate: rate)
        return SeatResponse(level: heard, noise: noise, reverb: reverb(mr, peak: peak, rate: rate))
    }

    /// Level of 0.4 s of the impulse response on the grid, averaged over a sixth of an octave.
    private static func spectrum(_ h: [Double], from: Int, rate: Double) -> [Double] {
        let n = 1 << 17, length = Int(0.4 * rate), fade = length * 3 / 10, lead = Int(0.003 * rate)
        var re = [Double](repeating: 0, count: n), im = re
        for k in 0..<length {
            let out = k > length - fade ? 0.5 + 0.5 * cos(.pi * Double(k - length + fade) / Double(fade)) : 1
            re[k] = h[(from + k + h.count) % h.count] * out * min(1, Double(k) / Double(lead))
        }
        FFT.run(&re, &im)
        let bin = rate / Double(n)
        return grid.map { f in
            let a = Int(f * pow(2, -1.0 / 12) / bin), b = max(a, Int(f * pow(2, 1.0 / 12) / bin))
            var sum = 0.0
            for k in a...b { sum += re[k] * re[k] + im[k] * im[k] }
            return 10 * log10(sum / Double(b - a + 1) + 1e-20)
        }
    }

    /// Reverberation time at 500–2000 Hz from the fall between −5 and −25 dB.
    private static func reverb(_ h: [Double], peak: Int, rate: Double) -> Double? {
        let count = Int(1.2 * rate), quiet = Int(0.3 * rate), n = h.count
        let floor = (0..<quiet).reduce(0) { $0 + pow(h[(n / 2 + $1) % n], 2) } / Double(quiet)
        var left = 0.0, curve = [Double](repeating: 0, count: count)
        for k in stride(from: count - 1, through: 0, by: -1) { left += pow(h[(peak + k) % n], 2) - floor; curve[k] = max(left, 0) }
        guard curve[0] > 0 else { return nil }
        let db = curve.map { 10 * log10($0 / curve[0] + 1e-12) }
        guard let a = db.firstIndex(where: { $0 < -5 }), let b = db.firstIndex(where: { $0 < -25 }), b > a else { return nil }
        // The noise must be well below the part that is measured.
        guard floor * Double(b) < curve[0] * 0.01 else { return nil }
        return Double(b - a) / rate * 3
    }

    /// Average over a range of octaves, weighted towards the middle.
    static func smooth(_ v: [Double], octaves: Double) -> [Double] {
        let s = octaves * 24 / 2
        return v.indices.map { i in
            var sum = 0.0, weight = 0.0
            for k in v.indices { let w = exp(-0.5 * pow(Double(k - i) / s, 2)); sum += v[k] * w; weight += w }
            return sum / weight
        }
    }

    /// Filters that lower the peaks standing out at most seats. Dips are left alone: sound cancelled by the room
    /// cannot be brought back by playing louder. The comparison is with the speaker's own broad trend,
    /// so the microphone's gentle colouring does not matter.
    static func filters(_ seats: [SeatResponse]) -> [RoomBand] {
        guard !seats.isEmpty else { return [] }
        let normal = seats.map { s -> [Double] in
            let mean = zip(grid, s.level).filter { $0.0 > 100 }.map(\.1).reduce(0, +) / Double(grid.filter { $0 > 100 }.count)
            return s.level.map { $0 - mean }
        }
        let average = grid.indices.map { i in 10 * log10(normal.reduce(0) { $0 + pow(10, $1[i] / 10) } / Double(seats.count)) }
        var excess = zip(average, smooth(average, octaves: 2)).map(-)
        let own = normal.map { zip($0, smooth($0, octaves: 2)).map(-) }
        let usable = grid.indices.filter { i in
            grid[i] >= lowest && grid[i] <= highest
                && seats.allSatisfy { $0.level[i] > $0.noise[i] + 10 }
                && own.filter { $0[i] > 1 }.count * 2 > seats.count
        }
        var result: [RoomBand] = []
        while result.count < Equalizer.roomBands {
            guard let i = usable.max(by: { excess[$0] < excess[$1] }), excess[i] > 2.5 else { break }
            let depth = min(deepest, excess[i])
            // The width that leaves the flattest result around the peak.
            let near = grid.indices.filter { abs($0 - i) <= 16 }
            func left(_ q: Double) -> Double {
                let b = RoomBand(frequency: grid[i], q: q, db: -depth)
                return near.reduce(0) { let e = excess[$1] + b.response(grid[$1]); return $0 + (e < 0 ? 3 * e * e : e * e) }
            }
            let q = [1.4, 2, 2.8, 4, 5.6, 8, 11].min { left($0) < left($1) }!
            let band = RoomBand(frequency: grid[i], q: q, db: -depth)
            // The same place twice means the filters stopped helping.
            if result.contains(where: { abs(log2($0.frequency / band.frequency)) < 0.06 }) { break }
            result.append(band)
            for k in excess.indices { excess[k] += band.response(grid[k]) }
        }
        return result
    }
}

/// Blocks the thread; do not call on the main one. Speakers must already have testSlot 0, 1, 2…
func measureRoom(_ timeline: Timeline, names: [String], microphone: AudioObjectID) throws -> [SeatResponse] {
    let (recorder, begin) = try record(timeline, .sweep, slots: names.count, seconds: Sweep.total(names.count), microphone: microphone)
    let x = recorder.samples
    return try names.enumerated().map { k, name in
        let from = Int((begin + Double(k) * Sweep.slot) * recorder.rate), to = from + Int((Sweep.slot + 0.05) * recorder.rate)
        guard from >= 0, to <= x.count else { throw AudioError(text: "The microphone recording is too short") }
        return try RoomAnalyzer.response(x[from..<to], rate: recorder.rate, name: name)
    }
}
