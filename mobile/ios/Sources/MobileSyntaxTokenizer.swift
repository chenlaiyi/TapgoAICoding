import Foundation

/// Pure-Foundation lightweight tokenizer for fenced code blocks across common programming languages.
enum MobileSyntaxTokenizer {
    enum TokenKind: Equatable {
        case keyword
        case string
        case comment
        case number
        case type
        case plain
    }

    struct Token: Equatable {
        let kind: TokenKind
        let text: String
    }

    private static let keywords: Set<String> = [
        "func", "let", "var", "struct", "class", "enum", "protocol", "extension", "import", "return",
        "if", "else", "guard", "switch", "case", "default", "for", "while", "in", "break", "continue",
        "try", "catch", "throw", "throws", "async", "await", "private", "public", "internal", "static",
        "final", "override", "init", "self", "Self", "nil", "true", "false", "some", "any", "where",
        "const", "function", "export", "from", "type", "interface", "extends", "implements", "new",
        "null", "undefined", "void", "typeof", "keyof", "readonly", "def", "elif", "pass", "yield",
        "with", "as", "lambda", "None", "True", "False", "and", "or", "not", "is", "raise", "except",
        "finally", "package", "go", "defer", "chan", "select", "range", "fn", "mut", "pub", "impl",
        "trait", "match", "use", "mod", "crate", "ref", "move", "SELECT", "FROM", "WHERE", "INSERT",
        "UPDATE", "DELETE", "JOIN", "CREATE", "TABLE", "ALTER", "DROP", "AND", "OR", "NOT", "ORDER",
        "GROUP", "BY", "LIMIT", "VALUES", "SET", "INTO", "then", "fi", "do", "done", "esac", "echo"
    ]

    /// Splits code into contiguous semantic tokens preserving the exact original text.
    /// - Parameters:
    ///   - source: code text to tokenize.
    ///   - language: fenced code-block language tag (case-insensitive).
    /// - Returns: ordered tokens whose concatenated `.text` equals `source`.
    static func tokenize(_ source: String, language: String) -> [Token] {
        guard !source.isEmpty else { return [] }
        let lang = language.lowercased()
        let hashComment = ["py", "python", "sh", "bash", "zsh", "shell", "yaml", "yml", "rb", "ruby", "toml", "r"]
            .contains(lang)
        let dashComment = lang == "sql"
        let chars = Array(source)
        let count = chars.count
        var index = 0
        var tokens: [Token] = []
        var plainBuffer = ""

        func flushPlain() {
            guard !plainBuffer.isEmpty else { return }
            tokens.append(Token(kind: .plain, text: plainBuffer))
            plainBuffer.removeAll(keepingCapacity: true)
        }

        while index < count {
            let ch = chars[index]

            // Line comments: //, # (for script languages), or -- (SQL)
            if (ch == "/" && index + 1 < count && chars[index + 1] == "/")
                || (hashComment && ch == "#")
                || (dashComment && ch == "-" && index + 1 < count && chars[index + 1] == "-") {
                flushPlain()
                let start = index
                while index < count && chars[index] != "\n" { index += 1 }
                tokens.append(Token(kind: .comment, text: String(chars[start..<index])))
                continue
            }

            // Block comments: /* ... */
            if ch == "/" && index + 1 < count && chars[index + 1] == "*" {
                flushPlain()
                let start = index
                index += 2
                while index + 1 < count && !(chars[index] == "*" && chars[index + 1] == "/") {
                    index += 1
                }
                index = min(count, index + 2)
                tokens.append(Token(kind: .comment, text: String(chars[start..<index])))
                continue
            }

            // String literals: "...", '...', `...`
            if ch == "\"" || ch == "'" || ch == "`" {
                flushPlain()
                let quote = ch
                let start = index
                index += 1
                while index < count {
                    if chars[index] == "\\" && index + 1 < count {
                        index += 2
                        continue
                    }
                    let current = chars[index]
                    index += 1
                    if current == quote || (current == "\n" && quote != "`") { break }
                }
                tokens.append(Token(kind: .string, text: String(chars[start..<index])))
                continue
            }

            // Numbers
            if ch.isASCII && ch.isNumber && (index == 0 || !(chars[index - 1].isLetter || chars[index - 1] == "_")) {
                flushPlain()
                let start = index
                index += 1
                while index < count {
                    let next = chars[index]
                    if next.isHexDigit || next == "." || next == "_" || next == "x" || next == "X" {
                        index += 1
                    } else {
                        break
                    }
                }
                tokens.append(Token(kind: .number, text: String(chars[start..<index])))
                continue
            }

            // Identifiers, keywords, and capitalized type names
            if ch.isASCII && (ch.isLetter || ch == "_" || ch == "@" || ch == "$") {
                let start = index
                index += 1
                while index < count && chars[index].isASCII && (chars[index].isLetter || chars[index].isNumber || chars[index] == "_") {
                    index += 1
                }
                let word = String(chars[start..<index])
                if word.hasPrefix("@") || keywords.contains(word) {
                    flushPlain()
                    tokens.append(Token(kind: .keyword, text: word))
                } else if let first = word.first, first.isUppercase, word.count > 1,
                          word.dropFirst().contains(where: { $0.isLowercase }) {
                    flushPlain()
                    tokens.append(Token(kind: .type, text: word))
                } else {
                    plainBuffer.append(word)
                }
                continue
            }

            plainBuffer.append(ch)
            index += 1
        }
        flushPlain()
        return tokens
    }
}
