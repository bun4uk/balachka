import AVFAudio

/// Streaming mono sample-rate conversion to the 16 kHz the recogniser expects, with proper low-pass
/// filtering (dropping samples instead would alias and cost accuracy). Use from one thread.
public final class Resampler {
    public let sourceRate: Double
    public let targetRate: Double

    private let converter: AVAudioConverter?
    private let inputFormat: AVAudioFormat
    private let outputFormat: AVAudioFormat
    private var inputBuffer: AVAudioPCMBuffer
    private var outputBuffer: AVAudioPCMBuffer

    public init?(sourceRate: Double, targetRate: Double = ASRSession.sampleRate) {
        guard sourceRate > 0, targetRate > 0,
              let input = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: sourceRate, channels: 1, interleaved: false),
              let output = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: targetRate, channels: 1, interleaved: false),
              let inBuffer = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: 4096),
              let outBuffer = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: 4096)
        else { return nil }

        self.sourceRate = sourceRate
        self.targetRate = targetRate
        inputFormat = input
        outputFormat = output
        inputBuffer = inBuffer
        outputBuffer = outBuffer

        if sourceRate == targetRate {
            converter = nil
        } else {
            guard let converter = AVAudioConverter(from: input, to: output) else { return nil }
            converter.sampleRateConverterQuality = AVAudioQuality.high.rawValue
            self.converter = converter
        }
    }

    /// Converts `input` and appends the result to `output`.
    public func process(_ input: UnsafeBufferPointer<Float>, into output: inout [Float]) {
        guard !input.isEmpty, let source = input.baseAddress else { return }
        guard converter != nil else {
            output.append(contentsOf: input)
            return
        }
        if inputBuffer.frameCapacity < input.count,
           let bigger = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(input.count)) {
            inputBuffer = bigger
        }
        let count = min(input.count, Int(inputBuffer.frameCapacity))
        inputBuffer.floatChannelData![0].update(from: source, count: count)
        inputBuffer.frameLength = AVAudioFrameCount(count)
        run(feeding: inputBuffer, into: &output)
    }

    /// Flushes what the converter still holds; call once when the audio ends.
    public func finish(into output: inout [Float]) {
        guard converter != nil else { return }
        run(feeding: nil, into: &output)
    }

    private func run(feeding input: AVAudioPCMBuffer?, into output: inout [Float]) {
        guard let converter else { return }
        let expected = Int((Double(input?.frameLength ?? 0) * targetRate / sourceRate).rounded(.up)) + 256
        if Int(outputBuffer.frameCapacity) < expected,
           let bigger = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: AVAudioFrameCount(expected)) {
            outputBuffer = bigger
        }

        // The converter pulls its input: hand over the buffer once, then say "nothing more for now"
        // (or "end of stream" when flushing) so it keeps its filter state for the next call.
        nonisolated(unsafe) var pending = input
        let ending = input == nil
        while true {
            outputBuffer.frameLength = 0
            var error: NSError?
            let status = converter.convert(to: outputBuffer, error: &error) { _, inputStatus in
                if let buffer = pending {
                    pending = nil
                    inputStatus.pointee = .haveData
                    return buffer
                }
                inputStatus.pointee = ending ? .endOfStream : .noDataNow
                return nil
            }
            let produced = Int(outputBuffer.frameLength)
            if produced > 0 {
                output.append(contentsOf: UnsafeBufferPointer(start: outputBuffer.floatChannelData![0], count: produced))
            }
            // Only a full output buffer means there may be more to collect.
            if status != .haveData || produced < Int(outputBuffer.frameCapacity) { break }
        }
    }
}
