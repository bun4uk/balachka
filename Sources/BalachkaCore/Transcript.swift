/// The text of one dictation, assembled from session events.
///
/// `committed` never changes once written; `open` and `tail` are the still-moving end of the text and are
/// replaced by every partial. The three strings concatenate directly: each already starts with the
/// separator it needs.
public struct Transcript: Equatable, Sendable {
    public private(set) var committed = ""
    public private(set) var open = ""
    public private(set) var tail = ""
    /// The language the recogniser is currently in (only reported when several are allowed).
    public private(set) var language: String?

    public init() {}

    public var text: String { committed + open + tail }
    public var isEmpty: Bool { committed.isEmpty && open.isEmpty && tail.isEmpty }

    public mutating func apply(_ events: [ASREvent]) {
        for event in events { apply(event) }
    }

    public mutating func apply(_ event: ASREvent) {
        switch event {
        case .commit(let words):
            committed += Self.render(words, after: committed)
            // The partial that described these words is stale now; the next one follows right away.
            open = ""
            tail = ""
        case .replace(let words):
            committed = Self.render(words, after: "")
            open = ""
            tail = ""
        case .partial(let openWords, let tailWords):
            open = Self.render(openWords, after: committed)
            tail = Self.render(tailWords, after: committed + open)
        case .language(let code):
            language = code
        case .endOfUtterance, .unknown:
            break
        }
    }

    /// Words as text that continues `preceding`: a space before every word except joined ones,
    /// the very first word of the text, and words that follow a line break.
    static func render(_ words: [Word], after preceding: String) -> String {
        var out = ""
        var last = preceding.last
        for word in words where !word.text.isEmpty {
            if !word.join, let last, !last.isNewline, last != " " {
                out.append(" ")
            }
            out.append(word.text)
            last = word.text.last
        }
        return out
    }
}

extension Array where Element == ASREvent {
    /// The events of `finish()`, with tinyasr's "cut off mid-thought" ellipsis turned back into a full stop.
    ///
    /// When the audio ends, tinyasr asks its end-of-turn head whether the speaker had finished; if it thinks
    /// not, the last word gets "..." instead of ".". With push-to-talk the speaker decides when the take
    /// ends, and audio that stops right after the last word regularly looks "cut off" to the head, so nearly
    /// every short dictation would end in "...". A "?" or "!" the model wrote is never touched.
    public func closingCutOffSentence() -> [ASREvent] {
        let cutOff = contains { event in
            if case .endOfUtterance(_, let probability) = event { return probability <= 0.5 }
            return false
        }
        guard cutOff else { return self }
        var events = self
        for index in events.indices.reversed() {
            guard case .commit(var words) = events[index], let last = words.indices.last else { continue }
            if words[last].text.hasSuffix("...") {
                words[last].text = String(words[last].text.dropLast(3)) + "."
                events[index] = .commit(words)
            }
            break
        }
        return events
    }
}
