import Foundation
import Synchronization

/// Runs dictations: owns the models, the audio source and the one thread that talks to tinyasr.
///
/// `begin` / `end` / `cancel` may be called from any thread and return immediately. Results arrive through
/// `onEvent`, called from background threads; every event of a dictation carries its generation number so a
/// late event of an abandoned dictation can be told apart.
public final class DictationEngine: @unchecked Sendable {
    public struct Configuration: Sendable {
        public var recognizer: URL
        public var vad: URL
        public var parallelism: Parallelism
        /// Capture keeps running this long after `end`, so the last syllable is not cut off.
        public var tail: TimeInterval
        /// End a take with a full stop where tinyasr would write "..." because the audio stopped abruptly
        /// (see `closingCutOffSentence`).
        public var closesCutOffSentence: Bool
        /// Silence the recogniser is given before a take that begins in the middle of a sound, so that it
        /// does not lose the first word (see `TakeOpening`). It takes no time; 0 turns it off.
        public var leadIn: TimeInterval

        public init(
            recognizer: URL, vad: URL, parallelism: Parallelism = .gcd(4), tail: TimeInterval = 0.12,
            closesCutOffSentence: Bool = true, leadIn: TimeInterval = 0.3
        ) {
            self.recognizer = recognizer
            self.vad = vad
            self.parallelism = parallelism
            self.tail = tail
            self.closesCutOffSentence = closesCutOffSentence
            self.leadIn = leadIn
        }
    }

    public enum Event: Sendable {
        /// The models are loaded and warm.
        case ready(seconds: Double)
        case loadFailed(String)
        /// Audio is being captured from `input`; `seconds` is how long starting it took from `begin`.
        case capturing(generation: Int, seconds: Double, input: String)
        case transcript(generation: Int, Transcript)
        /// What the audio of the dictation was like; sent just before `finished`.
        case statistics(generation: Int, CaptureStatistics)
        /// The dictation ended: the transcript is final.
        case finished(generation: Int, Transcript)
        case cancelled(generation: Int)
        case failed(generation: Int, String)
    }

    private struct Job {
        var generation: Int
        var options: SessionOptions
        var sampleRate: Double
        /// Position in the ring where this dictation's audio starts.
        var mark: Int
        /// When `begin` was called.
        var requested: Double
    }

    private enum Control { case run, stop, cancel }

    private let configuration: Configuration
    private let audio: any AudioSource
    private let onEvent: @Sendable (Event) -> Void

    private let audioQueue = DispatchQueue(label: "balachka.audio", qos: .userInteractive)
    /// Generation being captured. Only touched on `audioQueue`.
    private var capturing: Int?

    private let condition = NSCondition()
    private var jobs: [Job] = []

    private let lastGeneration = Atomic<Int>(0)
    private let stopGeneration = Atomic<Int>(0)
    private let cancelGeneration = Atomic<Int>(0)

    /// The longest stretch of audio handed to the recogniser in one call.
    private static let maxPush = Int(ASRSession.sampleRate * 0.32)

    public init(configuration: Configuration, audio: any AudioSource, onEvent: @escaping @Sendable (Event) -> Void) {
        self.configuration = configuration
        self.audio = audio
        self.onEvent = onEvent

        let worker = Thread { [self] in work() }
        worker.name = "balachka.asr"
        worker.qualityOfService = .userInteractive
        // The recogniser's beam search runs on this thread; give it more than the 512 KB default.
        worker.stackSize = 4 << 20
        worker.start()

        // Whatever the source has to redo (a new engine for another device, say) is done between
        // dictations, not when the hotkey goes down.
        audio.onNeedsPreparing { [weak self] in self?.prepareAudio() }
        audioQueue.async { audio.prepare() }
    }

