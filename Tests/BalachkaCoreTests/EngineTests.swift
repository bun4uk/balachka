import Foundation
import Synchronization
import Testing
@testable import BalachkaCore

/// End-to-end tests against the real model. They need `make engine` and `make samples` to have run;
/// without the files they are skipped.
///
/// tinyasr paces its re-decodes by wall-clock time, so the exact text can differ between runs.
/// The assertions therefore look for words, not whole strings.
enum Fixtures {
    static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let recognizer = root.appendingPathComponent("build/models/en-ru-uk.tzf")
    static let vad = root.appendingPathComponent("build/models/silero_vad.onnx")

    static func sample(_ name: String) -> URL {
        root.appendingPathComponent("build/samples/\(name).wav")
    }

    static var available: Bool {
        [recognizer, vad, sample("uk"), sample("en")].allSatisfy { FileManager.default.fileExists(atPath: $0.path) }
    }
}

/// Collects engine events and lets a test wait for the one that ends a dictation.
final class EventLog: Sendable {
    private let events = Mutex<[DictationEngine.Event]>([])

    func record(_ event: DictationEngine.Event) {
        events.withLock { $0.append(event) }
    }

    var all: [DictationEngine.Event] { events.withLock { $0 } }

    func statistics(of generation: Int) -> CaptureStatistics? {
        for case .statistics(generation, let statistics) in all { return statistics }
        return nil
    }

    func waitForEnd(of generation: Int, timeout: TimeInterval = 30) async -> DictationEngine.Event? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            for event in all {
                switch event {
                case .finished(let g, _) where g == generation: return event
                case .cancelled(let g) where g == generation: return event
                case .failed(let g, _) where g == generation: return event
                case .loadFailed: return event
                default: continue
                }
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return nil
    }
}

/// A source with no audio that counts how often it is prepared, and can ask to be prepared the way a
/// microphone does when the device it records from has changed.
final class CountingSource: AudioSource, @unchecked Sendable {
    let output = RingBuffer(minimumCapacity: 1 << 10)
    var level: Float { 0 }
    var inputDescription: String { "nothing" }

    private let prepared = Atomic<Int>(0)
    private let handler = Mutex<(@Sendable () -> Void)?>(nil)

    var preparations: Int { prepared.load(ordering: .relaxed) }

    func prepare() { prepared.add(1, ordering: .relaxed) }
    func start() throws -> Double { 16_000 }
    func stop() {}

    func onNeedsPreparing(_ handler: @escaping @Sendable () -> Void) {
        self.handler.withLock { $0 = handler }
    }

    func ask() {
        handler.withLock { $0 }?()
    }

    func waitForPreparations(_ count: Int, timeout: TimeInterval = 5) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if preparations >= count { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return preparations >= count
    }
}

@Suite(.enabled(if: Fixtures.available), .serialized)
struct EngineTests {
    private func makeEngine(sample: String, log: EventLog) throws -> (DictationEngine, AudioClip) {
        let clip = try AudioClip(contentsOf: Fixtures.sample(sample))
        let engine = DictationEngine(
            configuration: .init(recognizer: Fixtures.recognizer, vad: Fixtures.vad),
            audio: FileAudioSource(clip: clip),
            onEvent: { log.record($0) })
        return (engine, clip)
    }

    @Test func modelsLoadAndListTheLanguages() throws {
        let models = try ASRModels(recognizer: Fixtures.recognizer, vad: Fixtures.vad)
        #expect(models.languages.contains("uk"))
        #expect(models.languages.contains("en"))
        #expect(models.chunkMs > 0)
    }

