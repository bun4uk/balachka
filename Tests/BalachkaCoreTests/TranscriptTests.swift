import Foundation
import Testing
@testable import BalachkaCore

@Suite struct ASREventTests {
    private func decode(_ json: String) throws -> [ASREvent] {
        try ASREvent.decode(json: Data(json.utf8))
    }

    @Test func decodesEveryEventType() throws {
        let events = try decode("""
            [{"type":"commit","words":[{"text":"Привіт,","start":0.52,"end":0.90},{"text":"світ.","start":0.95,"end":1.30}]},
             {"type":"partial","open":[{"text":"Це","start":1.5,"end":1.6}],"tail":[{"text":"тест","start":1.7,"end":1.9}]},
             {"type":"language","lang":"uk"},
             {"type":"eou","at":3.10,"p":0.930},
             {"type":"replace","words":[{"text":"Все.","start":0,"end":1}]}]
            """)
        #expect(events == [
            .commit([Word("Привіт,", start: 0.52, end: 0.90), Word("світ.", start: 0.95, end: 1.30)]),
            .partial(open: [Word("Це", start: 1.5, end: 1.6)], tail: [Word("тест", start: 1.7, end: 1.9)]),
            .language("uk"),
            .endOfUtterance(at: 3.10, probability: 0.930),
            .replace([Word("Все.", start: 0, end: 1)]),
        ])
    }

    @Test func joinIsOnlyPresentWhenTrue() throws {
        let events = try decode(#"[{"type":"commit","words":[{"text":"a","start":0,"end":1},{"text":"b","start":1,"end":2,"join":true}]}]"#)
        guard case .commit(let words) = events[0] else {
            Issue.record("expected a commit")
            return
        }
        #expect(words.map(\.join) == [false, true])
    }

    @Test func unescapesText() throws {
        let events = try decode(#"[{"type":"commit","words":[{"text":"\"so\\\n","start":0,"end":1}]}]"#)
        #expect(events == [.commit([Word("\"so\\\n", start: 0, end: 1)])])
    }

    @Test func unknownTypesAreKept() throws {
        #expect(try decode(#"[{"type":"future","x":1}]"#) == [.unknown("future")])
    }

    @Test func emptyAndMissingStringsYieldNothing() {
        #expect(ASREvent.decode(cString: nil).isEmpty)
        "[]".withCString { #expect(ASREvent.decode(cString: $0).isEmpty) }
        "not json".withCString { #expect(ASREvent.decode(cString: $0).isEmpty) }
    }
}

@Suite struct TranscriptTests {
    private func words(_ text: String) -> [Word] {
        text.split(separator: " ").map { Word(String($0)) }
    }

    @Test func partialsReplaceEachOther() {
        var t = Transcript()
        t.apply(.partial(open: [], tail: words("при")))
        #expect(t.text == "при")
        t.apply(.partial(open: words("Привіт"), tail: words("це")))
        #expect(t.open == "Привіт")
        #expect(t.tail == " це")
        #expect(t.text == "Привіт це")
    }

    @Test func commitAppendsAndClearsThePartial() {
        var t = Transcript()
        t.apply(.partial(open: words("Привіт"), tail: words("це")))
        t.apply(.commit(words("Привіт.")))
        #expect(t.committed == "Привіт.")
        #expect(t.open.isEmpty && t.tail.isEmpty)

        t.apply(.partial(open: words("Це тест"), tail: []))
        #expect(t.text == "Привіт. Це тест")
        t.apply(.commit(words("Це тест.")))
        #expect(t.text == "Привіт. Це тест.")
    }

    @Test func joinedWordsGetNoSpace() {
        var t = Transcript()
        t.apply(.commit([Word("你"), Word("好", join: true)]))
        #expect(t.text == "你好")
        t.apply(.partial(open: [Word("吗", join: true)], tail: []))
        #expect(t.text == "你好吗")
    }

    @Test func replaceRewritesCommittedTextWithParagraphs() {
        var t = Transcript()
        t.apply(.commit(words("Перше. Друге.")))
        t.apply(.replace([Word("Перше."), Word("\n\n", join: true), Word("Друге.", join: true)]))
        #expect(t.text == "Перше.\n\nДруге.")
        // A word after a line break never gets a space, joined or not.
        t.apply(.replace([Word("Перше."), Word("\n", join: true), Word("Друге.")]))
        #expect(t.text == "Перше.\nДруге.")
    }

    @Test func languageIsTracked() {
        var t = Transcript()
        #expect(t.language == nil)
        t.apply([.language("en"), .endOfUtterance(at: 1, probability: 0.9), .unknown("x")])
        #expect(t.language == "en")
        #expect(t.isEmpty)
    }
}

@Suite struct CutOffTests {
    private let cutOff = ASREvent.endOfUtterance(at: 3.5, probability: 0.2)
    private let finished = ASREvent.endOfUtterance(at: 3.5, probability: 0.9)

    @Test func anEllipsisFromACutOffBecomesAFullStop() {
        let events: [ASREvent] = [cutOff, .commit([Word("українською"), Word("мовою...")])]
        #expect(events.closingCutOffSentence() == [cutOff, .commit([Word("українською"), Word("мовою.")])])
    }

    @Test func aFinishedSentenceIsLeftAlone() {
        // No cut-off verdict: an ellipsis here is the model's own.
        let events: [ASREvent] = [finished, .commit([Word("Ну...")])]
        #expect(events.closingCutOffSentence() == events)
        #expect([ASREvent.commit([Word("Ну...")])].closingCutOffSentence() == [.commit([Word("Ну...")])])
    }

    @Test func otherEndMarksStay() {
        for text in ["справді?", "так!", "кінець."] {
            let events: [ASREvent] = [cutOff, .commit([Word(text)])]
            #expect(events.closingCutOffSentence() == events)
        }
    }

    @Test func onlyTheLastCommittedWordIsTouched() {
        let events: [ASREvent] = [.commit([Word("Так...")]), cutOff, .commit([Word("і"), Word("ще...")]), .language("uk")]
        #expect(events.closingCutOffSentence()
                == [.commit([Word("Так...")]), cutOff, .commit([Word("і"), Word("ще.")]), .language("uk")])
    }

    @Test func nothingCommittedIsFine() {
        #expect([cutOff].closingCutOffSentence() == [cutOff])
        #expect([cutOff, ASREvent.commit([])].closingCutOffSentence() == [cutOff, .commit([])])
    }
}

@Suite struct CaptureStatisticsTests {
    private func feed(_ statistics: inout CaptureStatistics, _ samples: [Float]) {
        samples.withUnsafeBufferPointer { statistics.add($0) }
    }

    @Test func findsWhereSoundAndVoiceBegin() {
        var statistics = CaptureStatistics(sampleRate: 1000)
        // Half a second of nothing (a headset still connecting), room noise, then a voice, in uneven blocks.
        feed(&statistics, [Float](repeating: 0, count: 300))
        feed(&statistics, [Float](repeating: 0, count: 200) + [Float](repeating: 0.001, count: 250))
        feed(&statistics, [Float](repeating: -0.002, count: 50) + [0.2, -0.5, 0.1])
        feed(&statistics, [Float](repeating: 0.3, count: 197))

        #expect(statistics.sampleCount == 1000)
        #expect(statistics.duration == 1.0)
        #expect(statistics.soundStart == 0.5)
        #expect(statistics.loudStart == 0.8)
        #expect(statistics.peak == 0.5)
        #expect(abs((statistics.peakDecibels ?? 0) + 6.02) < 0.01)
    }

    @Test func silenceHasNoStartAndNoLevel() {
        var statistics = CaptureStatistics(sampleRate: 48_000)
        feed(&statistics, [Float](repeating: 0, count: 4800))
        #expect(statistics.duration == 0.1)
        #expect(statistics.soundStart == nil)
        #expect(statistics.loudStart == nil)
        #expect(statistics.peakDecibels == nil)
    }
}

@Suite struct AudioInputDevicesTests {
    /// Whatever microphones this machine has (possibly none), the list must be self-consistent.
    @Test func listsInputDevicesConsistently() {
        let devices = AudioInputDevices.all()
        for device in devices {
            #expect(!device.uid.isEmpty)
            #expect(!device.name.isEmpty)
            #expect(AudioInputDevices.find(uid: device.uid) == device)
            #expect(AudioInputDevices.resolve(preferredUID: device.uid) == device)
        }
        #expect(Set(devices.map(\.uid)).count == devices.count)
        if let system = AudioInputDevices.systemDefault {
            #expect(devices.contains(system))
        }
        // A microphone that is not connected falls back to the system's default.
        #expect(AudioInputDevices.resolve(preferredUID: "no-such-device") == AudioInputDevices.systemDefault)
        #expect(AudioInputDevices.resolve(preferredUID: nil) == AudioInputDevices.systemDefault)
    }

    /// Choosing the very microphone that is the system's default is still something else to record: an
    /// engine built to follow the default would wander off with it when the default changes.
    @Test func aChosenMicrophoneIsNotTheSameTargetAsTheDefault() {
        let followed = CaptureTarget.wanted(preferredUID: nil)
        #expect(!followed.target.chosen)
        #expect(followed.device == AudioInputDevices.systemDefault)
        // A microphone that is not connected: the default is recorded, and it does not count as chosen.
        #expect(CaptureTarget.wanted(preferredUID: "no-such-device").target == followed.target)

        guard let system = AudioInputDevices.systemDefault else { return }
        let chosen = CaptureTarget.wanted(preferredUID: system.uid)
        #expect(chosen.target.chosen)
        #expect(chosen.device == system)
        #expect(chosen.target.device == followed.target.device)
        #expect(chosen.target != followed.target)
    }
}

@Suite struct RingBufferTests {
    @Test func roundTripsAcrossTheWrapPoint() {
        let ring = RingBuffer(minimumCapacity: 1024)
        #expect(ring.capacity == 1024)
        var out = [Float](repeating: 0, count: 700)
        var next: Float = 0
        for _ in 0..<10 {
            let block = (0..<700).map { _ -> Float in next += 1; return next }
            #expect(block.withUnsafeBufferPointer { ring.write($0.baseAddress!, count: $0.count) } == 700)
            #expect(out.withUnsafeMutableBufferPointer { ring.read(into: $0.baseAddress!, maxCount: 700) } == 700)
            #expect(out == block)
        }
        #expect(ring.overruns == 0)
        #expect(ring.availableToRead == 0)
        #expect(ring.totalWritten == 7000)
    }

    @Test func dropsWhatDoesNotFit() {
        let ring = RingBuffer(minimumCapacity: 1024)
        let block = [Float](repeating: 1, count: 1500)
        #expect(block.withUnsafeBufferPointer { ring.write($0.baseAddress!, count: $0.count) } == 1024)
        #expect(ring.overruns == 476)
        #expect(ring.availableToRead == 1024)
    }

    @Test func skipDiscardsOlderSamples() {
        let ring = RingBuffer(minimumCapacity: 1024)
        let block = (0..<100).map(Float.init)
        block.withUnsafeBufferPointer { _ = ring.write($0.baseAddress!, count: 100) }
        let mark = ring.totalWritten
        block.withUnsafeBufferPointer { _ = ring.write($0.baseAddress!, count: 10) }
        ring.skip(to: mark)
        #expect(ring.availableToRead == 10)
        ring.skip(to: 0)  // never moves backwards
        #expect(ring.availableToRead == 10)
        ring.skip(to: 1_000_000)  // never past what was written
        #expect(ring.availableToRead == 0)
    }

    @Test func survivesAConcurrentProducer() async {
        let ring = RingBuffer(minimumCapacity: 4096)
        let total = 200_000
        let producer = Task.detached {
            var value: Float = 0
            var block = [Float](repeating: 0, count: 257)
            var sent = 0
            while sent < total {
                let count = min(block.count, total - sent)
                for i in 0..<count { block[i] = value + Float(i) }
                let stored = block.withUnsafeBufferPointer { ring.write($0.baseAddress!, count: count) }
                // Retry what did not fit instead of dropping it, so the sequence stays checkable.
                value += Float(stored)
                sent += stored
                if stored < count { await Task.yield() }
            }
        }
        var expected: Float = 0
        var received = 0
        var buffer = [Float](repeating: 0, count: 311)
        var inOrder = true
        while received < total {
            let count = buffer.withUnsafeMutableBufferPointer { ring.read(into: $0.baseAddress!, maxCount: $0.count) }
            for i in 0..<count {
                if buffer[i] != expected { inOrder = false }
                expected += 1
            }
            received += count
            if count == 0 { await Task.yield() }
        }
        await producer.value
        #expect(inOrder)
    }
}

@Suite struct ResamplerTests {
    @Test func convertsRateAndKeepsTheTone() throws {
        let sourceRate = 48_000.0
        let seconds = 1.0
        let frequency = 440.0
        let input = (0..<Int(sourceRate * seconds)).map { Float(sin(2 * .pi * frequency * Double($0) / sourceRate)) * 0.5 }
        let resampler = try #require(Resampler(sourceRate: sourceRate))

        var output: [Float] = []
        // Feed it the way the app does: small uneven blocks.
        var offset = 0
        var block = 480
        input.withUnsafeBufferPointer { samples in
            while offset < samples.count {
                let end = min(offset + block, samples.count)
                resampler.process(UnsafeBufferPointer(rebasing: samples[offset..<end]), into: &output)
                offset = end
                block = block == 480 ? 512 : 480
            }
        }
        resampler.finish(into: &output)

        #expect(abs(output.count - 16_000) < 200)
        // A 440 Hz tone crosses zero 880 times a second, whatever the sample rate.
        let crossings = zip(output, output.dropFirst()).filter { ($0 < 0) != ($1 < 0) }.count
        #expect(abs(crossings - 880) < 12)
        #expect((output.map(abs).max() ?? 0) > 0.4)
    }

    @Test func passesThroughAtTheTargetRate() throws {
        let resampler = try #require(Resampler(sourceRate: 16_000))
        var output: [Float] = []
        [Float](repeating: 0.25, count: 100).withUnsafeBufferPointer { resampler.process($0, into: &output) }
        resampler.finish(into: &output)
        #expect(output == [Float](repeating: 0.25, count: 100))
    }
}


struct TakeOpeningTests {
    @Test func tellsATakeThatBeginsMidSoundFromAQuietOne() {
        let silence = [Float](repeating: 0, count: 960)
        let roomNoise = (0..<960).map { Float(sin(Double($0) * 1.7)) * 0.002 }  // about -57 dBFS
        let voice = (0..<960).map { Float(sin(Double($0) * 0.03)) * 0.2 }  // about -17 dBFS
        #expect(!TakeOpening.startsMidSound(silence))
        #expect(!TakeOpening.startsMidSound(roomNoise))
        #expect(TakeOpening.startsMidSound(voice))
        #expect(!TakeOpening.startsMidSound([]))
    }
}
