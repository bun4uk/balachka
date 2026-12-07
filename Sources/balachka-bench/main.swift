// balachka-bench: measures the speech engine on this machine.
//
// Feeds an audio file to a live tinyasr session the way the app does (small chunks, in real time)
// and reports how long the calls take, how far the text lags and how much CPU it costs.
import BalachkaCore
import Foundation

struct Config {
    var mode: LanguageMode = .uk
    var beam = 4
    var parallelism: Parallelism = .pool(4)
    var lowCPU = false

    var label: String {
        let par: String
        switch parallelism {
        case .single: par = "1"
        case .pool(let n): par = "pool\(n)"
        case .gcd(let n): par = "gcd\(n)"
        }
        return "\(mode.rawValue.padding(toLength: 4, withPad: " ", startingAt: 0)) beam\(beam) "
            + par.padding(toLength: 6, withPad: " ", startingAt: 0) + (lowCPU ? " low" : "    ")
    }
}

struct Measurement {
    var sessionNewMs = 0.0
    var pushMs: [Double] = []
    var maxLagMs = 0.0
    var finishMs = 0.0
    var cpuSeconds = 0.0
    var audioSeconds = 0.0
    var firstTextAt: Double?
    var text = ""
    var streamingText = ""
    var words: [Word] = []
}

func now() -> Double {
    Double(DispatchTime.now().uptimeNanoseconds) / 1e9
}

func cpuTime() -> Double {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    func seconds(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
    return seconds(usage.ru_utime) + seconds(usage.ru_stime)
}

func footprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
}

func percentile(_ values: [Double], _ p: Double) -> Double {
    guard !values.isEmpty else { return 0 }
    let sorted = values.sorted()
    return sorted[min(sorted.count - 1, Int((Double(sorted.count) * p).rounded(.down)))]
}

func measure(
    models: ASRModels, clip: AudioClip, config: Config, realtime: Bool, chunkMs: Int, padMs: Int = 0,
    timeline: Double = 0, leadMs: Int = 0, leadNoiseDb: Double? = nil, leadIfMidSound: Bool = false
) throws -> Measurement {
    models.setParallelism(config.parallelism)
    var m = Measurement()
    m.audioSeconds = clip.duration

    var t0 = now()
    let session = try ASRSession(
        models: models,
        options: SessionOptions(
            mode: config.mode, startLanguage: config.mode.languages[0], beam: config.beam, lowCPU: config.lowCPU))
    m.sessionNewMs = (now() - t0) * 1000

    let chunk = max(1, Int(ASRSession.sampleRate) * chunkMs / 1000)
    var transcript = Transcript()
    let cpu0 = cpuTime()
    let midSound = TakeOpening.startsMidSound(
        Array(clip.samples.prefix(Int(clip.sampleRate * TakeOpening.window))))
    if leadMs > 0, midSound || !leadIfMidSound {
        // Silence the session hears before the recording, as the app feeds it; it takes no time.
        var lead = [Float](repeating: 0, count: Int(ASRSession.sampleRate) * leadMs / 1000)
        if let leadNoiseDb {
            // White noise of this RMS level instead of digital silence.
            var generator = SystemRandomNumberGenerator()
            let amplitude = Float(pow(10, leadNoiseDb / 20) * 3.0.squareRoot())
            for index in lead.indices { lead[index] = Float.random(in: -amplitude...amplitude, using: &generator) }
        }
        transcript.apply(session.push(lead))
    }
    let start = now()
    var offset = 0
    clip.samples.withUnsafeBufferPointer { samples in
        while offset < samples.count {
            let end = min(offset + chunk, samples.count)
            let audioTime = Double(end) / ASRSession.sampleRate
            if realtime {
                // A microphone cannot deliver a sample before it was spoken.
                let wait = start + audioTime - now()
                if wait > 0 { Thread.sleep(forTimeInterval: wait) }
            }
            t0 = now()
            let events = session.push(UnsafeBufferPointer(rebasing: samples[offset..<end]))
            for case .commit(let committed) in events { m.words += committed }
            let done = now()
            m.pushMs.append((done - t0) * 1000)
            if realtime { m.maxLagMs = max(m.maxLagMs, (done - start - audioTime) * 1000) }
            let before = transcript.text
            transcript.apply(events)
            if m.firstTextAt == nil, !transcript.isEmpty { m.firstTextAt = audioTime }
            if audioTime <= timeline, transcript.text != before {
                // What the popup would show, and when: the audio heard so far and how long this push took.
                print(String(format: "    %5.2f s  %4.0f ms  %@", audioTime, (done - t0) * 1000, transcript.text))
            }
            offset = end
        }
    }
    m.streamingText = transcript.text

    t0 = now()
    if padMs > 0 {
        // Silence appended at the end, as if the speaker had paused before the audio stopped.
        transcript.apply(session.push([Float](repeating: 0, count: Int(ASRSession.sampleRate) * padMs / 1000)))
    }
    let last = session.finish()
    for case .commit(let committed) in last { m.words += committed }
    transcript.apply(last)
    m.finishMs = (now() - t0) * 1000
    m.cpuSeconds = cpuTime() - cpu0
    m.text = transcript.text
    return m
}

