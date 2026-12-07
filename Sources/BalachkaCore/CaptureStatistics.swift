import Foundation

/// What the audio of one take looked like. It goes to the log, to tell a slow or silent microphone
/// (a Bluetooth headset that is still switching its microphone on) from a slow recogniser.
public struct CaptureStatistics: Equatable, Sendable {
    /// Samples received, at `sampleRate`.
    public private(set) var sampleCount = 0
    public var sampleRate: Double
    /// Largest sample magnitude, 0...1.
    public private(set) var peak: Float = 0
    /// Seconds into the take of the first sample that was not digital silence: the device is delivering.
    public private(set) var soundStart: Double?
    /// Seconds into the take of the first sample above `loudFloor`: most likely a voice.
    public private(set) var loudStart: Double?
    /// How long after the dictation was requested the first samples arrived.
    public var firstSamplesAfter: Double?
    /// Samples lost because recognition fell behind the microphone.
    public var dropped = 0
    /// Seconds into the take at which the first recognised word begins, by the recogniser's own timing
    /// (good to about a tenth of a second). Unlike `loudStart`, a key click or a headset's start-up pop
    /// does not count.
    public var speechStart: Double?
    /// Seconds of audio that had been heard when the first text came out.
    public var firstTextAfter: Double?
    /// Seconds of silence the recogniser was given before the take because it began in the middle of a
    /// sound (see `TakeOpening`); 0 for a take that began quietly.
    public var leadIn = 0.0

    /// Anything above this is not digital silence (-100 dBFS).
    public static let soundFloor: Float = 0.00001
    /// Room noise stays below this, speech into a nearby microphone rises above it (-40 dBFS).
    public static let loudFloor: Float = 0.01

    public init(sampleRate: Double) {
        self.sampleRate = sampleRate
    }

    /// Seconds of audio received.
    public var duration: Double {
        sampleRate > 0 ? Double(sampleCount) / sampleRate : 0
    }

    /// The peak in dBFS; nil for digital silence.
    public var peakDecibels: Double? {
        peak > 0 ? 20 * log10(Double(peak)) : nil
    }

    public mutating func add(_ samples: UnsafeBufferPointer<Float>) {
        for (index, sample) in samples.enumerated() {
            let magnitude = abs(sample)
            guard magnitude > peak else { continue }
            // Only a new maximum can be the first to cross a floor.
            if soundStart == nil, magnitude > Self.soundFloor { soundStart = time(of: sampleCount + index) }
            if loudStart == nil, magnitude > Self.loudFloor { loudStart = time(of: sampleCount + index) }
            peak = magnitude
        }
        sampleCount += samples.count
    }

    private func time(of position: Int) -> Double {
        sampleRate > 0 ? Double(position) / sampleRate : 0
    }
}