    @Test func aMissingModelFileIsReported() {
        #expect(throws: ASRError.self) {
            _ = try ASRModels(recognizer: URL(fileURLWithPath: "/nonexistent.tzf"), vad: Fixtures.vad)
        }
    }

    @Test func aCorruptModelIsRejectedNotCrashed() throws {
        let junk = FileManager.default.temporaryDirectory.appendingPathComponent("balachka-junk-\(UUID()).tzf")
        try Data(repeating: 0x42, count: 4096).write(to: junk)
        defer { try? FileManager.default.removeItem(at: junk) }
        #expect(throws: ASRError.self) {
            _ = try ASRModels(recognizer: junk, vad: Fixtures.vad)
        }
    }

    @Test func dictatesUkrainianLiveAndFinal() async throws {
        let log = EventLog()
        let (engine, clip) = try makeEngine(sample: "uk", log: log)
        let started = ContinuousClock.now
        let generation = engine.begin(options: SessionOptions(mode: .uk))
        try await Task.sleep(for: .seconds(clip.duration + 0.3))
        // A long sleep overshoots by a noticeable amount: measure how long the take really was.
        let held = ContinuousClock.now - started
        engine.end(generation)

        guard case .finished(_, let transcript)? = await log.waitForEnd(of: generation) else {
            Issue.record("the dictation did not finish: \(log.all)")
            return
        }
        let text = transcript.text.lowercased()
        for word in ["привіт", "диктування", "українською", "погода", "текст"] {
            #expect(text.contains(word), "missing \"\(word)\" in: \(transcript.text)")
        }
        // Everything is final once the dictation ends.
        #expect(transcript.open.isEmpty && transcript.tail.isEmpty)

        // Text must have appeared while the audio was still playing, not only at the end.
        let live = log.all.compactMap { event -> Transcript? in
            if case .transcript(generation, let t) = event { return t }
            return nil
        }
        #expect(live.count >= 3, "only \(live.count) live updates")
        #expect(live.contains { !$0.tail.isEmpty || !$0.open.isEmpty })

        // The audio of the take is described too: all of it arrived, and it was not silence.
        let statistics = try #require(log.statistics(of: generation))
        let expected = Double(held.components.seconds) + Double(held.components.attoseconds) / 1e18 + 0.12
        #expect(abs(statistics.duration - expected) < 0.15, "captured \(statistics.duration) s of \(expected) s")
        #expect(statistics.loudStart != nil)
        // Here the take begins while the models are still loading, and the wait for them is part of this.
        #expect((statistics.firstSamplesAfter ?? 9) < 1.5)
        #expect(statistics.dropped == 0)
        // The recording starts with speech; the first words come out well within a second of it.
        #expect((statistics.speechStart ?? 9) < 0.3, "first word at \(String(describing: statistics.speechStart))")
        let firstText = try #require(statistics.firstTextAfter)
        #expect(firstText > 0.2 && firstText < 1.0, "first text after \(firstText) s of audio")
    }

    @Test func aTakeThatBeginsMidWordKeepsItsFirstWord() async throws {
        let log = EventLog()
        var clip = try AudioClip(contentsOf: Fixtures.sample("uk"))
        // As if the speaker had started 120 ms before the microphone did.
        clip.samples.removeFirst(Int(clip.sampleRate * 0.12))
        let engine = DictationEngine(
            configuration: .init(recognizer: Fixtures.recognizer, vad: Fixtures.vad),
            audio: FileAudioSource(clip: clip),
            onEvent: { log.record($0) })
        let generation = engine.begin(options: SessionOptions(mode: .uk))
        try await Task.sleep(for: .seconds(4))
        engine.end(generation)

        guard case .finished(_, let transcript)? = await log.waitForEnd(of: generation) else {
            Issue.record("the dictation did not finish: \(log.all)")
            return
        }
        // Left to itself the recogniser drops the damaged word and starts this take at "Це перевірка".
        #expect(transcript.text.lowercased().hasPrefix("прив"), "the first word is gone: \(transcript.text)")
        #expect(log.statistics(of: generation)?.leadIn == 0.3)
    }

    @Test func dictatesEnglish() async throws {
        let log = EventLog()
        let (engine, clip) = try makeEngine(sample: "en", log: log)
        let generation = engine.begin(options: SessionOptions(mode: .en, startLanguage: .en))
        try await Task.sleep(for: .seconds(clip.duration + 0.3))
        engine.end(generation)

        guard case .finished(_, let transcript)? = await log.waitForEnd(of: generation) else {
            Issue.record("the dictation did not finish: \(log.all)")
            return
        }
        let text = transcript.text.lowercased()
        for word in ["dictation", "english", "speech", "recognition"] {
            #expect(text.contains(word), "missing \"\(word)\" in: \(transcript.text)")
        }
    }

    @Test func autoModePicksTheSpokenLanguage() async throws {
        let log = EventLog()
        let (engine, clip) = try makeEngine(sample: "en", log: log)
        // Start in Ukrainian on purpose: the recogniser has to switch.
        let generation = engine.begin(options: SessionOptions(mode: .auto, startLanguage: .uk))
        try await Task.sleep(for: .seconds(clip.duration + 0.3))
        engine.end(generation)

        guard case .finished(_, let transcript)? = await log.waitForEnd(of: generation) else {
            Issue.record("the dictation did not finish: \(log.all)")
            return
        }
        #expect(transcript.text.lowercased().contains("recognition"), "got: \(transcript.text)")
    }

    @Test func endingEarlyKeepsWhatWasSaid() async throws {
        let log = EventLog()
        let (engine, _) = try makeEngine(sample: "uk", log: log)
        let generation = engine.begin(options: SessionOptions(mode: .uk))
        try await Task.sleep(for: .seconds(3.5))
        engine.end(generation)

        guard case .finished(_, let transcript)? = await log.waitForEnd(of: generation) else {
            Issue.record("the dictation did not finish: \(log.all)")
            return
        }
        let text = transcript.text.lowercased()
        #expect(text.contains("привіт"), "got: \(transcript.text)")
        // The clip goes on for nine more seconds; none of that may show up.
        #expect(!text.contains("погода"), "got: \(transcript.text)")
    }

    @Test func cancelProducesNoTranscript() async throws {
        let log = EventLog()
        let (engine, _) = try makeEngine(sample: "uk", log: log)
        let generation = engine.begin(options: SessionOptions(mode: .uk))
        try await Task.sleep(for: .seconds(2))
        engine.cancel(generation)

        guard case .cancelled? = await log.waitForEnd(of: generation) else {
            Issue.record("expected a cancellation: \(log.all)")
            return
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(!log.all.contains { if case .finished = $0 { true } else { false } })
    }

    @Test func aSecondDictationStartsClean() async throws {
        let log = EventLog()
        let (engine, clip) = try makeEngine(sample: "en", log: log)

        let first = engine.begin(options: SessionOptions(mode: .en, startLanguage: .en))
        try await Task.sleep(for: .seconds(2))
        engine.cancel(first)
        _ = await log.waitForEnd(of: first)

        // The file source restarts from the top; nothing of the abandoned take may leak in.
        let second = engine.begin(options: SessionOptions(mode: .en, startLanguage: .en))
        try await Task.sleep(for: .seconds(clip.duration + 0.3))
        engine.end(second)
        guard case .finished(_, let transcript)? = await log.waitForEnd(of: second) else {
            Issue.record("the second dictation did not finish: \(log.all)")
            return
        }
        let text = transcript.text.lowercased()
        #expect(text.components(separatedBy: "dictation").count == 2, "got: \(transcript.text)")
        #expect(text.contains("recognition"))
    }

    @Test func aTapWithoutSpeechEndsEmpty() async throws {
        let log = EventLog()
        let silence = AudioClip(samples: [Float](repeating: 0, count: 48_000), sampleRate: 48_000)
        let engine = DictationEngine(
            configuration: .init(recognizer: Fixtures.recognizer, vad: Fixtures.vad),
            audio: FileAudioSource(clip: silence),
            onEvent: { log.record($0) })
        let generation = engine.begin(options: SessionOptions(mode: .uk))
        try await Task.sleep(for: .milliseconds(150))
        engine.end(generation)

        guard case .finished(_, let transcript)? = await log.waitForEnd(of: generation) else {
            Issue.record("the dictation did not finish: \(log.all)")
            return
        }
        #expect(transcript.isEmpty, "got: \(transcript.text)")
        #expect(log.statistics(of: generation)?.soundStart == nil)
        #expect(log.statistics(of: generation)?.speechStart == nil)
        // A take that begins quietly is given to the recogniser as it is.
        #expect(log.statistics(of: generation)?.leadIn == 0)
        #expect(log.statistics(of: generation)?.firstTextAfter == nil)
    }

    @Test func aSourceIsPreparedWhenItAsksButNotDuringATake() async throws {
        let log = EventLog()
        let source = CountingSource()
        let engine = DictationEngine(
            configuration: .init(recognizer: Fixtures.recognizer, vad: Fixtures.vad),
            audio: source,
            onEvent: { log.record($0) })
        // Once when the engine is created.
        #expect(await source.waitForPreparations(1))

        source.ask()
        #expect(await source.waitForPreparations(2))

        // While a take is running the source is left alone: preparing could replace what is recording.
        let generation = engine.begin(options: SessionOptions(mode: .uk))
        source.ask()
        engine.cancel(generation)
        _ = await log.waitForEnd(of: generation)
        #expect(source.preparations == 2)

        // After the take it is prepared again as soon as it asks.
        source.ask()
        #expect(await source.waitForPreparations(3))
    }
}
