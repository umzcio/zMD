import AppKit

/// Simple syntax highlighter for code blocks
class SyntaxHighlighter {
    static let shared = SyntaxHighlighter()

    private init() {}

    // MARK: - Colors (matching common dark/light themes)

    private var keywordColor: NSColor { NSColor.systemPurple }
    private var stringColor: NSColor { NSColor.systemGreen }
    private var commentColor: NSColor { NSColor.systemGray }
    private var numberColor: NSColor { NSColor.systemOrange }
    private var typeColor: NSColor { NSColor.systemTeal }
    private var functionColor: NSColor { NSColor.systemBlue }

    // MARK: - Language Keywords

    private let swiftKeywords = Set([
        "func", "var", "let", "if", "else", "for", "while", "return", "import",
        "class", "struct", "enum", "protocol", "extension", "guard", "switch",
        "case", "default", "break", "continue", "throw", "throws", "try", "catch",
        "async", "await", "actor", "private", "public", "internal", "fileprivate",
        "static", "override", "final", "lazy", "weak", "unowned", "nil", "true",
        "false", "self", "Self", "super", "init", "deinit", "where", "in", "is",
        "as", "typealias", "associatedtype", "some", "any", "@State", "@Binding",
        "@Published", "@ObservedObject", "@StateObject", "@EnvironmentObject"
    ])

    private let pythonKeywords = Set([
        "def", "class", "if", "elif", "else", "for", "while", "return", "import",
        "from", "as", "try", "except", "finally", "raise", "with", "lambda",
        "pass", "break", "continue", "and", "or", "not", "in", "is", "None",
        "True", "False", "self", "global", "nonlocal", "yield", "async", "await"
    ])

    private let jsKeywords = Set([
        "function", "var", "let", "const", "if", "else", "for", "while", "return",
        "import", "export", "from", "class", "extends", "new", "this", "super",
        "try", "catch", "finally", "throw", "async", "await", "yield", "switch",
        "case", "default", "break", "continue", "typeof", "instanceof", "in",
        "of", "true", "false", "null", "undefined", "void", "delete"
    ])

    private let cKeywords = Set([
        "int", "char", "float", "double", "void", "long", "short", "unsigned",
        "signed", "if", "else", "for", "while", "do", "switch", "case", "default",
        "break", "continue", "return", "goto", "struct", "union", "enum", "typedef",
        "const", "static", "extern", "register", "volatile", "sizeof", "NULL",
        "true", "false", "inline", "restrict", "auto"
    ])

    private let javaKeywords = Set([
        "public", "private", "protected", "class", "interface", "extends", "implements",
        "abstract", "final", "static", "void", "int", "long", "double", "float",
        "boolean", "char", "byte", "short", "String", "new", "return", "if", "else",
        "for", "while", "do", "switch", "case", "default", "break", "continue",
        "try", "catch", "finally", "throw", "throws", "import", "package", "this",
        "super", "null", "true", "false", "instanceof", "synchronized", "volatile",
        "transient", "native", "enum", "assert", "var", "record", "sealed", "permits"
    ])

    private let bashKeywords = Set([
        "if", "then", "else", "elif", "fi", "for", "while", "do", "done", "case",
        "esac", "function", "return", "exit", "echo", "read", "local", "export",
        "source", "alias", "unalias", "set", "unset", "shift", "true", "false",
        "cd", "pwd", "ls", "cp", "mv", "rm", "mkdir", "rmdir", "cat", "grep",
        "sed", "awk", "find", "xargs", "sort", "uniq", "wc", "head", "tail"
    ])

    // Special action/status keywords for tree output
    private let actionKeywords = Set([
        "MAJOR", "REWRITE", "Update", "Review", "Add", "Remove", "Fix",
        "Verify", "Test", "Check", "SECURITY", "FIX", "TODO", "NOTE",
        "WARNING", "ERROR", "CRITICAL", "interface", "class", "enum",
        "struct", "protocol", "LOC", "files", "dependencies", "changes"
    ])

