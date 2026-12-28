// Keeps speakers in sync while something plays. Each speaker adds its own very quiet noise that follows the loudness of the sound
// and hides under it. The Mac's microphone finds each noise in the room and so knows when each speaker is heard.
import Accelerate
import CoreAudio
import Foundation

enum Marker {
    static let length = 1 << 17          // 2.7 s at 48 kHz, then it repeats
    static let slots = 8
    static let low = 1500.0, high = 5000.0
    /// Share of the envelope of the sound above 2 kHz: roughly 29 dB below its RMS.
    static let level: Float = 0.03

    /// Separate noise for each speaker, RMS 1. Built on first use, never on the playback thread.
    private(set) static var tables: UnsafeMutablePointer<Float>?
    private static var tableRate = 0.0

    static func prepare(rate: Double) {
        guard tables == nil || tableRate != rate else { return }
        let all = UnsafeMutablePointer<Float>.allocate(capacity: slots * length)
        for k in 0..<slots { for (i, v) in noise(k, rate: rate).enumerated() { all[k * length + i] = v } }
        tableRate = rate
        tables = all     // an older table may still be playing, so it is left in memory
    }

    static func noise(_ slot: Int, rate: Double) -> [Float] {
        var seed = UInt64(slot + 1) &* 0x9E3779B97F4A7C15
        var re = [Double](repeating: 0, count: length), im = re
        // Random phase at every frequency of the band; the constant size makes the correlation peak sharp.
        for k in Int(low / rate * Double(length))...Int(high / rate * Double(length)) {
            seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17
            let p = Double(seed >> 11) / Double(1 << 53) * 2 * .pi
            re[k] = cos(p); im[k] = sin(p)
            re[length - k] = re[k]; im[length - k] = -im[k]
        }
        FFT.run(&re, &im, inverse: true)
        let rms = (re.reduce(0) { $0 + $1 * $1 } / Double(length)).squareRoot()
        return re.map { Float($0 / rms) }
    }

    @inline(__always)
    static func value(_ table: UnsafeMutablePointer<Float>, _ slot: Int, at position: Double) -> Float {
        let base = position.rounded(.down), i = Int(base) & (length - 1), f = Float(position - base)
        let t = table + slot * length
        return t[i] + (t[(i + 1) & (length - 1)] - t[i]) * f
    }
}

enum FFT {
    /// Complex, in place; the length must be a power of two.
    static func run(_ re: inout [Double], _ im: inout [Double], inverse: Bool = false) {
        let n = vDSP_Length(log2(Double(re.count)).rounded())
        let setup = vDSP_create_fftsetupD(n, FFTRadix(kFFTRadix2))!
        defer { vDSP_destroy_fftsetupD(setup) }
        re.withUnsafeMutableBufferPointer { r in
            im.withUnsafeMutableBufferPointer { i in
                var z = DSPDoubleSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                vDSP_fft_zipD(setup, &z, 1, n, FFTDirection(inverse ? kFFTDirection_Inverse : kFFTDirection_Forward))
            }
        }
        if inverse { let k = 1 / Double(re.count); for j in re.indices { re[j] *= k; im[j] *= k } }
    }
}

/// Collects pieces of the recording until every speaker stands out.
struct MarkerSearch {
    /// Pieces of 2.7 s behind one answer.
    static let pieces = 48
    let rate: Double
    private let marks: [([Double], [Double])]
    private var sums: [[Double]]
    private(set) var count = 0

    init(speakers: Int, rate: Double) {
        self.rate = rate
        marks = (0..<speakers).map { k in
            var re = Marker.noise(k, rate: rate).map(Double.init), im = [Double](repeating: 0, count: Marker.length)
            FFT.run(&re, &im)
            return (re, im)
        }
        sums = Array(repeating: [Double](repeating: 0, count: Marker.length), count: speakers)
    }

    /// x: Marker.length samples at the timeline's rate, the first one heard at timeline frame `start`.
    mutating func add(_ x: [Float], start: Int) {
        let n = Marker.length
        var re = [Double](repeating: 0, count: n), im = re
        for j in 0..<n { re[(start + j) & (n - 1)] = Double(x[j]) }
        FFT.run(&re, &im)
        let a = Int(Marker.low / rate * Double(n)), b = Int(Marker.high / rate * Double(n))
        for k in 0..<n where k < a || k > b { re[k] = 0; im[k] = 0 }
        FFT.run(&re, &im, inverse: true)
        // Even out the loudness, so quiet moments count as much as loud ones.
        let width = Int(0.02 * rate), size = zip(re, im).map { $0 * $0 + $1 * $1 }
        let typical = size.reduce(0, +) / Double(n)
        guard typical > 1e-14 else { return }
        var sum = (0..<width).reduce(0) { $0 + size[(n - width / 2 + $1) & (n - 1)] }
        for j in 0..<n {
            let g = 1 / (sum / Double(width) + typical * 1e-3).squareRoot()
            re[j] *= g; im[j] *= g
            sum += size[(j - width / 2 + width) & (n - 1)] - size[(j - width / 2 + n) & (n - 1)]
        }
        FFT.run(&re, &im)
        for s in marks.indices {
            var cr = [Double](repeating: 0, count: n), ci = cr
            for k in a...b {
                cr[k] = re[k] * marks[s].0[k] + im[k] * marks[s].1[k]
                ci[k] = im[k] * marks[s].0[k] - re[k] * marks[s].1[k]
            }
            FFT.run(&cr, &ci, inverse: true)
            for j in 0..<n { sums[s][j] += cr[j] * cr[j] + ci[j] * ci[j] }
        }
        count += 1
    }

