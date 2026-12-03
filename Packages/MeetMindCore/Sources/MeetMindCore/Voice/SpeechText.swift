import Foundation
import NaturalLanguage

/// Turns model output (Markdown) into speakable text and splits it into synthesis chunks.
public enum SpeechText {
    /// Removes Markdown syntax, code blocks and URLs so they are not read aloud.
    public static func prepare(_ markdown: String) -> String {
        var text = markdown
        let replacements: [(String, String)] = [
            (#"(?s)```.*?```"#, " "),                       // code blocks
            (#"\[([^\]]+)\]\([^)]+\)"#, "$1"),               // [label](url) -> label
            (#"https?://\S+"#, "link"),                      // bare URLs
            (#"`([^`]*)`"#, "$1"),                           // inline code
            (#"(?m)^\s{0,3}#{1,6}\s*"#, ""),                 // headings
            (#"(?m)^\s*(?:[-*+•]|\d+[.)])\s+"#, ""),          // list markers
            (#"(?m)^\s*>\s?"#, ""),                          // block quotes
            (#"(\*\*|__|\*|_|~~)(?=\S)(.+?)(?<=\S)\1"#, "$2"), // emphasis
            (#"(?m)^\s*\|?\s*:?-{3,}.*$"#, ""),              // table separators
            (#"\|"#, ", "),                                  // table cells
            (#"\s?\[[SKDC](?:\d+|#)(?:\s*,\s*[SKDC]?(?:\d+|#))*\]"#, ""),                     // citation labels [S1] [K2]
            (#"\s?\[\d{1,2}:\d{2}(?::\d{2})?\]"#, ""),          // transcript timestamps [12:43]
            (#"(?s)\{[^{}]*\"[\w ]+\"\s*:[^{}]*\}"#, " "),        // JSON objects
            (#"(?<![\w/])~?/(?:[\w.\-]+/)+[\w.\-]*"#, ""),      // file paths (/Users/…, ~/…), not dates
            (#"(?i)\be\.g\.,?"#, "for example,"),
            (#"(?i)\bi\.e\.,?"#, "that is,"),
            (#"(?i)\betc\.(?=\s|$)"#, "and so on."),
            (#"(?i)\bvs\.?(?=\s)"#, "versus"),
            (#"\s&\s"#, " and "),
        ]
        for (pattern, template) in replacements {
            text = text.replacingOccurrences(of: pattern, with: template, options: .regularExpression)
        }
        // Lines without terminal punctuation become sentences.
        let lines = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .map { line -> String in
                guard let last = line.last, !".!?:;…".contains(last) else { return line }
                return line + "."
            }
        return lines.joined(separator: " ")
            .replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    /// Sentence-aware chunks. The first chunk is a single sentence so speech starts quickly;
    /// later chunks group sentences up to `maxBytes`. No chunk exceeds `maxBytes` UTF-8 bytes.
    public static func chunks(_ text: String, maxBytes: Int = 1_200) -> [String] {
        let sentences = sentences(in: text).flatMap { split($0, maxBytes: maxBytes) }
        guard let first = sentences.first else { return [] }
        var result = [first]
        var current = ""
        for sentence in sentences.dropFirst() {
            let candidate = current.isEmpty ? sentence : current + " " + sentence
            if candidate.utf8.count > maxBytes {
                result.append(current)
                current = sentence
            } else {
                current = candidate
            }
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    static func sentences(in text: String) -> [String] {
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text
        var output: [String] = []
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let s = text[range].trimmingCharacters(in: .whitespacesAndNewlines)
            if !s.isEmpty { output.append(s) }
            return true
        }
        return output
    }

    /// Splits an over-long sentence at clause boundaries, then at word boundaries.
    static func split(_ sentence: String, maxBytes: Int) -> [String] {
        guard sentence.utf8.count > maxBytes else { return [sentence] }
        var pieces: [String] = []
        var current = ""
        for word in sentence.split(separator: " ", omittingEmptySubsequences: true).map(String.init) {
            let candidate = current.isEmpty ? word : current + " " + word
            if candidate.utf8.count > maxBytes, !current.isEmpty {
                pieces.append(current)
                current = word
            } else {
                current = candidate
            }
            if current.utf8.count > maxBytes { // a single giant "word"
                var chunk = ""
                for ch in current {
                    if (chunk + String(ch)).utf8.count > maxBytes { pieces.append(chunk); chunk = "" }
                    chunk.append(ch)
                }
                current = chunk
            }
        }
        if !current.isEmpty { pieces.append(current) }
        return pieces
    }
}
