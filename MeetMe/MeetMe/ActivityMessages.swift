// Activity text is metadata-only unless the user opts in for this session.
// These messages never go to OSLog, stdout, files, or the network.
nonisolated enum ActivityMessages {
    static func transcript(_ text: String, chunk: Int, includeText: Bool = false) -> String {
        includeText ? "Chunk #\(chunk): \"\(text)\"" : "Chunk #\(chunk): transcript ready (text hidden)."
    }

    static func match(_ match: NameMatch, includeText: Bool = false) -> String {
        let score = Int(match.confidence.rounded())
        if includeText {
            return "Possible match: '\(match.matchedText)' (similarity \(score)) in: '\(match.snippet)'"
        }
        return "Possible name match (similarity \(score); text hidden)."
    }
}
