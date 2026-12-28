import AVFoundation
import CoreAudio
import Foundation

/// Speed deviation in ppm for each 100 ms window of a 1000 Hz tone.
func speedDeviations(_ x: [Float], rate: Double) -> [Double] {
    let n = Int(rate / 10)
    let phases = (0..<(x.count / n)).map { w in tonePhase(x, from: w * n, count: n, rate: rate) { Double($0) / rate } }
    return zip(phases, phases.dropFirst()).map { a, b in wrap(b - a) / (2 * .pi * 100) * 1e6 }
}
private func wrap(_ d: Double) -> Double { atan2(sin(d), cos(d)) }
private func tonePhase(_ x: [Float], from: Int, count: Int, rate: Double, time: (Int) -> Double) -> Double {
    var re = 0.0, im = 0.0
    for i in from..<from + count { let a = 2 * Double.pi * 1000 * time(i); re += Double(x[i]) * cos(a); im -= Double(x[i]) * sin(a) }
    return atan2(im, re)
}

private final class Buffers {
    let list = AudioBufferList.allocate(maximumBuffers: 1)
    let data: UnsafeMutablePointer<Float>
    init(_ frames: Int) {
        data = .allocate(capacity: frames * 2)
        data.initialize(repeating: 0, count: frames * 2)
        list[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 8), mData: data)
    }
    deinit { data.deallocate(); free(list.unsafeMutablePointer) }
}

