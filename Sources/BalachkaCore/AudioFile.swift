import AVFAudio

public enum AudioFileError: Error, CustomStringConvertible {
    case unreadable(URL, String)

    public var description: String {
        switch self {
        case .unreadable(let url, let reason): "Cannot read audio file \(url.path): \(reason)"
        }
    }
}

/// A whole audio file decoded to mono float samples at its own sample rate.
public struct AudioClip: Sendable {
    public var samples: [Float]
    public var sampleRate: Double

    public var duration: Double { Double(samples.count) / sampleRate }

    public init(samples: [Float], sampleRate: Double) {
        self.samples = samples
        self.sampleRate = sampleRate
    }

    public init(contentsOf url: URL) throws {
        do {
            let file = try AVAudioFile(forReading: url)
            let format = file.processingFormat
            let frames = AVAudioFrameCount(file.length)
            guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else {
                throw AudioFileError.unreadable(url, "empty or unsupported file")
            }
            try file.read(into: buffer)
            guard let channels = buffer.floatChannelData else {
                throw AudioFileError.unreadable(url, "not decodable to float samples")
            }
            let count = Int(buffer.frameLength)
            let channelCount = Int(format.channelCount)
            var mono = [Float](repeating: 0, count: count)
            for channel in 0..<channelCount {
                let data = channels[channel]
                for i in 0..<count { mono[i] += data[i] }
            }
            if channelCount > 1 {
                let scale = 1 / Float(channelCount)
                for i in 0..<count { mono[i] *= scale }
            }
            samples = mono
            sampleRate = format.sampleRate
        } catch let error as AudioFileError {
            throw error
        } catch {
            throw AudioFileError.unreadable(url, error.localizedDescription)
        }
    }

    /// The clip at the recogniser's sample rate.
    public func resampled(to rate: Double = ASRSession.sampleRate) -> AudioClip {
        guard rate != sampleRate, let resampler = Resampler(sourceRate: sampleRate, targetRate: rate) else {
            return self
        }
        var out: [Float] = []
        out.reserveCapacity(Int(Double(samples.count) * rate / sampleRate) + 1024)
        samples.withUnsafeBufferPointer { resampler.process($0, into: &out) }
        resampler.finish(into: &out)
        return AudioClip(samples: out, sampleRate: rate)
    }
}