    /// Seconds between the moment each speaker should play and the moment it is heard; nil if it does not stand out.
    func lags() -> [Double?] {
        sums.map { v in
            let reach = Int(1.0 * rate), half = Int(0.0004 * rate)
            var y = [Double](repeating: 0, count: reach)
            for j in half..<reach - half { y[j] = (j - half...j + half).reduce(0) { $0 + v[$1] } }
            let peak = y.indices.max { y[$0] < y[$1] }!, typical = y.sorted()[reach / 2]
            if CommandLine.arguments.contains("--log") { print("sync peak", Double(peak) / rate, y[peak] / typical) }
            guard y[peak] > typical * 1.6 else { return nil }
            // Direct sound arrives before reflections.
            let floor = typical + (y[peak] - typical) * 0.5
            let first = (max(half + 1, peak - Int(0.008 * rate))...peak).first { y[$0] > floor && y[$0] >= y[$0 - 1] && y[$0] >= y[$0 + 1] } ?? peak
            return Double(first) / rate
        }
    }
}

/// Decides when the speakers really have drifted.
struct SyncJudge {
    static let tolerance = 0.006          // s; Bluetooth wanders by a few ms all the time
    private var before: [Double]?

    /// Returns lags to correct by, once two answers in a row agree.
    mutating func hear(_ lags: [Double]) -> [Double]? {
        defer { before = lags }
        guard let old = before, let a = lags.max(), let b = lags.min(), a - b > SyncJudge.tolerance else { return nil }
        let now = lags.map { a - $0 }, then = old.map { old.max()! - $0 }
        guard zip(now, then).allSatisfy({ abs($0 - $1) < 0.004 }) else { return nil }
        before = nil
        return zip(lags, old).map { ($0 + $1) / 2 }
    }
    mutating func forget() { before = nil }
}

/// Listens in the background until stopped. The recording stays in memory for a few seconds and is not saved.
final class SyncListener {
    private let recorder: Recorder
    private var stopped = false           // both only on the main thread
    var stop: () -> Void { { self.stopped = true; self.recorder.stop() } }

    /// playing: whether there is sound to hide under. found: called on the main thread with one lag per speaker.
    init(timeline: Timeline, speakers: Int, playing: @escaping () -> Bool, found: @escaping ([Double?]) -> Void) throws {
        guard let mic = builtInMicrophone() else { throw AudioError(text: "Mac microphone not found. Open the laptop lid") }
        recorder = Recorder(device: mic, seconds: 12, loop: true)
        try recorder.start()
        let recorder = recorder, queue = DispatchQueue(label: "sync", qos: .utility)
        var search = MarkerSearch(speakers: speakers, rate: timeline.rate)
        let length = Double(Marker.length) / timeline.rate
        func next() {
            DispatchQueue.main.asyncAfter(deadline: .now() + length + 0.1) { [weak self] in
                guard let self, !self.stopped else { return }
                guard playing() else { next(); return }
                queue.async {
                    if let (x, host) = recorder.last(length + 0.05) {
                        let from = Int(timeline.index(at: host).rounded(.up)), k = recorder.rate / timeline.rate
                        let shift = (timeline.host(of: Double(from)) - host) * recorder.rate
                        let y = (0..<Marker.length).map { i -> Float in
                            let p = shift + Double(i) * k, j = Int(p), f = Float(p - Double(j))
                            return j + 1 < x.count ? x[j] + (x[j + 1] - x[j]) * f : 0
                        }
                        search.add(y, start: from)
                    }
                    if search.count >= MarkerSearch.pieces {
                        let lags = search.lags()
                        search = MarkerSearch(speakers: speakers, rate: timeline.rate)
                        DispatchQueue.main.async { [weak self] in if let self, !self.stopped { found(lags) } }
                    }
                    DispatchQueue.main.async { next() }
                }
            }
        }
        next()
    }
}
