import Foundation

/// Markdown en ligne pour un texte non fiable (réponse du modèle, résumé) : la mise en forme reste,
/// mais aucun lien ne peut être touché, quelle que soit la syntaxe qui l'a produit.
public func inlineMarkdown(_ text: String) -> AttributedString {
    var result = (try? AttributedString(markdown: text)) ?? AttributedString(text)
    let whole = result.startIndex..<result.endIndex
    result[whole].link = nil
    result[whole].imageURL = nil
    return result
}

/// Comme `inlineMarkdown`, en gardant les retours à la ligne.
public func inlineMarkdownLines(_ text: String) -> AttributedString {
    text.split(separator: "\n", omittingEmptySubsequences: false).enumerated().reduce(into: AttributedString()) { result, line in
        if line.offset > 0 { result.append(AttributedString("\n")) }
        result.append(inlineMarkdown(String(line.element)))
    }
}

/// Un bloc d'une réponse : le texte s'affiche bloc par bloc (`Text` seul écraserait les paragraphes).
public enum TextBlock: Equatable {
    case heading(String)
    case paragraph(String)
    /// `marker` : « • » ou le numéro (« 2. »).
    case item(marker: String, text: String)
}

/// Découpe en titres, paragraphes et listes. Le texte de chaque bloc reste à passer par `inlineMarkdown`.
public func textBlocks(_ text: String) -> [TextBlock] {
    var blocks: [TextBlock] = []
    var open = false  // le dernier bloc peut encore recevoir la ligne suivante
    for raw in text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false) {
        let line = raw.trimmingCharacters(in: .whitespaces)
        if line.isEmpty {
            open = false
        } else if let mark = line.range(of: #"^#{1,6}\s+"#, options: .regularExpression) {
            blocks.append(.heading(String(line[mark.upperBound...])))
            open = false
        } else if line.hasPrefix("**"), line.hasSuffix("**") || line.hasSuffix("**:") || line.hasSuffix("** :"),
                  line.count <= 80, line.components(separatedBy: "**").count == 3 {
            blocks.append(.heading(line.replacingOccurrences(of: "**", with: "")))
            open = false
        } else if let mark = line.range(of: #"^([-*•]|\d{1,2}[.)])\s+"#, options: .regularExpression) {
            let symbol = line[mark].trimmingCharacters(in: .whitespaces)
            blocks.append(.item(marker: symbol.first?.isNumber == true ? symbol : "•", text: String(line[mark.upperBound...])))
            open = true
        } else if open, case .item(let marker, let before)? = blocks.last, raw.first?.isWhitespace == true {
            blocks[blocks.count - 1] = .item(marker: marker, text: before + " " + line)
        } else if open, case .paragraph(let before)? = blocks.last {
            blocks[blocks.count - 1] = .paragraph(before + "\n" + line)
        } else {
            blocks.append(.paragraph(line))
            open = true
        }
    }
    return blocks
}
