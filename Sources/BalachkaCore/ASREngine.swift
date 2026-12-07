import CTinyASR
import Foundation

public enum ASRError: Error, CustomStringConvertible {
    case unreadableModel(URL, String)
    case loadFailed(String)
    case unsupportedVersion(found: UInt32, expected: UInt32)
    case missingLanguage(String, available: [String])
    case sessionFailed

    public var description: String {
        switch self {
        case .unreadableModel(let url, let reason):
            "Cannot read model file \(url.path): \(reason)"
        case .loadFailed(let reason):
            "tinyasr rejected the model: \(reason)"
        case .unsupportedVersion(let found, let expected):
            "tinyasr version \(found) is not supported (built for \(expected))"
        case .missingLanguage(let code, let available):
            "The model has no \"\(code)\" language (it has: \(available.joined(separator: ", ")))"
        case .sessionFailed:
            "tinyasr could not start a session"
        }
    }
}

/// The languages this app dictates in. Raw values are tinyasr language codes.
public enum Language: String, CaseIterable, Sendable {
    case uk, en
}

public enum LanguageMode: String, CaseIterable, Sendable {
    /// Ukrainian; English words still come out in Latin script.
    case uk
    case en
    /// Picks between Ukrainian and English per sentence, at twice the cost of the full-context passes.
    case auto

    public var languages: [Language] {
        switch self {
        case .uk: [.uk]
        case .en: [.en]
        case .auto: [.uk, .en]
        }
    }
}

/// How the bigger steps of a recognition pass are spread over cores.
public enum Parallelism: Sendable, Equatable {
    case single
    /// tinyasr's own worker threads.
    case pool(Int)
    /// Grand Central Dispatch (`concurrentPerform`).
    case gcd(Int)
}

/// The loaded recogniser and VAD. Load once and keep for the life of the process (~46 MB).
public final class ASRModels: @unchecked Sendable {
    /// The tinyasr library / model-format version this code was written against.
    public static let supportedVersion: UInt32 = 9

    let handle: OpaquePointer
    public let chunkMs: Int
    public let languages: [String]

    public init(recognizer: URL, vad: URL, parallelism: Parallelism = .single) throws {
        let version = tinyasr_version()
        guard version == Self.supportedVersion else {
            throw ASRError.unsupportedVersion(found: version, expected: Self.supportedVersion)
        }

        let asrData = try Self.read(recognizer)
        let vadData = try Self.read(vad)
        var reason = [CChar](repeating: 0, count: 256)
        let loaded = asrData.withUnsafeBytes { asr in
            vadData.withUnsafeBytes { vad in
                tinyasr_load(
                    asr.bindMemory(to: UInt8.self).baseAddress, asr.count,
                    vad.bindMemory(to: UInt8.self).baseAddress, vad.count,
                    &reason, reason.count)
            }
        }
        guard let loaded else {
            throw ASRError.loadFailed(reason.withUnsafeBufferPointer { String(cString: $0.baseAddress!) })
        }

        let available = (0..<tinyasr_lang_count(loaded)).compactMap { index in
            tinyasr_lang(loaded, index).map { String(cString: $0) }
        }
        // tinyasr silently ignores codes the model lacks and, if none is left, recognises in *every* language
        // of the model. Refuse to run rather than let that happen.
        for language in Language.allCases where !available.contains(language.rawValue) {
            tinyasr_free(loaded)
            throw ASRError.missingLanguage(language.rawValue, available: available)
        }

        handle = loaded
        languages = available
        chunkMs = Int(tinyasr_chunk_ms(loaded))
        setParallelism(parallelism)
    }

    deinit {
        tinyasr_free(handle)
    }

    /// Only call while no session of these models exists.
    public func setParallelism(_ parallelism: Parallelism) {
        switch parallelism {
        case .single:
            tinyasr_set_threads(handle, 1)
        case .pool(let threads):
            tinyasr_set_threads(handle, UInt32(max(1, threads)))
        case .gcd(let threads):
            tinyasr_set_parallel_for(handle, { _, count, task, context in
                guard let task else { return }
                nonisolated(unsafe) let context = context
                DispatchQueue.concurrentPerform(iterations: count) { index in
                    task(context, index)
                }
            }, nil, UInt32(max(1, threads)))
        }
    }

    private static func read(_ url: URL) throws -> Data {
        do {
            return try Data(contentsOf: url, options: .mappedIfSafe)
        } catch {
            throw ASRError.unreadableModel(url, error.localizedDescription)
        }
    }
}

public struct SessionOptions: Sendable, Equatable {
    public var mode: LanguageMode
    /// Which language an `.auto` session starts in (tinyasr would otherwise start in the model's first).
    public var startLanguage: Language
    /// Beam width of the full-context passes; 1 is greedy.
    public var beam: Int
    /// Cheaper, slower-refreshing mid-sentence re-decodes.
    public var lowCPU: Bool

    public init(mode: LanguageMode = .uk, startLanguage: Language = .uk, beam: Int = 4, lowCPU: Bool = false) {
        self.mode = mode
        self.startLanguage = startLanguage
        self.beam = beam
        self.lowCPU = lowCPU
    }
}

/// One live dictation. Not thread-safe: create, feed and free it on a single thread.
/// A session is spent after `finish()`.
public final class ASRSession {
    public static let sampleRate = 16_000.0

    private let handle: OpaquePointer
    private let models: ASRModels

    public init(models: ASRModels, options: SessionOptions = SessionOptions()) throws {
        let allowed = options.mode.languages
        let start = allowed.contains(options.startLanguage) ? options.startLanguage : allowed[0]
        let codes = allowed.map(\.rawValue).joined(separator: ",")
        guard let session = tinyasr_session_new(
            models.handle, codes, start.rawValue, nil, UInt32(max(1, options.beam)), options.lowCPU ? 1 : 0)
        else {
            throw ASRError.sessionFailed
        }
        handle = session
        self.models = models
    }

    deinit {
        tinyasr_session_free(handle)
    }

    /// Feeds 16 kHz mono samples in [-1, 1]; any length.
    public func push(_ samples: UnsafeBufferPointer<Float>) -> [ASREvent] {
        ASREvent.decode(cString: tinyasr_session_push(handle, samples.baseAddress, samples.count))
    }

    public func push(_ samples: [Float]) -> [ASREvent] {
        samples.withUnsafeBufferPointer { push($0) }
    }

    /// End of audio: returns the last events, after which everything is final.
    public func finish() -> [ASREvent] {
        ASREvent.decode(cString: tinyasr_session_finish(handle))
    }

    public var language: String? {
        tinyasr_session_lang(handle).map { String(cString: $0) }
    }
}