func selfTest(live: Bool) -> Int32 {
    var failures = 0
    func expect(_ ok: Bool, _ name: String) { print(ok ? "OK  " : "FAIL", name); if !ok { failures += 1 } }

    // Three devices with different sample rates and inaccurate clocks play the same tone.
    let timeline = Timeline(rate: 48000, host: 0)
    let specs = [(rate: 44100.0, ppm: 0.0, delay: 0.080), (rate: 44100.0, ppm: 20.0, delay: 0.080), (rate: 48000.0, ppm: -90.0, delay: 0.205)]
    let outs = specs.map { SpeakerOutput(timeline: timeline, rate: $0.rate) }
    outs[0].mix = .mono(1, 0); outs[1].mix = .mono(0, 1); outs[2].mix = .stereo
    outs[2].gain = 0.5
    for (o, s) in zip(outs, specs) { o.setDelay(s.delay) }
    let input = Buffers(512), output = Buffers(512)
    var clock = 0, played = [0, 0, 0]
    var left: [[Float]] = [[], [], []], right = left, starts: [[Double]] = [[], [], []]
    var time = 0.0
    while time < 60 {
        while Double(clock) / 48000 <= time - 0.0107 {
            for i in 0..<512 {
                let v = Float(sin(2 * .pi * 1000 * Double(clock + i) / 48000) * 0.5)
                input.data[i * 2] = v; input.data[i * 2 + 1] = -v * 0.5
            }
            timeline.write(input.list[0], host: Double(clock) / 48000)
            clock += 512
        }
        for k in 0..<3 {
            let real = specs[k].rate * (1 + specs[k].ppm / 1e6)
            while Double(played[k]) / real <= time + 0.012 {
                let host = Double(played[k]) / real
                outs[k].render(output.list, host: host)
                starts[k].append(host)
                for i in 0..<512 { left[k].append(output.data[i * 2]); right[k].append(output.data[i * 2 + 1]) }
                played[k] += 512
            }
        }
        time += 0.001
    }
    func level(_ x: [Float]) -> Float { x.dropFirst(x.count / 2).map { abs($0) }.max() ?? 0 }
    expect(abs(level(left[0]) - 0.5) < 0.005 && abs(level(right[0]) - 0.5) < 0.005, "left speaker plays only the left channel")
    expect(abs(level(left[1]) - 0.25) < 0.005 && abs(level(right[1]) - 0.25) < 0.005, "right speaker plays only the right channel")
    expect(abs(level(left[2]) - 0.25) < 0.005 && abs(level(right[2]) - 0.125) < 0.005, "stereo and separate volume on the third")
    for k in 0..<3 {
        let real = specs[k].rate * (1 + specs[k].ppm / 1e6)
        let x = Array(left[k].dropFirst(Int(real * 40)))
        let worst = speedDeviations(x, rate: real).map { abs($0) }.max() ?? 1e9
        expect(worst < 60, "device \(k + 1): steady tempo, deviation up to \(Int(worst)) ppm")
        // The tone's phase at the end shows whether the right moment is playing.
        let n = Int(real / 10), from = left[k].count - n
        let phase = tonePhase(left[k], from: from, count: n, rate: real) { Double($0) / real - specs[k].delay }
        let ms = wrap(phase + (k == 1 ? .pi : 0) + .pi / 2) / (2 * .pi)
        expect(abs(ms) < 0.05 && outs[k].underruns == 0 && outs[k].jumps == 0, "device \(k + 1): sync error \(String(format: "%.3f", ms)) ms")
    }

    // Microphone with a different sample rate and an inaccurate clock over silence, volume 50%
    let quiet = Timeline(rate: 48000, host: 0), voice = Timeline(rate: 44100, host: 0)
    let speaker = SpeakerOutput(timeline: quiet, rate: 48000)
    speaker.setMic(voice)
    let voiceRate = 44100 * (1 + 60 / 1e6)
    var sent = 0, frame = 0, heard: [Float] = [], loud: Float = 0.4
    func speak(_ seconds: Double) {
        let stop = Double(frame) / 48000 + seconds
        while Double(frame) / 48000 < stop {
            let host = Double(frame) / 48000
            while Double(sent + 128) / voiceRate <= host - 0.006 {
                for i in 0..<512 { input.data[i] = 0 }
                for i in 0..<128 { let v = Float(sin(2 * .pi * 1000 * Double(sent + i) / voiceRate)) * loud; input.data[i * 2] = v; input.data[i * 2 + 1] = v }
                input.list[0].mDataByteSize = 128 * 8
                voice.write(input.list[0], host: Double(sent) / voiceRate)
                sent += 128
            }
            speaker.render(output.list, host: host)
            for i in 0..<512 { heard.append(output.data[i * 2]) }
            frame += 512
        }
    }
    speak(0.5)
    let need = speaker.mic!.need
    speaker.mic!.setDelay(need + 0.002)
    speaker.micGain = 0.5
    speak(0.2)
    let missed = speaker.mic!.underruns
    speak(40)
    expect(need < 0.025 && speaker.mic!.underruns == missed && speaker.mic!.jumps == 0, "microphone: no dropouts with a margin of \(String(format: "%.1f", need * 1000 + 2)) ms")
    let tail = Array(heard.suffix(48000))
    expect(abs(level(tail) - 0.2) < 0.005, "microphone: volume")
    let shift = wrap(tonePhase(tail, from: 0, count: 4800, rate: 48000) { Double(heard.count - tail.count + $0) / 48000 - need - 0.002 } + .pi / 2) / (2 * .pi)
    expect(abs(shift) < 0.05, "microphone: delay error \(String(format: "%.3f", shift)) ms")
    loud = 1; speaker.micGain = 3
    speak(1)
    expect(level(Array(heard.suffix(24000))) <= SpeakerOutput.micCeiling + 0.001, "microphone: volume is limited")
    speaker.setMic(nil)
    speak(0.1)
    expect(level(Array(heard.suffix(2048))) == 0, "microphone: turns off")

    // Layout
    let me = Point(x: 0, y: 0)
    var a = Speaker(uid: "a", name: "", kind: .bluetooth, position: Point(x: -2, y: 0))
    var b = Speaker(uid: "b", name: "", kind: .bluetooth, position: Point(x: 0, y: 1))
    expect(Placement.mix(a, me) == .mono(1, 0) && Placement.mix(b, me) == .mono(0.5, 0.5), "channel follows position")
    var d = Placement.delays([a, b], latency: ["a": 0.1, "b": 0.1], listener: me)
    expect(d["a"] == 0 && abs(d["b"]! - 1 / 343) < 1e-9, "closer speaker waits for the farther one")
    d = Placement.delays([a, b], latency: ["a": 0.12, "b": 0.01], listener: me)
    expect(abs(d["b"]! - 0.11 - 1 / 343) < 1e-9, "faster speakers wait for Bluetooth")
    a.calibration = 0.03; a.calibratedDistance = 2; b.calibratedDistance = 1
    d = Placement.delays([a, b], latency: [:], listener: me)
    expect(abs(d["a"]! - 0.03) < 1e-9 && d["b"] == 0, "distance is not counted twice after measuring")

    var macbook = Speaker(uid: "m", name: "", kind: .builtIn)
    macbook.calibration = 0.13
    let real = Placement.realLatency([a, macbook], reported: ["a": 0.12, "m": 0.02])
    expect(abs(real["a"]! - 0.22) < 1e-9 && real["m"] == 0.02, "actual Bluetooth latency from alignment")

    // Microphone measurement: echo, noise, known lags of three speakers
    var seed: UInt64 = 7
    func noise() -> Double { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Double(seed >> 33) / Double(1 << 31) * 2 - 1 }
    let truth = [0.310, 0.3473, 0.221]
    let times = (0..<3).map { k in (0..<Chirp.cycles).map { 0.35 + Double($0 * 3 + k) * Chirp.slot } }
    var x = (0..<Int((Chirp.total(3) + 1.5) * 48000)).map { _ in Float(0.004 * noise()) }
    for k in 0..<3 {
        for t in times[k] {
            for (extra, loud) in [(0.0, 0.05), (0.0037, 0.03)] {
                let s = Int((t + truth[k] + extra) * 48000)
                for i in 0..<3000 where s + i < x.count { x[s + i] += Float(Chirp.value((Double(s + i) / 48000) - t - truth[k] - extra) * loud) }
            }
        }
    }
    let names = ["1", "2", "3"]
    let lags = (try? Analyzer.lags(x, rate: 48000, starts: times, names: names).map(Analyzer.mean)) ?? [0, 0, 0]
    let worst = zip(lags, truth).map { abs($0 - $1) * 1000 }.max()!
    expect(worst < 0.3, "measuring three speakers, error up to \(String(format: "%.3f", worst)) ms")
    let hush = (0..<x.count).map { _ in Float(0.004 * noise()) }
    expect((try? Analyzer.lags(hush, rate: 48000, starts: times, names: names)) == nil, "noise without a signal is rejected")
    expect(Analyzer.settling([0.2948, 0.3037, 0.3083, 0.3101]) && !Analyzer.settling([0.3125, 0.3144, 0.3157, 0.3164]),
           "a speaker that has just started is told apart from normal drift")
    // Real lags wander around 0 and 20 ms; three rounds must land on their average.
    var pairs = [Speaker(uid: "a", name: "", kind: .bluetooth, enabled: true), Speaker(uid: "b", name: "", kind: .wired, enabled: true)]
    for (n, wander) in [0.004, -0.002, 0.001].enumerated() {
        let d = Placement.delays(pairs, latency: [:], listener: pairs[0].position)
        pairs = Placement.aligned(pairs, lags: ["a": 0.02 + wander + d["a"]!, "b": d["b"]!], weight: 1 / Double(n + 1), listener: pairs[0].position)
    }
    let settled = Placement.delays(pairs, latency: [:], listener: pairs[0].position)
    expect(abs(settled["b"]! - settled["a"]! - 0.021) < 1e-6, "calibration averages Bluetooth drift over three rounds")

    // Volume: 6 dB between speakers over background noise and low rumble, which must not affect the result
    let slots = (0..<3).map { k in (0..<Noise.cycles).map { 0.35 + Double($0 * 3 + k) * Noise.slot } }
    func recording(_ loud: [Double], noise amount: Double) -> [Float] {
        var r = (0..<Int((Noise.total(3) + 1.5) * 48000)).map { i in Float(amount * noise() + 0.02 * sin(2 * .pi * 50 * Double(i) / 48000)) }
        for k in 0..<2 { for t in slots[k] {
            let s = Int((t + 0.3) * 48000)
            for i in 0..<Int(Noise.length * 48000) { r[s + i] += Noise.value(Double(i) / 48000) * Float(loud[k]) }
        } }
        return r
    }
    func levels(_ r: [Float]) -> [Double]? { try? Analyzer.levels(r, rate: 48000, starts: Array(slots.prefix(2)), quiet: slots[2], lag: 0.3, names: names) }
    let measured = levels(recording([0.4, 0.2], noise: 0.004)) ?? [1, 1]
    let decibels = 20 * log10(measured[0] / measured[1])
    expect(abs(decibels - 6.02) < 0.3, "measuring volume: \(String(format: "%.2f", decibels)) dB instead of 6.02")
    expect(levels(recording([0.4, 0], noise: 0.004)) == nil, "a silent speaker is rejected")
    let tone = Timeline(rate: 48000, host: 0)
    tone.testStart = 0; tone.testSlots = 3
    let own = (0..<Int(2.7 * 48000)).map { tone.testValue(TestSignal.noise.rawValue, slot: 1, at: Double($0)) ?? 9 }
    expect(own[..<43200].allSatisfy { $0 == 0 } && own[43200..<74400].contains { $0 > 0.1 } && own[74400...].allSatisfy { $0 == 0 } && level(own) < 0.5,
           "volume signal plays only in its own turn")

    a.loudness = nil; b.loudness = nil
    var g = Placement.balance([a, b], listener: me)
    expect(abs(g["a"]! - 1) < 1e-9 && abs(g["b"]! - 0.5) < 1e-9, "without a measurement volume follows distance")
    a.loudness = 0.4 * 2; b.loudness = 0.1 * 1   // a is 4 times louder where you sit
    g = Placement.balance([a, b], listener: me)
    expect(abs(g["a"]! - 0.25) < 1e-9 && abs(g["b"]! - 1) < 1e-9, "the louder speaker is turned down to the quieter one")
    a.position = Point(x: -4, y: 0)
    expect(abs(Placement.balance([a, b], listener: me)["a"]! - 0.5) < 1e-9, "moving a speaker updates its volume")
    a = Speaker(uid: "a", name: "", kind: .bluetooth, enabled: true, position: Point(x: -1, y: 0), volume: 0.04, loudness: 0.2, model: "x")
    b = Speaker(uid: "b", name: "", kind: .bluetooth, enabled: true, position: Point(x: 3, y: 0), volume: 0.08, loudness: 0.3, model: "x")
    var c = Speaker(uid: "c", name: "", kind: .wired, enabled: true, position: Point(x: 0, y: -2), volume: 1, loudness: 0.1, model: "y")
    g = Placement.balance([a, b, c], listener: me)
    let pair = (0.2 * 0.3).squareRoot() / 3.0.squareRoot()
    expect(g["a"] == g["b"] && abs(g["a"]! - 0.05 / pair) < 1e-9 && g["c"] == 1, "identical speakers share one level, the third is matched to them")
    expect(Placement.matchVolumes([a, b, c]).map(\.volume) == [0.04, 0.04, 1], "identical speakers share one slider position")
    expect(Placement.matchVolumes([a, b, c], separate: ["x"]).map(\.volume) == [0.04, 0.08, 1], "unlinked identical speakers keep their own sliders")
    let link = Model.sample()
    func sliders() -> [Double] { link.shown.prefix(2).map(\.volume) }
    link.update("a") { $0.volume = 0.6 }
    let together = sliders()
    link.toggleLink(link.speakers[0])
    let unlinked = sliders()
    link.update("a") { $0.volume = 0.3 }
    let apart = sliders()
    link.toggleLink(link.speakers[1])
    expect(together == [0.6, 0.6] && unlinked == together && apart == [0.3, 0.6] && sliders() == [0.3, 0.3], "the link button unlinks and links sliders")
    c.model = nil; b.model = nil; a.model = nil
    expect(Placement.matchVolumes([a, b, c]).map(\.volume) == [0.04, 0.08, 1], "speakers of unknown model stay separate")
    let older = Data(#"{"uid":"a","name":"A","kind":"bluetooth","enabled":true,"position":{"x":1,"y":2},"volume":0.5,"muted":false,"channel":"auto","trimMs":0,"calibration":0.1,"calibratedDistance":1}"#.utf8)
    expect((try? JSONDecoder().decode(Speaker.self, from: older))?.volume == 0.5, "settings from 1.0 still load")

    // Rear channel
    a = Speaker(uid: "a", name: "", kind: .bluetooth, position: Point(x: -2, y: 0.1))
    b = Speaker(uid: "b", name: "", kind: .wired, position: Point(x: 0, y: -2))
    expect(Placement.rears([a, b], me) == ["b"] && Placement.rears([b], me).isEmpty, "a speaker behind you becomes the rear one")
    b.channel = .mono
    expect(Placement.rears([a, b], me).isEmpty, "a channel chosen by hand is kept")
    func rearLevel(_ f: Double, _ l: Float, _ r: Float) -> Float {
        let line = Timeline(rate: 48000, host: 0), o = SpeakerOutput(timeline: line, rate: 48000)
        o.mix = .mono(0.5, 0.5); o.rear = true; o.setDelay(0.03)
        var y: [Float] = []
        for n in 0..<90 {
            input.list[0].mDataByteSize = 512 * 8
            for i in 0..<512 { let v = Float(sin(2 * .pi * f * Double(n * 512 + i) / 48000)) * 0.5; input.data[i * 2] = v * l; input.data[i * 2 + 1] = v * r }
            line.write(input.list[0], host: Double(n * 512) / 48000)
            o.render(output.list, host: Double(n * 512) / 48000)
            for i in 0..<512 { y.append(output.data[i * 2]) }
        }
        return level(y) / 0.5
    }
    let rearL = rearLevel(1000, 1, 0), rearR = rearLevel(1000, 0, 1), both = rearLevel(1000, 1, 1), bass = rearLevel(40, 1, 1), opposite = rearLevel(1000, 1, -1)
    expect(abs(rearL - rearR) < 0.02 && rearL > 0.5, "rear: left and right equally loud (\(rearL), \(rearR))")
    // A rear channel mixed down to stereo is 3 dB lower in each of the two channels than a side one in its single channel.
    expect(both * 0.7071 > rearL * 1.1 && bass > 0.95 && opposite > 0.65, "rear: louder for rear sound than for side sound (\(both * 0.7071) and \(rearL)), opposite phase \(opposite)")

    // Surround: play chosen channels and measure each speaker: left, right, rear
    func surround(_ playing: [Int], rears: Int = 1, at hz: Double = 1000, cut: Bool = false) -> [Float] {
        let fold = SurroundMix(labels: SurroundDevice.order + Array(repeating: kAudioChannelLabel_Unknown, count: 4), rate: 48000)
        fold.rears = rears
        let line = Timeline(rate: 48000, host: 0, surround: fold)
        let outs = (0..<3).map { _ in SpeakerOutput(timeline: line, rate: 48000) }
        outs[0].mix = .mono(1, 0); outs[1].mix = .mono(0, 1); outs[2].mix = .mono(0.5, 0.5); outs[2].rear = true
        for o in outs { o.setDelay(0.03); o.lessBass = cut }
        let data = UnsafeMutablePointer<Float>.allocate(capacity: 512 * 16)
        defer { data.deallocate() }
        var y = [[Float]](repeating: [], count: 3)
        for n in 0..<90 {
            data.initialize(repeating: 0, count: 512 * 16)
            for i in 0..<512 { for c in playing { data[i * 16 + c] = Float(sin(2 * .pi * hz * Double(n * 512 + i) / 48000)) * 0.5 } }
            line.write(AudioBuffer(mNumberChannels: 16, mDataByteSize: 512 * 64, mData: data), host: Double(n * 512) / 48000)
            for (k, o) in outs.enumerated() {
                output.list[0].mDataByteSize = 512 * 8
                o.render(output.list, host: Double(n * 512) / 48000)
                for i in 0..<512 { y[k].append(output.data[i * 2]) }
            }
        }
        return y.map { level($0) / 0.5 }
    }
    func plays(_ c: [Int], _ wanted: [Float], rears: Int = 1) -> Bool { zip(surround(c, rears: rears), wanted).allSatisfy { abs($0 - $1) < 0.02 } }
    expect(plays([2], [1.2, 1.2, 0]), "surround: voice only in front")
    expect(plays([4], [0.5, 0, 0.866]) && plays([5], [0, 0.5, 0.866]), "surround: rear left plays on the left and rear speakers, rear right on the right and rear")
    expect(plays([6], [0.5, 0, 0.866]) && plays([7], [0, 0.5, 0.866]), "surround: the same for 7.1 back channels")
    let sides = surround([4, 6])
    expect(sides[0] > 0.98 && sides[2] > 0.98, "surround: side and back together reach both speakers \(sides)")
    expect(plays([4], [0, 0, 0.707], rears: 2) && plays([7], [0, 0, 0.707], rears: 2), "surround: with two rear speakers rear channels only behind")
    expect(plays([8], [0.707, 0, 0]) && plays([11], [0, 0.354, 0.612]), "surround: height channels go to the nearest speakers")
    expect(plays([4], [0.707, 0, 0], rears: 0), "surround: without a rear speaker its channels move to the front")
    let lfe = surround([3], at: 50), voiceBass = surround([2], at: 40)
    expect(lfe[2] > 0.95 && abs(lfe[0] - 0.6) < 0.03, "surround: the subwoofer channel is strongest behind \(lfe)")
    expect(voiceBass[2] > 0.9 && abs(voiceBass[0] - 1.2) < 0.03, "surround: bass of the front channels also plays behind \(voiceBass)")
    let deep = surround([0, 1], at: 40, cut: true), upper = surround([0, 1], at: 300, cut: true)
    expect(deep[2] > deep[0] * 2 && deep[0] > 0.4 && deep[0] < 0.65 && abs(upper[0] - 1) < 0.05, "bass: deep bass mostly behind, the sides support it \(deep), other sound unchanged \(upper)")
    let leftBass = surround([0], at: 40, cut: true), rightBass = surround([1, 2], at: 40, cut: true)
    expect(leftBass[0] > 0.95 && leftBass[1] < 0.02, "bass: one-sided bass stays on its side \(leftBass)")
    expect(rightBass[1] > rightBass[0] * 2, "bass: the stronger side keeps its bass \(rightBass)")
    let plain = surround([0])
    expect(plain[0] > 0.98 && plain[1] < 0.02 && plain[2] > 0.5, "surround: plain stereo still reaches the rear speaker")
    let full = surround(Array(0..<12))
    expect(full.allSatisfy { $0 <= 2.02 } && full.allSatisfy { $0 > 1.2 }, "surround: all channels together do not overload \(full)")

    // Tone, night mode, limiter
    func toneGain(_ f: Double, _ tone: Tone, _ room: [RoomBand] = []) -> Double {
        let e = Equalizer(rate: 48000)
        e.set(tone, room: room)
        var top: Float = 0
        for i in 0..<96000 {
            if i % 512 == 0 { e.begin(frames: 512) }
            let y = e.process((Float(sin(2 * .pi * f * Double(i) / 48000)), 0)).0
            if i > 72000 { top = max(top, abs(y)) }
        }
        return 20 * log10(Double(top))
    }
    let bright = Tone(bass: 6, voice: 0, treble: -4)
    let tones = [30, 1000, 15000].map { toneGain($0, bright) }
    expect(abs(tones[0] - 6) < 0.5 && abs(tones[1]) < 0.5 && abs(tones[2] + 4) < 0.5, "tone: bass and treble change only their range \(tones)")
    expect(abs(toneGain(1000, Tone())) < 0.001 && abs(toneGain(Equalizer.voiceFrequency, Tone(voice: 5)) - 5) < 0.1, "tone: flat changes nothing, voice raises speech")
    let band = RoomBand(frequency: 60, q: 4, db: -8)
    expect(abs(toneGain(60, Tone(), [band]) + 8) < 0.1 && abs(toneGain(75, Tone(), [band]) - band.response(75)) < 0.1, "room filter plays as calculated")
    let night = NightMode(rate: 48000)
    func through(_ v: Float) -> Float { var g: Float = 0; for i in 0..<144000 { let x = v * Float(sin(Double(i) * 0.13)); g = night.next(x * x) }; return 20 * log10(g) }
    let off = through(0.5)
    night.on = true
    let quietVoice = through(0.01), blast = through(0.9)
    expect(off == 0 && quietVoice > 6 && blast < -5, "night mode: quiet \(quietVoice) dB, loud \(blast) dB, off \(off)")
    var custom = SoundSettings()
    custom.preset = .night
    let wasNight = custom.night && custom.preset == .night
    custom.tone.bass = 7
    expect(wasNight && custom.preset == nil, "presets are recognised and lost after a manual change")

    // Room: a synthetic one with a strong mode at 63 Hz, a dip at 110 Hz and echoes
    func room(_ boom: Double, delay: Double, noise: Double) -> [Float] {
        let rate = 48000.0
        var x = (0..<Int((Sweep.slot + 0.05) * rate)).map { Sweep.value(Double($0) / rate - delay) * 0.05 }
        for b in [RoomBand(frequency: 63, q: 5, db: boom), RoomBand(frequency: 110, q: 5, db: -9)] {
            let c = Equalizer.coefficients(.peak, f: b.frequency, q: b.q, db: b.db, rate: rate)
            var a = 0.0, d = 0.0
            for i in x.indices { let v = x[i], y = c.b0 * v + a; a = c.b1 * v - c.a1 * y + d; d = c.b2 * v - c.a2 * y; x[i] = y }
        }
        var seed = UInt64(7)
        return x.map { v in seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17; return Float(v + (Double(seed >> 11) / Double(1 << 53) - 0.5) * noise) }
    }
    do {
        let seats = try [(9.0, 0.35), (7.0, 0.5)].map { try RoomAnalyzer.response(room($0.0, delay: $0.1, noise: 0.002)[...], rate: 48000, name: "x") }
        let found = RoomAnalyzer.filters(seats)
        let left = (found.reduce(0) { $0 + $1.response(63) }) + 8
        expect(!found.isEmpty && abs(left) < 3 && found.allSatisfy { $0.db < 0 }, "room: the boom is found and removed, \(left) dB left; \(found.map { "\(Int($0.frequency)) Hz \(String(format: "%.1f", $0.db)) dB" })")
        expect(!found.contains { abs($0.frequency - 110) < 8 }, "room: dips are not boosted or deepened")
        let calm = try RoomAnalyzer.response(room(0, delay: 0.3, noise: 0.002)[...], rate: 48000, name: "x")
        expect(RoomAnalyzer.filters([calm]).allSatisfy { $0.db > -5 }, "room: hardly any filters without a boom \(RoomAnalyzer.filters([calm]))")
        let one = try RoomAnalyzer.response(room(9, delay: 0.3, noise: 0.002)[...], rate: 48000, name: "x")
        expect(!RoomAnalyzer.filters([one, calm, calm]).contains { abs($0.frequency - 63) < 5 }, "room: a boom at one of three seats is left alone")
    } catch { expect(false, "room: \(error.localizedDescription)") }
    expect((try? RoomAnalyzer.response([Float](repeating: 0, count: 270000)[...], rate: 48000, name: "x")) == nil, "room: silence is reported as an error")

    syncTest(expect)

    if live {   // silence on real speakers
        let devices = outputDevices().filter { $0.isHarman || $0.kind == .builtIn || $0.kind == .wired }
        let e = Engine()
        do {
            try e.start(source: .silence)
            let errors = e.sync(devices)
            Thread.sleep(forTimeInterval: 6)
            for r in e.outputs.values.sorted(by: { $0.device.name < $1.device.name }) {
                let o = r.output
                print("   \(r.device.name): \(Int(r.device.rate)) Hz, own latency \(Int(r.device.latency * 1000)) ms, callbacks \(o.callbacks), error \(String(format: "%.3f", o.errorMs)) ms, correction \(Int(o.correctionPPM)) ppm, jumps \(o.jumps)")
            }
            expect(errors.isEmpty && e.outputs.count == devices.count && e.outputs.values.allSatisfy { $0.output.callbacks > 100 && $0.output.jumps == 0 && abs($0.output.errorMs) < 1 },
                   "devices running at once: \(e.outputs.count)")
        } catch { expect(false, error.localizedDescription) }
        e.stop()
    }
    return failures == 0 ? 0 : 1
}

/// Three speakers play different, partly shared sound in an echoing room; one is 40 ms late.
private func syncTest(_ expect: (Bool, String) -> Void) {
    let rate = 48000.0, seconds = 135, lateness = [0.300, 0.340, 0.302], level: [Float] = [0.2, 0.15, 0.25]
    let timeline = Timeline(rate: rate, host: 0)
    Marker.prepare(rate: rate)
    let outs = (0..<3).map { k in let o = SpeakerOutput(timeline: timeline, rate: k == 2 ? 48000 : 44100); o.setDelay(0.08); o.marker = k; o.gain = 1; return o }
    outs[0].mix = .mono(1, 0); outs[1].mix = .mono(0, 1); outs[2].mix = .mono(0.5, 0.5)
    var seed = UInt64(99)
    func random() -> Float { seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17; return Float(Double(seed >> 11) / Double(1 << 53) - 0.5) }
    let input = Buffers(512), output = Buffers(512)
    var heard: [[Float]] = [[], [], []], played = [0, 0, 0], same: [Float] = [0, 0, 0]
    for n in 0..<(seconds * 48000 / 512) {
        for i in 0..<512 {
            // Speech-like: noise with a changing loudness, mostly the same on both sides.
            let t = Double(n * 512 + i) / rate, loud = Float(0.35 * pow(abs(sin(t * 5.1) * sin(t * 1.7)), 2) + 0.01)
            for k in 0..<3 { same[k] += (random() - same[k]) * 0.4 }
            input.data[i * 2] = (same[0] + same[1] * 0.4) * loud; input.data[i * 2 + 1] = (same[0] + same[2] * 0.4) * loud
        }
        timeline.write(input.list[0], host: Double(n * 512) / rate)
        for k in 0..<3 {
            while Double(played[k] + 512) / outs[k].rate <= Double((n + 1) * 512) / rate {
                outs[k].render(output.list, host: Double(played[k]) / outs[k].rate)
                for i in 0..<512 { heard[k].append(output.data[i * 2]) }
                played[k] += 512
            }
        }
    }
    let count = (seconds - 2) * 48000
    var mic = (0..<count).map { _ in random() * 0.0005 }
    for k in 0..<3 {
        // Direct sound and reflections, quieter and quieter for 0.3 s
        var taps: [(Double, Float)] = [(lateness[k], level[k])]
        for _ in 0..<60 { let d = Double(random() + 0.5) * 0.3; taps.append((lateness[k] + 0.004 + d, level[k] * 0.5 * random() * 2 * Float(exp(-d * 14)))) }
        for (d, g) in taps {
            for j in Int(d * rate)..<count {
                let p = (Double(j) / rate - d) * outs[k].rate, i = Int(p)
                if i + 1 < heard[k].count { mic[j] += (heard[k][i] + (heard[k][i + 1] - heard[k][i]) * Float(p - Double(i))) * g }
            }
        }
    }
    var search = MarkerSearch(speakers: 3, rate: rate)
    for c in 0..<MarkerSearch.pieces { let from = 48000 + c * Marker.length; if from + Marker.length <= count { search.add(Array(mic[from..<from + Marker.length]), start: from) } }
    let lags = search.lags()
    // The delay of 80 ms is part of what the microphone hears.
    expect(zip(lags, lateness).allSatisfy { $0 != nil && abs($0! - $1 - 0.08) < 0.0015 }, "sync: every speaker is found under the sound, ms: \(lags.map { $0.map { String(format: "%.1f", $0 * 1000) } ?? "unclear" })")
    var absent = MarkerSearch(speakers: 5, rate: rate)
    for c in 0..<MarkerSearch.pieces { let from = 48000 + c * Marker.length; if from + Marker.length <= count { absent.add(Array(mic[from..<from + Marker.length]), start: from) } }
    expect(absent.lags().suffix(2).allSatisfy { $0 == nil }, "sync: a speaker that does not play is not found")
    var judge = SyncJudge()
    expect(judge.hear([0.3, 0.34, 0.3]) == nil && judge.hear([0.301, 0.34, 0.3]) != nil, "sync: corrects only after two equal answers")
    judge.forget()
    expect(judge.hear([0.3, 0.304, 0.3]) == nil && judge.hear([0.3, 0.304, 0.3]) == nil, "sync: a few ms are left alone")
    expect(judge.hear([0.3, 0.34, 0.3]) == nil && judge.hear([0.3, 0.32, 0.3]) == nil, "sync: disagreeing answers are ignored")

    // The slow change of delay: right in the end, with no jumps.
    let slow = outs[2], before = slow.jumps
    slow.marker = -1
    slow.setDelay(0.12, slowly: true)
    var worst: Float = 0, previous: Float = 0, clock = Double(seconds)
    var arrived = 0
    for n in 0..<(30 * 48000 / 512) {
        for i in 0..<512 { let v = Float(sin(2 * .pi * 200 * (clock + Double(i) / rate))) * 0.5; input.data[i * 2] = v; input.data[i * 2 + 1] = v }
        timeline.write(input.list[0], host: clock)
        slow.render(output.list, host: clock)
        if n > 30 { for i in 0..<512 { worst = max(worst, abs(output.data[i * 2] - previous)); previous = output.data[i * 2]; arrived += 1 } } else { previous = output.data[1022] }
        clock += 512 / rate
    }
    expect(slow.jumps == before && worst < 0.0135 && abs(slow.errorMs) < 0.1, "sync: the delay changes slowly without clicks, step \(worst), error \(slow.errorMs) ms")
}

/// Captures a steady tone from afplay and measures its tempo on each speaker. The speakers stay silent.
/// open -n --stdout file "app" --args --speedtest
func speedTest() -> Int32 {
    setvbuf(stdout, nil, _IONBF, 0)
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("roomcast-tone.wav")
    let player = Process()
    do {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44100, channels: 1, interleaved: true)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44100 * 60)!
        buffer.frameLength = buffer.frameCapacity
        for i in 0..<Int(buffer.frameLength) { buffer.floatChannelData![0][i] = Float(sin(2 * .pi * 1000 * Double(i) / 44100) * 0.02) }
        try AVAudioFile(forWriting: file, settings: format.settings).write(from: buffer)
        player.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
        player.arguments = [file.path]
        try player.run()
    } catch { print(error.localizedDescription); return 1 }
    defer { player.terminate(); try? FileManager.default.removeItem(at: file) }
    var object: AudioObjectID?
    for _ in 0..<40 where object == nil { usleep(100_000); object = processObject(player.processIdentifier) }
    guard let object else { print("afplay not found"); return 1 }

    let devices = outputDevices().filter { $0.isHarman || $0.kind == .builtIn }
    func run(_ seconds: Double) throws -> (Bool, [String]) {
        let e = Engine()
        defer { e.stop() }
        try e.start(source: .process(object))
        let errors = e.sync(devices)
        for r in e.outputs.values { r.output.silent = true; r.output.setDelay(Engine.headroom) }
        Thread.sleep(forTimeInterval: 1)
        for r in e.outputs.values {
            let n = Int(r.output.rate * seconds)
            r.output.recordSize = n
            r.output.record = .allocate(capacity: n)
        }
        Thread.sleep(forTimeInterval: seconds + 0.2)
        var heard = false, lines = errors.map { "\($0.key.suffix(12)): \($0.value)" }
        for r in e.outputs.values {
            let o = r.output, x = Array(UnsafeBufferPointer(start: o.record, count: o.recorded))
            let d = speedDeviations(x, rate: o.rate)
            heard = heard || (x.map { abs($0) }.max() ?? 0) > 0.001
            lines.append("\(r.device.name): tempo \(Int(d.min() ?? 0))…\(Int(d.max() ?? 0)) ppm, dropouts \(o.underruns), jumps \(o.jumps), error \(String(format: "%.3f", o.errorMs)) ms, correction \(Int(o.correctionPPM)) ppm")
        }
        lines.append("capture \(Int(e.timeline?.rate ?? 0)) Hz, resyncs \(e.timeline?.resyncs ?? 0)")
        return (heard, lines)
    }
    do {
        for _ in 0..<20 {   // wait for the user to allow capture
            if try run(0.5).0 { try run(12).1.forEach { print($0) }; return 0 }
        }
        print("No audio: permission not granted")
        return 2
    } catch { print(error.localizedDescription); return 1 }
}

