import Foundation

/// One recognised word. `join` means "written without a space before it".
public struct Word: Decodable, Equatable, Sendable {
    public var text: String
    public var start: Float
    public var end: Float
    public var join: Bool

    public init(_ text: String, start: Float = 0, end: Float = 0, join: Bool = false) {
        self.text = text
        self.start = start
        self.end = end
        self.join = join
    }

    private enum CodingKeys: String, CodingKey { case text, start, end, join }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        text = try c.decode(String.self, forKey: .text)
        start = try c.decodeIfPresent(Float.self, forKey: .start) ?? 0
        end = try c.decodeIfPresent(Float.self, forKey: .end) ?? 0
        // tinyasr only writes "join" when it is true.
        join = try c.decodeIfPresent(Bool.self, forKey: .join) ?? false
    }
}

/// An event of a live tinyasr session (the JSON array returned by push / finish).
public enum ASREvent: Decodable, Equatable, Sendable {
    /// Final words: append, they never change again.
    case commit([Word])
    /// Replaces every committed word of the session (only with the paragraph model, at finish).
    case replace([Word])
    /// Words that are not final yet; each partial replaces the previous one.
    /// `open` is the full-context re-decode of the open sentence, `tail` the newer streaming words.
    case partial(open: [Word], tail: [Word])
    /// With several languages allowed: the recogniser switched to this one.
    case language(String)
    /// The end-of-turn head at a pause (p > 0.5: the sentence ends).
    case endOfUtterance(at: Float, probability: Float)
    /// An event type this build does not know; ignored.
    case unknown(String)

    private enum CodingKeys: String, CodingKey { case type, words, open, tail, lang, at, p }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case "commit":
            self = .commit(try c.decode([Word].self, forKey: .words))
        case "replace":
            self = .replace(try c.decode([Word].self, forKey: .words))
        case "partial":
            self = .partial(
                open: try c.decodeIfPresent([Word].self, forKey: .open) ?? [],
                tail: try c.decodeIfPresent([Word].self, forKey: .tail) ?? [])
        case "language":
            self = .language(try c.decode(String.self, forKey: .lang))
        case "eou":
            self = .endOfUtterance(
                at: try c.decodeIfPresent(Float.self, forKey: .at) ?? 0,
                probability: try c.decodeIfPresent(Float.self, forKey: .p) ?? 0)
        default:
            self = .unknown(type)
        }
    }

    public static func decode(json data: Data) throws -> [ASREvent] {
        try JSONDecoder().decode([ASREvent].self, from: data)
    }

    /// Decodes the NUL-terminated JSON a tinyasr call returned. The string is only valid until the next
    /// call on the same object, so it is fully decoded here. Malformed input yields no events.
    static func decode(cString: UnsafePointer<CChar>?) -> [ASREvent] {
        guard let cString else { return [] }
        // The common case by far: nothing happened during this push.
        if cString[0] == 0x5B, cString[1] == 0x5D, cString[2] == 0 { return [] }
        let data = Data(
            bytesNoCopy: UnsafeMutableRawPointer(mutating: cString),
            count: strlen(cString),
            deallocator: .none)
        return (try? decode(json: data)) ?? []
    }
}