    /// Starts a dictation right away and returns its generation.
    @discardableResult
    public func begin(options: SessionOptions) -> Int {
        let generation = lastGeneration.add(1, ordering: .relaxed).newValue
        let pressed = Self.now()
        audioQueue.async { [self] in
            guard cancelGeneration.load(ordering: .relaxed) < generation else {
                onEvent(.cancelled(generation: generation))
                return
            }
            if let previous = capturing {
                // A dictation that was never ended: abandon it.
                audio.stop()
                raise(cancelGeneration, to: previous)
            }
            // Nothing is being written right now, so this is exactly where the new audio begins.
            let mark = audio.output.totalWritten
            do {
                let sampleRate = try audio.start()
                capturing = generation
                onEvent(.capturing(
                    generation: generation, seconds: Self.now() - pressed, input: audio.inputDescription))
                condition.lock()
                jobs.append(Job(
                    generation: generation, options: options, sampleRate: sampleRate, mark: mark, requested: pressed))
                condition.signal()
                condition.unlock()
            } catch {
                capturing = nil
                onEvent(.failed(generation: generation, "\(error)"))
            }
        }
        return generation
    }

    /// Ends the dictation: capture stops after the configured tail and the final transcript follows.
    public func end(_ generation: Int) {
        audioQueue.asyncAfter(deadline: .now() + configuration.tail) { [self] in
            guard capturing == generation else { return }
            audio.stop()
            capturing = nil
            raise(stopGeneration, to: generation)
        }
    }

    /// Abandons the dictation; no transcript follows.
    public func cancel(_ generation: Int) {
        audioQueue.async { [self] in
            if capturing == generation {
                audio.stop()
                capturing = nil
            }
            raise(cancelGeneration, to: generation)
        }
    }

    /// Current input level, 0...1.
    public var level: Float { audio.level }

    /// Records from the input device with this UID from the next dictation on; nil follows the system's default.
    public func selectInput(uid: String?) {
        audioQueue.async { [self] in
            audio.selectInput(uid: uid)
            if capturing == nil { audio.prepare() }
        }
    }

    /// Gets the audio source ready again, e.g. once microphone access has been granted.
    public func prepareAudio() {
        audioQueue.async { [self] in
            if capturing == nil { audio.prepare() }
        }
    }

    // MARK: - Recognition thread

    private func work() {
        var models: ASRModels?
        let started = Self.now()
        do {
            let loaded = try ASRModels(
                recognizer: configuration.recognizer, vad: configuration.vad, parallelism: configuration.parallelism)
            // One second of silence through a whole session pages the model in and spins up the worker
            // threads. A first pass that runs too slowly would make tinyasr drop live text for that session.
            let warmUp = try ASRSession(models: loaded)
            _ = warmUp.push([Float](repeating: 0, count: Int(ASRSession.sampleRate)))
            _ = warmUp.finish()
            models = loaded
            onEvent(.ready(seconds: Self.now() - started))
        } catch {
            onEvent(.loadFailed("\(error)"))
        }

        while true {
            condition.lock()
            while jobs.isEmpty { condition.wait() }
            let job = jobs.removeFirst()
            condition.unlock()

            guard let models else {
                onEvent(.failed(generation: job.generation, "The speech model is not loaded"))
                continue
            }
            autoreleasepool { transcribe(job, with: models) }
        }
    }