func report(_ config: Config, _ m: Measurement, showText: Bool) {
    let compute = m.pushMs.reduce(0, +) + m.finishMs
    let line = String(
        format: "%@ | new %4.1f | push p50 %5.1f p99 %6.1f max %6.1f | lag %6.0f | finish %6.1f | rtf %.3f | cpu %4.0f%% | first %@",
        config.label, m.sessionNewMs,
        percentile(m.pushMs, 0.5), percentile(m.pushMs, 0.99), m.pushMs.max() ?? 0,
        m.maxLagMs, m.finishMs,
        compute / 1000 / m.audioSeconds,
        m.cpuSeconds / m.audioSeconds * 100,
        m.firstTextAt.map { String(format: "%.2fs", $0) } ?? "-")
    print(line)
    if showText {
        print("    final:     \(m.text)")
        if m.streamingText != m.text { print("    streaming: \(m.streamingText)") }
    }
}

// MARK: - Arguments

var modelsDir = URL(fileURLWithPath: "build/models")
var audioPaths: [String] = []
var base = Config()
var realtime = true
var chunkMs = 40
var matrix = false
var showText = true
var trimSeconds: Double?
var padMs = 0
var showWords = false
var timeline = 0.0
var leadMs = 0
var leadNoiseDb: Double?
var leadIfMidSound = false

var args = Array(CommandLine.arguments.dropFirst())
@MainActor func value(_ flag: String) -> String {
    guard !args.isEmpty else {
        FileHandle.standardError.write("\(flag) needs a value\n".data(using: .utf8)!)
        exit(2)
    }
    return args.removeFirst()
}
while !args.isEmpty {
    let arg = args.removeFirst()
    switch arg {
    case "--models": modelsDir = URL(fileURLWithPath: value(arg))
    case "--audio": audioPaths.append(value(arg))
    case "--langs":
        let raw = value(arg)
        guard let mode = LanguageMode(rawValue: raw) else {
            FileHandle.standardError.write("--langs must be uk, en or auto\n".data(using: .utf8)!)
            exit(2)
        }
        base.mode = mode
    case "--beam": base.beam = Int(value(arg)) ?? 4
    case "--threads":
        let n = Int(value(arg)) ?? 1
        base.parallelism = n <= 1 ? .single : .pool(n)
    case "--gcd": base.parallelism = .gcd(Int(value(arg)) ?? 4)
    case "--low-cpu": base.lowCPU = true
    case "--fast": realtime = false
    case "--chunk-ms": chunkMs = Int(value(arg)) ?? 40
    case "--matrix": matrix = true
    case "--no-text": showText = false
    case "--trim": trimSeconds = Double(value(arg))
    case "--pad-ms": padMs = Int(value(arg)) ?? 0
    case "--words": showWords = true
    case "--timeline": timeline = Double(value(arg)) ?? 0
    case "--lead-ms": leadMs = Int(value(arg)) ?? 0
    case "--lead-noise-db": leadNoiseDb = Double(value(arg))
    case "--lead-if-mid-sound": leadIfMidSound = true
    case "--help", "-h":
        print("""
            usage: balachka-bench --audio FILE [--audio FILE ...] [options]
              --models DIR     directory with en-ru-uk.tzf and silero_vad.onnx (default build/models)
              --langs MODE     uk | en | auto (default uk)
              --beam N         beam width of the full-context passes (default 4)
              --threads N      tinyasr worker pool size (default 4)
              --gcd N          use Grand Central Dispatch with N-way steps instead of the pool
              --low-cpu        tinyasr low_cpu mode
              --fast           push as fast as possible instead of in real time
              --chunk-ms N     size of each push (default 40)
              --matrix         run a preset matrix of beam / thread settings
              --no-text        do not print the recognised text
              --trim S         only use the first S seconds of each file
              --pad-ms N       append N ms of silence before finishing
              --words          print the final words with their times
              --timeline S     print every change of the text during the first S seconds of audio
              --lead-ms N      feed N ms of silence to the session before the recording
              --lead-noise-db X  make that lead-in white noise at X dBFS instead of digital silence
              --lead-if-mid-sound  only feed the lead-in when the recording begins mid-sound, as the app does
            """)
        exit(0)
    default:
        audioPaths.append(arg)
    }
}