/// Real iPhone microphone: whether each speaker has enough margin and how far it lags behind the Mac's microphone.
/// The voice is not sent to the speakers; the Mac speakers play a few short signals.
/// open -n --stdout file "app" --args --mictest
func micTest() -> Int32 {
    setvbuf(stdout, nil, _IONBF, 0)
    let asked = DispatchSemaphore(value: 0)
    var allowed = false
    AVCaptureDevice.requestAccess(for: .audio) { allowed = $0; asked.signal() }
    guard asked.wait(timeout: .now() + 90) == .success, allowed else { print("No microphone permission"); return 2 }
    guard let phone = inputDevices().first(where: \.isPhone) else { print("iPhone not found"); return 2 }
    print("\(phone.name): \(Int(phone.rate)) Hz, reported latency \(String(format: "%.1f", phone.latency * 1000)) ms")
    let devices = outputDevices().filter { $0.isHarman || $0.kind == .builtIn }
    let e = Engine()
    defer { e.stop() }
    do {
        try e.start(source: .silence)
        for (uid, error) in e.sync(devices) { print(uid, error) }
        try e.startMic(phone)
        for _ in 0..<150 where !(e.micTimeline?.live ?? false) { usleep(100_000) }
        guard e.micTimeline?.live == true else { print("iPhone is not sending audio"); return 2 }
        for r in e.outputs.values { r.output.silent = true }
        var total: ClosedRange<Double>?
        func run(_ seconds: Double) { for _ in 0..<Int(seconds * 15) { usleep(66_000); total = e.tuneMic(offsets: [:], extra: 0, gains: [:], latency: [:]) } }
        run(4)
        let before = e.outputs.mapValues { $0.output.mic?.underruns ?? 0 }
        run(25)
        for (uid, r) in e.outputs {
            guard let m = r.output.mic else { continue }
            print("\(r.device.name): margin \(String(format: "%.1f", r.floor * 1000)) ms, output \(Int(r.device.latency * 1000)) ms, dropouts in 25 s \(m.underruns - (before[uid] ?? 0)), jumps \(m.jumps), correction \(Int(m.correctionPPM)) ppm")
        }
        print("microphone gaps \(e.micTimeline?.resyncs ?? -1), level \(e.micPeak), total \(Int((total?.upperBound ?? 0) * 1000)) ms")
        e.stop()

        // Both microphones hear the same signal; the difference is the iPhone's hidden latency.
        try e.start(source: .silence)
        _ = e.sync(devices.filter { $0.kind == .builtIn })
        guard let timeline = e.timeline, let mac = builtInMicrophone() else { return 1 }
        let recorders = [mac, phone.id].map { Recorder(device: $0, seconds: 16) }
        for r in recorders { try r.start() }
        defer { recorders.forEach { $0.stop() } }
        for _ in 0..<150 where recorders.contains(where: { $0.count == 0 }) { usleep(100_000) }
        for r in e.outputs.values { r.output.testSlot = 0; r.output.setDelay(Engine.headroom) }
        timeline.setTest(.chirp, slots: 1)
        let begin = timeline.host(of: timeline.testStart)
        Thread.sleep(forTimeInterval: Chirp.total(1) + 1.5)
        for (r, name) in zip(recorders, ["Mac", "iPhone"]) {
            r.stop()
            let starts = [(0..<Chirp.cycles).map { begin - r.startHost + Double($0) * Chirp.slot }]
            do { print("\(name): signal heard after \(String(format: "%.1f", try Analyzer.lags(r.samples, rate: r.rate, starts: starts, names: [name]).map(Analyzer.mean)[0] * 1000)) ms") }
            catch { print("\(name): \(error.localizedDescription)") }
        }
        return 0
    } catch { print(error.localizedDescription); return 1 }
}