    private func transcribe(_ job: Job, with models: ASRModels) {
        let generation = job.generation
        let ring = audio.output
        ring.skip(to: job.mark)

        guard control(of: generation) != .cancel else {
            onEvent(.cancelled(generation: generation))
            return
        }
        guard let session = try? ASRSession(models: models, options: job.options),
              let resampler = Resampler(sourceRate: job.sampleRate)
        else {
            onEvent(.failed(generation: generation, "Could not start recognition"))
            return
        }

        var transcript = Transcript()
        var statistics = CaptureStatistics(sampleRate: job.sampleRate)
        let droppedBefore = ring.overruns
        var captured = [Float](repeating: 0, count: 4096)
        var samples: [Float] = []
        samples.reserveCapacity(8192)

        // The first moments of the take are held back until it is clear how it begins.
        var opening: [Float]? = []
        let openingCount = max(1, Int(job.sampleRate * TakeOpening.window))

        func settleOpening() {
            guard let held = opening else { return }
            opening = nil
            let leadIn = max(0, configuration.leadIn)
            if leadIn > 0, held.count >= openingCount, TakeOpening.startsMidSound(Array(held.prefix(openingCount))) {
                statistics.leadIn = leadIn
                transcript.apply(session.push([Float](repeating: 0, count: Int(leadIn * ASRSession.sampleRate))))
            }
            held.withUnsafeBufferPointer { resampler.process($0, into: &samples) }
        }

        func noteSpeechStart(_ events: [ASREvent]) {
            guard statistics.speechStart == nil, let start = Self.firstCommittedWordStart(in: events) else { return }
            // The session's clock runs ahead of the take's by the lead-in.
            statistics.speechStart = max(0, start - statistics.leadIn)
        }

        func recognise() {
            guard !samples.isEmpty else { return }
            let before = transcript
            samples.withUnsafeBufferPointer { buffer in
                var offset = 0
                while offset < buffer.count {
                    let end = min(offset + Self.maxPush, buffer.count)
                    let events = session.push(UnsafeBufferPointer(rebasing: buffer[offset..<end]))
                    noteSpeechStart(events)
                    transcript.apply(events)
                    offset = end
                }
            }
            samples.removeAll(keepingCapacity: true)
            if transcript != before {
                if statistics.firstTextAfter == nil, !transcript.isEmpty {
                    statistics.firstTextAfter = statistics.duration
                }
                onEvent(.transcript(generation: generation, transcript))
            }
        }

        while true {
            // Read the control state first: `stop` is only raised once capture has ended, so if the ring
            // is empty afterwards, there is truly nothing left.
            let control = control(of: generation)
            if control == .cancel {
                onEvent(.cancelled(generation: generation))
                return
            }

            let count = captured.withUnsafeMutableBufferPointer { ring.read(into: $0.baseAddress!, maxCount: $0.count) }
            if count > 0 {
                if statistics.firstSamplesAfter == nil { statistics.firstSamplesAfter = Self.now() - job.requested }
                captured.withUnsafeBufferPointer {
                    let fresh = UnsafeBufferPointer(rebasing: $0[0..<count])
                    statistics.add(fresh)
                    if opening == nil {
                        resampler.process(fresh, into: &samples)
                    } else {
                        opening?.append(contentsOf: fresh)
                    }
                }
                if let held = opening, held.count >= openingCount { settleOpening() }
                recognise()
                continue
            }

            if control == .stop {
                settleOpening()
                resampler.finish(into: &samples)
                recognise()
                let last = session.finish()
                noteSpeechStart(last)
                transcript.apply(configuration.closesCutOffSentence ? last.closingCutOffSentence() : last)
                statistics.dropped = ring.overruns - droppedBefore
                onEvent(.statistics(generation: generation, statistics))
                onEvent(.finished(generation: generation, transcript))
                return
            }

            Thread.sleep(forTimeInterval: 0.01)
        }
    }

    /// When the first final word of these events begins, in the session's own time.
    private static func firstCommittedWordStart(in events: [ASREvent]) -> Double? {
        for case .commit(let words) in events {
            if let first = words.first(where: { !$0.text.isEmpty }) { return Double(first.start) }
        }
        return nil
    }

    private func control(of generation: Int) -> Control {
        if cancelGeneration.load(ordering: .relaxed) >= generation { return .cancel }
        if stopGeneration.load(ordering: .relaxed) >= generation { return .stop }
        return .run
    }

    private func raise(_ atomic: borrowing Atomic<Int>, to value: Int) {
        var current = atomic.load(ordering: .relaxed)
        while current < value {
            let (exchanged, original) = atomic.compareExchange(
                expected: current, desired: value, ordering: .relaxed)
            if exchanged { return }
            current = original
        }
    }

    private static func now() -> Double {
        Double(DispatchTime.now().uptimeNanoseconds) / 1e9
    }
}