guard !audioPaths.isEmpty else {
    FileHandle.standardError.write("no audio files given (see --help)\n".data(using: .utf8)!)
    exit(2)
}

do {
    let before = footprintMB()
    var t0 = now()
    let models = try ASRModels(
        recognizer: modelsDir.appendingPathComponent("en-ru-uk.tzf"),
        vad: modelsDir.appendingPathComponent("silero_vad.onnx"))
    let loadMs = (now() - t0) * 1000
    print(String(
        format: "models: loaded in %.0f ms, +%.0f MB, chunk %d ms, languages %@",
        loadMs, footprintMB() - before, models.chunkMs, models.languages.joined(separator: ",")))

    // What the app does at launch: one second of silence through a whole session, to page everything in.
    t0 = now()
    let warm = try ASRSession(models: models, options: SessionOptions(mode: base.mode))
    _ = warm.push([Float](repeating: 0, count: 16_000))
    _ = warm.finish()
    print(String(format: "warm-up: %.0f ms", (now() - t0) * 1000))

    var configs = [base]
    if matrix {
        configs = []
        for parallelism: Parallelism in [.single, .pool(2), .pool(4), .pool(6), .gcd(4), .gcd(6)] {
            var c = base
            c.parallelism = parallelism
            configs.append(c)
        }
        for (beam, low) in [(1, false), (4, true), (1, true)] {
            var c = base
            c.beam = beam
            c.lowCPU = low
            configs.append(c)
        }
    }

    for path in audioPaths {
        var clip = try AudioClip(contentsOf: URL(fileURLWithPath: path)).resampled()
        if let trimSeconds {
            clip.samples = Array(clip.samples.prefix(Int(trimSeconds * clip.sampleRate)))
        }
        print(String(format: "\n%@ (%.1f s, %@)", path, clip.duration, realtime ? "real time" : "fast"))
        for (index, config) in configs.enumerated() {
            let m = try measure(
                models: models, clip: clip, config: config, realtime: realtime, chunkMs: chunkMs, padMs: padMs,
                timeline: timeline, leadMs: leadMs, leadNoiseDb: leadNoiseDb, leadIfMidSound: leadIfMidSound)
            report(config, m, showText: showText && (index == 0 || !matrix))
            if showWords {
                print("    " + m.words.map { String(format: "%@[%.2f-%.2f]", $0.text, $0.start, $0.end) }.joined(separator: " "))
            }
        }
    }
    print(String(format: "\nfootprint at exit: %.0f MB", footprintMB()))
} catch {
    FileHandle.standardError.write("error: \(error)\n".data(using: .utf8)!)
    exit(1)
}
