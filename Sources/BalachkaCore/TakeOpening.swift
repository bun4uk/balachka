import Foundation

/// How a take begins.
///
/// A take that starts in the middle of a sound (the speaker was already talking when the key went down, or
/// started before the microphone was running) reads to the recogniser like a word with no beginning: it
/// can drop that word and show the first text up to a second later. Given a moment of digital silence
/// before such a take, it keeps the word. Takes that begin quietly are left alone: silence in front of
/// room noise can itself be taken for the start of speech, and now and then the recogniser then writes
/// words nobody said.
public enum TakeOpening {
    /// How much of the take is looked at, in seconds.
    public static let window = 0.02
    /// RMS level above which the take is already in the middle of a sound (-40 dBFS).
    public static let loudness: Float = 0.01

    /// Whether these first samples of a take are the middle of a sound rather than quiet before one.
    public static func startsMidSound(_ samples: UnsafeBufferPointer<Float>) -> Bool {
        guard !samples.isEmpty else { return false }
        var energy: Float = 0
        for sample in samples { energy += sample * sample }
        return (energy / Float(samples.count)).squareRoot() > loudness
    }

    public static func startsMidSound(_ samples: [Float]) -> Bool {
        samples.withUnsafeBufferPointer { startsMidSound($0) }
    }
}
