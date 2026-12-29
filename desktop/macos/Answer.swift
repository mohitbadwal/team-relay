import SwiftUI

// Agents answer in Markdown. This keeps the words and adds the common looks, as
// one text, so a selection can run through all of it. A teammate's agent wrote
// it, so a link shows where it leads and cannot be clicked.
func formatted(_ markdown: String) -> AttributedString {
    var result = AttributedString(), code = false
    for (index, line) in markdown.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n").enumerated() {
        let text = line.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("```") { code.toggle(); continue }
        if index > 0 && !result.characters.isEmpty { result += AttributedString("\n") }
        if code { var plain = AttributedString(line); plain.font = .callout.monospaced(); result += plain; continue }
        let indent = String(line.prefix { $0 == " " || $0 == "\t" })
        let hashes = text.prefix { $0 == "#" }.count
        if (1...6).contains(hashes), text.dropFirst(hashes).hasPrefix(" ") {
            var heading = inline(String(text.dropFirst(hashes + 1))); heading.font = hashes < 3 ? .title3.weight(.semibold) : .headline
            result += heading
        } else if let mark = ["- ", "* ", "+ "].first(where: text.hasPrefix) {
            result += AttributedString(indent + "•  ") + inline(String(text.dropFirst(mark.count)))
        } else { result += AttributedString(indent) + inline(text) }
    }
    return result
}

private func inline(_ text: String) -> AttributedString {
    guard var result = try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .returnPartiallyParsedIfPossible)) else { return AttributedString(text) }
    for run in result.runs.reversed() {
        if run.inlinePresentationIntent?.contains(.code) == true { result[run.range].font = .callout.monospaced() }
        guard let link = run.link ?? run.imageURL else { continue }
        result[run.range].link = nil; result[run.range].imageURL = nil
        if String(result[run.range].characters) != link.absoluteString { result.insert(AttributedString(" (\(link.absoluteString))"), at: run.range.upperBound) }
    }
    return result
}
