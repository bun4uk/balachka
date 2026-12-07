import Foundation
import Synchronization

/// Where dictation audio comes from: the microphone, or a file standing in for it.
///
/// `prepare`, `start` and `stop` are always called from one serial queue. Samples are mono floats at the
/// rate `start` returns, written to `output` from whatever thread the source captures on.
public protocol AudioSource: AnyObject, Sendable {
    var output: RingBuffer { get }
    /// Peak input level of the latest buffer, 0...1.
    var level: Float { get }
    /// What is being captured, for logs ("MacBook Pro Microphone, built-in, 48000 Hz"). Valid after `start`,
    /// read from the same queue.
    var inputDescription: String { get }
    /// Does whatever makes the next `start` faster. Optional to call.
    func prepare()
    /// Starts capturing and returns the sample rate of what is written to `output`.
    func start() throws -> Double
    /// Stops capturing; nothing is written to `output` once this returns.
    func stop()
    /// Chooses the device to capture from by its UID; nil follows the system's default input. Takes effect
    /// with the next `prepare` or `start`. Sources that are not a microphone ignore it.
    func selectInput(uid: String?)
    /// Has `handler` called, from any thread, whenever calling `prepare` again would make the next `start`
    /// faster: the device to capture from has changed, say. Sources with nothing to prepare ignore it.
    func onNeedsPreparing(_ handler: @escaping @Sendable () -> Void)
}

extension AudioSource {
    public func selectInput(uid: String?) {}
    public func onNeedsPreparing(_ handler: @escaping @Sendable () -> Void) {}
}

/// A level value shared between the audio thread and the UI without locking.
final class LevelMeter: Sendable {
    private let bits = Atomic<UInt32>(0)

    var value: Float {
        get { Float(bitPattern: bits.load(ordering: .relaxed)) }
        set { bits.store(newValue.bitPattern, ordering: .relaxed) }
    }
}

/// A boolean shared between threads.
final class AtomicFlag: Sendable {
    private let state = Atomic<Bool>(false)

    var isSet: Bool {
        get { state.load(ordering: .relaxed) }
        set { state.store(newValue, ordering: .relaxed) }
    }
}

/// Plays an audio clip into the ring in real time, as if it were spoken into a microphone.
/// After the clip it keeps delivering silence, like a microphone would, until stopped.
public final class FileAudioSource: AudioSource, @unchecked Sendable {
    public let output = RingBuffer(minimumCapacity: 1 << 19)
    public var level: Float { meter.value }
    public var inputDescription: String { "audio file, \(Int(clip.sampleRate)) Hz" }

    private let clip: AudioClip
    private let meter = LevelMeter()
    private let running = AtomicFlag()
    private var thread: Thread?
    private var done: DispatchSemaphore?

    public init(clip: AudioClip) {
        self.clip = clip
    }

    public func prepare() {}

    public func start() throws -> Double {
        stop()
        running.isSet = true
        let finished = DispatchSemaphore(value: 0)
        done = finished

        let clip = clip
        let output = output
        let meter = meter
        let running = running
        let thread = Thread {
            let frames = max(1, Int(clip.sampleRate / 100))  // 10 ms, like a hardware buffer
            let silence = [Float](repeating: 0, count: frames)
            let start = DispatchTime.now().uptimeNanoseconds
            var position = 0
            clip.samples.withUnsafeBufferPointer { samples in
                while running.isSet {
                    let due = start + UInt64(Double(position + frames) / clip.sampleRate * 1e9)
                    let current = DispatchTime.now().uptimeNanoseconds
                    if due > current { Thread.sleep(forTimeInterval: Double(due - current) / 1e9) }

                    if position < samples.count {
                        let count = min(frames, samples.count - position)
                        let slice = UnsafeBufferPointer(rebasing: samples[position..<position + count])
                        output.write(slice.baseAddress!, count: count)
                        meter.value = slice.reduce(0) { max($0, abs($1)) }
                    } else {
                        silence.withUnsafeBufferPointer { _ = output.write($0.baseAddress!, count: frames) }
                        meter.value = 0
                    }
                    position += frames
                }
            }
            meter.value = 0
            finished.signal()
        }
        thread.qualityOfService = .userInteractive
        self.thread = thread
        thread.start()
        return clip.sampleRate
    }

    public func stop() {
        guard let done else { return }
        running.isSet = false
        done.wait()
        self.done = nil
        thread = nil
    }
}