    private let sqlKeywords = Set([
        "SELECT", "FROM", "WHERE", "AND", "OR", "NOT", "IN", "LIKE", "BETWEEN",
        "IS", "NULL", "ORDER", "BY", "ASC", "DESC", "GROUP", "HAVING", "JOIN",
        "LEFT", "RIGHT", "INNER", "OUTER", "ON", "AS", "INSERT", "INTO", "VALUES",
        "UPDATE", "SET", "DELETE", "CREATE", "TABLE", "INDEX", "VIEW", "DROP",
        "ALTER", "ADD", "COLUMN", "PRIMARY", "KEY", "FOREIGN", "REFERENCES",
        "CONSTRAINT", "UNIQUE", "DEFAULT", "CHECK", "UNION", "ALL", "DISTINCT",
        "TOP", "LIMIT", "OFFSET", "CASE", "WHEN", "THEN", "ELSE", "END", "COUNT",
        "SUM", "AVG", "MIN", "MAX", "COALESCE", "NULLIF", "CAST", "CONVERT"
    ])

    // MARK: - Appearance Detection

    private var isDarkMode: Bool {
        NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    // MARK: - Public API

    /// Lines longer than this (UTF-16 units) render unhighlighted. The preview highlights one
    /// line at a time on the main thread, and several patterns rescan from many start
    /// positions, so an unbounded line cost time quadratic in its length: a single 100 KB
    /// line froze the app (security finding, 2026-12). Real code lines are far shorter.
    static let maxHighlightedLineLength = 2_000

    func highlight(code: String, language: String?, fontSize: CGFloat = 13) -> NSAttributedString {
        let font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        let result = NSMutableAttributedString(string: code, attributes: [
            .font: font,
            .foregroundColor: NSColor.textColor
        ])
        guard (code as NSString).length <= Self.maxHighlightedLineLength else { return result }

        // Handle nil/empty language - check for tree structure
        let lang = language?.lowercased() ?? ""
        if lang.isEmpty {
            if looksLikeTree(code) {
                highlightTree(result)
            }
            return result
        }

        // Apply highlighting based on language
        switch lang {
        case "swift":
            highlightGeneric(result, keywords: swiftKeywords)
        case "python", "py":
            highlightPython(result)
        case "javascript", "js", "typescript", "ts":
            highlightGeneric(result, keywords: jsKeywords)
        case "c", "cpp", "c++", "objc", "objective-c":
            highlightGeneric(result, keywords: cKeywords)
        case "java", "kotlin":
            highlightGeneric(result, keywords: javaKeywords)
        case "bash", "sh", "shell", "zsh":
            // Check if it looks like a tree/directory structure
            if looksLikeTree(code) {
                highlightTree(result)
            } else {
                highlightBash(result)
            }
        case "tree", "directory", "output":
            highlightTree(result)
        case "sql":
            highlightSQL(result)
        case "json":
            highlightJSON(result)
        case "html", "xml":
            highlightHTML(result)
        default:
            // Check if it looks like a tree structure
            if looksLikeTree(code) {
                highlightTree(result)
            } else {
                // Generic highlighting for unknown languages
                highlightGeneric(result, keywords: swiftKeywords.union(jsKeywords).union(pythonKeywords))
            }
        }

        return result
    }

    // MARK: - Language-specific Highlighters

    private func highlightGeneric(_ result: NSMutableAttributedString, keywords: Set<String>) {
        // Highlight strings (double and single quoted)
        highlightPattern(#""[^"\\]*(?:\\.[^"\\]*)*""#, in: result, color: stringColor)
        highlightPattern(#"'[^'\\]*(?:\\.[^'\\]*)*'"#, in: result, color: stringColor)

        // Highlight comments
        highlightPattern(#"//[^\n]*"#, in: result, color: commentColor)
        highlightPattern(#"/\*[\s\S]*?\*/"#, in: result, color: commentColor)

        // Highlight numbers
        highlightPattern(Self.numberPattern, in: result, color: numberColor)

        // Highlight keywords
        for keyword in keywords {
            highlightWord(keyword, in: result, color: keywordColor)
        }
    }

    private func highlightPython(_ result: NSMutableAttributedString) {
        // Strings (including triple-quoted)
        highlightPattern(#"\"\"\"[\s\S]*?\"\"\""#, in: result, color: stringColor)
        highlightPattern(#"'''[\s\S]*?'''"#, in: result, color: stringColor)
        highlightPattern(#""[^"\\]*(?:\\.[^"\\]*)*""#, in: result, color: stringColor)
        highlightPattern(#"'[^'\\]*(?:\\.[^'\\]*)*'"#, in: result, color: stringColor)

        // Comments
        highlightPattern(#"#[^\n]*"#, in: result, color: commentColor)

        // Numbers
        highlightPattern(Self.numberPattern, in: result, color: numberColor)

        // Keywords
        for keyword in pythonKeywords {
            highlightWord(keyword, in: result, color: keywordColor)
        }
    }

    private func highlightBash(_ result: NSMutableAttributedString) {
        // Strings
        highlightPattern(#""[^"\\]*(?:\\.[^"\\]*)*""#, in: result, color: stringColor)
        highlightPattern(#"'[^']*'"#, in: result, color: stringColor)

        // Comments
        highlightPattern(#"#[^\n]*"#, in: result, color: commentColor)

        // Variables
        highlightPattern(#"\$\w+"#, in: result, color: typeColor)
        // The body cannot run past another `$` or a newline and is bounded, so a line of
        // `${` openers with no `}` costs linear time instead of a rescan from each opener.
        highlightPattern(#"\$\{[^}$\n]{1,256}\}"#, in: result, color: typeColor)

        // Keywords
        for keyword in bashKeywords {
            highlightWord(keyword, in: result, color: keywordColor)
        }
    }

    private func highlightSQL(_ result: NSMutableAttributedString) {
        // Strings
        highlightPattern(#"'[^']*'"#, in: result, color: stringColor)

        // Comments
        highlightPattern(#"--[^\n]*"#, in: result, color: commentColor)
        highlightPattern(#"/\*[\s\S]*?\*/"#, in: result, color: commentColor)

        // Numbers
        highlightPattern(Self.numberPattern, in: result, color: numberColor)

        // Keywords (case-insensitive for SQL). One cached alternation regex — the old
        // per-keyword loop bypassed regexCache and compiled ~60 fresh NSRegularExpressions on
        // EVERY call, and the preview highlights code blocks per line, so a 100-line SQL block
        // compiled ~6000 regexes per rebuild.
        if let regex = Self.sqlKeywordRegex {
            let text = result.string as NSString
            let matches = regex.matches(in: result.string, range: NSRange(location: 0, length: text.length))
            for match in matches {
                result.addAttribute(.foregroundColor, value: keywordColor, range: match.range)
            }
        }
    }

    /// Compiled once: `\b(SELECT|FROM|...)\b`, case-insensitive. Built from `sqlKeywords`.
    private static let sqlKeywordRegex: NSRegularExpression? = {
        let alternation = SyntaxHighlighter.shared.sqlKeywords.joined(separator: "|")
        return try? NSRegularExpression(pattern: "\\b(?:\(alternation))\\b", options: .caseInsensitive)
    }()

    private func highlightJSON(_ result: NSMutableAttributedString) {
        // Keys (strings before colons)
        highlightPattern(#""[^"]+"\s*:"#, in: result, color: typeColor)

        // String values
        highlightPattern(#":\s*"[^"]*""#, in: result, color: stringColor)

        // Numbers
        highlightPattern(#":\s*-?\d+(?:\.\d+)?"#, in: result, color: numberColor)

        // Booleans and null
        highlightPattern(#"\b(true|false|null)\b"#, in: result, color: keywordColor)
    }

    private func highlightHTML(_ result: NSMutableAttributedString) {
        // Tags
        highlightPattern(#"</?[\w-]+"#, in: result, color: typeColor)
        highlightPattern(#"/?\s*>"#, in: result, color: typeColor)

        // Attributes
        highlightPattern(#"\s[\w-]+="#, in: result, color: functionColor)

        // Attribute values
        highlightPattern(#""[^"]*""#, in: result, color: stringColor)

        // Comments
        highlightPattern(#"<!--[\s\S]*?-->"#, in: result, color: commentColor)
    }

    /// Check if code looks like a tree/directory structure
    private func looksLikeTree(_ code: String) -> Bool {
        let treeChars = ["├", "└", "│", "─", "├──", "└──"]
        let lines = code.components(separatedBy: .newlines)
        var treeLineCount = 0

        for line in lines {
            for char in treeChars {
                if line.contains(char) {
                    treeLineCount += 1
                    break
                }
            }
        }

        // If more than 30% of lines contain tree characters, treat as tree
        return lines.count > 0 && Double(treeLineCount) / Double(lines.count) > 0.3
    }

    /// Highlight tree/directory structure output (like from `tree` command or code structure diagrams)
    private func highlightTree(_ result: NSMutableAttributedString) {
        let dark = isDarkMode

        // Define appearance-aware colors for tree output
        let fileColor = dark
            ? NSColor(red: 0.4, green: 0.9, blue: 0.4, alpha: 1.0)   // Bright green for dark mode
            : NSColor(red: 0.15, green: 0.55, blue: 0.15, alpha: 1.0) // Dark green for light mode
        let labelColor = dark
            ? NSColor(red: 0.9, green: 0.9, blue: 0.4, alpha: 1.0)    // Yellow for dark mode
            : NSColor(red: 0.6, green: 0.5, blue: 0.0, alpha: 1.0)    // Dark yellow/brown for light mode
        let treeCharColor = dark
            ? NSColor(white: 0.5, alpha: 1.0)                          // Medium gray for dark mode
            : NSColor(white: 0.45, alpha: 1.0)                         // Slightly darker gray for light mode
        let actionColor = dark
            ? NSColor(red: 0.4, green: 0.9, blue: 0.9, alpha: 1.0)    // Cyan for dark mode
            : NSColor(red: 0.0, green: 0.5, blue: 0.5, alpha: 1.0)    // Dark cyan for light mode
        let arrowColor = dark
            ? NSColor(red: 0.9, green: 0.5, blue: 0.7, alpha: 1.0)    // Pink for dark mode
            : NSColor(red: 0.7, green: 0.2, blue: 0.4, alpha: 1.0)    // Dark pink for light mode

        // 1. Highlight tree drawing characters (using alternation for Unicode safety)
        highlightPattern("├──|└──|│|─|├|└", in: result, color: treeCharColor)

        // 2. Highlight filenames with common extensions
        let filePattern = #"\b\w+\.(java|xml|swift|py|js|ts|json|yaml|yml|md|txt|html|css|sh|c|cpp|h|go|rs|properties|gradle)\b:?"#
        highlightPattern(filePattern, in: result, color: fileColor)

        // 3. Highlight labels ending with colon (like "pom.xml:" or "Source files:")
        highlightPattern(#"\b[\w\s]{1,120}:"#, in: result, color: labelColor)

        // 5. Highlight numbers
        highlightPattern(#"\b\d+\b"#, in: result, color: numberColor)

        // 6. Highlight action/status keywords
        for keyword in actionKeywords {
            highlightWord(keyword, in: result, color: actionColor)
        }

        // 7. Highlight arrows
        highlightPattern("→|->|=>|←|<-", in: result, color: arrowColor)

        // 8. Highlight version numbers (like 1.0.6, 2.3.x, 5.x)
        highlightPattern(#"(?<![\d.])\d+\.\d+(?:\.(?:\d+|x))*"#, in: result, color: stringColor)

        // 9. Highlight Java/code keywords that appear in tree
        let codeKeywords = ["API", "SDK", "LDAP", "HTTP", "SSL", "JWT", "OIDC", "Java", "Spring"]
        for keyword in codeKeywords {
            highlightWord(keyword, in: result, color: typeColor)
        }
    }

    // MARK: - Helpers

    /// `1`, `42`, `3.14`. The old `\b\d+\.?\d*\b` let `\d+` and `\d*` split a digit run
    /// every possible way before failing, which is quadratic on a long run ending in a letter.
    static let numberPattern = #"\b\d+(?:\.\d+)?\b"#

    private static var regexCache: [String: NSRegularExpression] = [:]

    private func highlightPattern(_ pattern: String, in result: NSMutableAttributedString, color: NSColor) {
        let regex: NSRegularExpression
        if let cached = Self.regexCache[pattern] {
            regex = cached
        } else if let compiled = try? NSRegularExpression(pattern: pattern) {
            Self.regexCache[pattern] = compiled
            regex = compiled
        } else {
            return
        }
        let text = result.string as NSString
        let matches = regex.matches(in: result.string, range: NSRange(location: 0, length: text.length))

        for match in matches {
            result.addAttribute(.foregroundColor, value: color, range: match.range)
        }
    }

    private func highlightWord(_ word: String, in result: NSMutableAttributedString, color: NSColor) {
        let pattern = "\\b\(NSRegularExpression.escapedPattern(for: word))\\b"
        highlightPattern(pattern, in: result, color: color)
    }
}
