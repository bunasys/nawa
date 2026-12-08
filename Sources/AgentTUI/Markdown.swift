import Foundation

/// The little markdown models write, turned into styled rows for the
/// terminal: headings bold, `**bold**` and `__bold__` bold, `` `code` ``
/// cyanish, fenced code dimmed and indented, list markers and quotes
/// marked. No syntax highlighting, no links (the URL stays as text), no
/// wrapping of tables.
///
/// Three pieces, so the work stays testable and cheap:
/// - `Markdown.parse` finds the blocks and the inline emphasis in one
///   linear pass over sanitized text;
/// - `Markdown.present` decides what a marker looks like (bold, dim,
///   indent), with no terminal knowledge;
/// - `Markdown.lines` lays the spans out for a width.
///
/// Text arrives sanitized (`Layout.sanitize`) — nothing here strips
/// control characters, so the renderer still emits the only escapes.
public enum Markdown {
    // MARK: Blocks

    /// A run of rows that share a presentation.
    public enum Block: Sendable, Hashable {
        /// Body text. Each source line is a row of its own: models write a
        /// single newline where they mean a line break, and markdown's
        /// "soft break becomes a space" would join lines a reader expects
        /// to see apart.
        case paragraph([[StyledSpan]])
        /// `level` 1–6, the text without `#`.
        case heading(level: Int, spans: [StyledSpan])
        /// A row that starts with `-`, `*` or `…`. `depth` counts the
        /// indentation, so nesting stays visible.
        case bullet(depth: Int, spans: [StyledSpan])
        /// A row that starts with `1.`, `2)` …; the number is kept.
        case numbered(marker: String, depth: Int, spans: [StyledSpan])
        /// `— ` replaces the `>` markers.
        case quote(spans: [StyledSpan])
        /// Inside a fence; `language` is the fence's info string.
        case code(language: String?, lines: [String])
        /// `---`, `***`, `___` on a row of their own.
        case rule
    }

    // MARK: Parsing

    /// `sanitized` text split into blocks. Blank lines separate paragraphs;
    /// everything inside a fence is code, blank lines included. Inside a
    /// paragraph each source line is kept as its own row.
    public static func parse(_ sanitized: String) -> [Block] {
        var blocks: [Block] = []
        var paragraph: [[StyledSpan]] = []
        var lines = sanitized.split(separator: "\n", omittingEmptySubsequences: false)

        func flushParagraph() {
            guard !paragraph.isEmpty else { return }
            blocks.append(.paragraph(paragraph))
            paragraph = []
        }

        while !lines.isEmpty {
            let line = lines.removeFirst()
            let text = String(line)

            if let fence = Fence(text) {
                flushParagraph()
                var body: [String] = []
                // An unclosed fence (a reply cut off mid-code) still renders
                // as code; the model will finish it in the next turn.
                while !lines.isEmpty {
                    let next = lines.removeFirst()
                    if Fence.closes(next, fence) { break }
                    body.append(String(next))
                }
                blocks.append(.code(language: fence.language, lines: body))
                continue
            }

            if text.allSatisfy({ $0.isWhitespace }) {
                flushParagraph()
                continue
            }

            if isRule(text) {
                flushParagraph()
                blocks.append(.rule)
                continue
            }

            let (indent, content) = leadingIndent(text)
            if let heading = heading(content) {
                flushParagraph()
                blocks.append(.heading(level: heading.level, spans: inline(heading.text)))
                continue
            }

            if let item = bullet(content, indent: indent) {
                flushParagraph()
                blocks.append(.bullet(depth: item.depth, spans: inline(item.text)))
                continue
            }

            if let item = numbered(content, indent: indent) {
                flushParagraph()
                blocks.append(.numbered(marker: item.marker, depth: item.depth, spans: inline(item.text)))
                continue
            }

            if content.hasPrefix(">") {
                flushParagraph()
                blocks.append(.quote(spans: inline(quoteText(content))))
                continue
            }

            paragraph.append(inline(content))
        }
        flushParagraph()
        return blocks
    }

    /// `> text` and `>text` without their marker.
    static func quoteText(_ content: String) -> String {
        let body = content.dropFirst().drop(while: { $0 == " " })
        return String(body)
    }

    // MARK: Inline emphasis

    /// Spans for one row's text: `**a**` and `__a__` bold, `` `a` ``
    /// cyanish. An unclosed marker stays literal, so a reply cut off
    /// mid-`**` still reads.
    public static func inline(_ text: String) -> [StyledSpan] {
        guard !text.isEmpty else { return [] }
        var spans: [StyledSpan] = []
        let characters = Array(text)
        var index = 0
        var plain = ""

        func flushPlain() {
            if !plain.isEmpty { spans.append(StyledSpan(plain)); plain = "" }
        }

        while index < characters.count {
            let character = characters[index]

            if character == "`" {
                if let end = closing("`", from: index + 1, in: characters) {
                    flushPlain()
                    let body = String(characters[(index + 1)..<end])
                    spans.append(StyledSpan(body, .color(.cyan)))
                    index = end + 1
                    continue
                }
            }

            if character == "*" || character == "_" {
                let marker = String(character)
                if index + 1 < characters.count, characters[index + 1] == character,
                   let end = closing(marker + marker, from: index + 2, in: characters),
                   end > index + 2 {
                    flushPlain()
                    let body = String(characters[(index + 2)..<end])
                    spans += bold(body)
                    index = end + 2
                    continue
                }
            }

            plain.append(character)
            index += 1
        }
        flushPlain()
        return spans
    }

    /// Bold runs inside `text`, which may itself hold inline code.
    private static func bold(_ text: String) -> [StyledSpan] {
        inline(text).map { span in
            var span = span
            span.style.bold = true
            // Inside bold, code keeps its colour and gains weight.
            return span
        }
    }

    /// Where `marker` next appears at or after `start`, or nil.
    private static func closing(_ marker: String, from start: Int, in characters: [Character]) -> Int? {
        let markerCharacters = Array(marker)
        guard !markerCharacters.isEmpty, start <= characters.count - markerCharacters.count else { return nil }
        var index = start
        while index <= characters.count - markerCharacters.count {
            // A backslash escapes the marker, so `\*` stays literal.
            if markerCharacters[0] == "`" || index == 0 || characters[index - 1] != "\\" {
                if Array(characters[index..<(index + markerCharacters.count)]) == markerCharacters {
                    return index
                }
            }
            index += 1
        }
        return nil
    }

    // MARK: Line recognisers

    /// A ``` or ~~~ fence row.
    struct Fence {
        let marker: Character
        let length: Int
        let language: String?

        init?(_ text: String) {
            let trimmed = text.drop(while: { $0 == " " })
            guard let first = trimmed.first, first == "`" || first == "~" else { return nil }
            let run = trimmed.prefix(while: { $0 == first })
            guard run.count >= 3 else { return nil }
            marker = first
            length = run.count
            let info = trimmed.dropFirst(run.count).trimmingCharacters(in: .whitespaces)
            // A ``` with backticks in its info string is not a fence opener.
            if first == "`" && info.contains("`") { return nil }
            language = info.isEmpty ? nil : info
        }

        /// Whether `line` ends the fence: same character, at least as long,
        /// nothing else on the row.
        static func closes(_ line: Substring, _ fence: Fence) -> Bool {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard let first = trimmed.first, first == fence.marker else { return false }
            let run = trimmed.prefix(while: { $0 == first })
            return run.count >= fence.length && run.count == trimmed.count
        }
    }

    static func isRule(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 3 else { return false }
        guard let first = trimmed.first, first == "-" || first == "*" || first == "_" else { return false }
        return trimmed.allSatisfy { $0 == first }
    }

    /// Leading spaces and tabs (`sanitize` already turned tabs into spaces),
    /// returned with the rest of the row.
    static func leadingIndent(_ text: String) -> (Int, String) {
        let spaces = text.prefix(while: { $0 == " " }).count
        return (spaces, String(text.dropFirst(spaces)))
    }

    static func heading(_ text: String) -> (level: Int, text: String)? {
        let hashes = text.prefix(while: { $0 == "#" }).count
        guard (1...6).contains(hashes) else { return nil }
        let rest = text.dropFirst(hashes)
        // `#nawa` is not a heading; the marker needs a space or the end.
        guard rest.isEmpty || rest.first == " " else { return nil }
        return (hashes, String(rest).trimmingCharacters(in: .whitespaces))
    }

    static func bullet(_ text: String, indent: Int) -> (depth: Int, text: String)? {
        guard let first = text.first, first == "-" || first == "*" || first == "+" else { return nil }
        let rest = text.dropFirst()
        guard rest.isEmpty || rest.first == " " else { return nil }
        return (depth: indent / 2, String(rest).trimmingCharacters(in: .whitespaces))
    }

    static func numbered(_ text: String, indent: Int) -> (marker: String, depth: Int, text: String)? {
        let digits = text.prefix(while: { $0.isNumber })
        guard !digits.isEmpty, digits.count <= 9 else { return nil }
        let rest = text.dropFirst(digits.count)
        guard let punctuation = rest.first, punctuation == "." || punctuation == ")" else { return nil }
        let body = rest.dropFirst()
        guard body.isEmpty || body.first == " " else { return nil }
        return ("\(digits)\(punctuation)", indent / 2, String(body).trimmingCharacters(in: .whitespaces))
    }
}

// MARK: - Presentation

extension Markdown {
    /// What a block looks like: the marker it starts with, its base style,
    /// and its indent. No widths here — that is `lines(for:width:)`.
    struct Presentation {
        var marker: StyledSpan?
        var style: Style
        var indent: Int
        /// Code rows are drawn literally: no inline emphasis inside them.
        var literal = false
        /// A blank row is drawn around this block (fences, rules).
        var spaced = false
    }

    static func presentation(_ block: Block) -> Presentation {
        switch block {
        case .paragraph:
            return Presentation(style: .plain, indent: 0)
        case .heading(let level, _):
            // `#` stays a marker column so a heading lines up with body text.
            let marker = StyledSpan(level == 1 ? "# " : "## ", Style(bold: true, color: .cyan))
            return Presentation(marker: marker, style: .bold, indent: 0, spaced: level == 1)
        case .bullet(let depth, _):
            return Presentation(
                marker: StyledSpan("• ", Style(color: .cyan)),
                style: .plain,
                indent: 2 + min(depth, 3) * 2
            )
        case .numbered(let marker, let depth, _):
            return Presentation(
                marker: StyledSpan("\(marker) ", Style(dim: true, color: .cyan)),
                style: .plain,
                indent: 2 + min(depth, 3) * 2
            )
        case .quote:
            return Presentation(marker: StyledSpan("▏ ", .dim), style: .dim, indent: 0)
        case .code:
            return Presentation(style: .dim, indent: 2, literal: true, spaced: true)
        case .rule:
            return Presentation(style: .dim, indent: 0, literal: true, spaced: true)
        }
    }

    /// The spans a block contributes, before layout: the marker in front of
    /// the first row, everything else after it.
    static func spans(for block: Block) -> (presentation: Presentation, rows: [[StyledSpan]]) {
        let presentation = presentation(block)
        switch block {
        case .paragraph(let rows):
            return (presentation, rows)
        case .heading(_, let spans), .bullet(_, let spans), .quote(let spans):
            return (presentation, [spans])
        case .numbered(_, _, let spans):
            return (presentation, [spans])
        case .code(_, let lines):
            // Empty code lines still take a row, or the fence collapses.
            return (presentation, lines.map { [$0.isEmpty ? StyledSpan(" ") : StyledSpan($0, .dim)] })
        case .rule:
            return (presentation, [[StyledSpan("─")]])
        }
    }
}

// MARK: - Layout

extension Markdown {
    /// A fence may not use the whole row: a long line is cut, never wrapped,
    /// because wrapping code inside a fence reflows what the model meant as
    /// one line.
    static let codeRowColumns = 200

    /// The placeholder a rule row carries, so the literal path knows to draw
    /// it across the row instead of printing one `─`.
    static let rulePlaceholder = "─"

    static func isRuleRow(_ text: String) -> Bool { text == rulePlaceholder }

    /// `text` (already sanitized) as rows for a terminal `columns` wide.
    /// Rows never reach the last column, like every other `Layout` output.
    public static func lines(for text: String, width: Int, style: Style = .plain) -> [StyledLine] {
        let usable = max(width - 1, 1)
        var result: [StyledLine] = []

        /// A blank row around a fence or a rule, but never two in a row.
        func appendSeparator() {
            if result.last?.spans.isEmpty != true { result.append(StyledLine()) }
        }

        for block in parse(text) {
            let (presentation, rows) = spans(for: block)
            let indent = min(presentation.indent, usable - 1)
            let pad = String(repeating: " ", count: max(indent, 0))
            var isFirst = true

            if presentation.spaced { appendSeparator() }

            if presentation.literal {
                for row in rows {
                    let literal = row.map(\.text).joined()
                    let room = max(usable - indent - (presentation.marker.map { TextWidth.of($0.text) } ?? 0), 1)
                    // A rule fills the row; code is cut, never wrapped.
                    let shown = isRuleRow(literal)
                        ? String(repeating: "─", count: min(room, codeRowColumns))
                        : TextWidth.truncate(literal, width: min(room, codeRowColumns))
                    var spans: [StyledSpan] = []
                    // The indent always shows; the marker sits inside it.
                    if !pad.isEmpty { spans.append(StyledSpan(pad)) }
                    if isFirst, let marker = presentation.marker { spans.append(marker) }
                    spans.append(StyledSpan(shown, presentation.style))
                    result.append(StyledLine(spans))
                    isFirst = false
                }
            } else {
                // Every row carries the indent and the marker's width (the
                // marker itself, or spaces where a wrapped row lines up under
                // the first row's text), so both rooms are the same.
                let markerWidth = presentation.marker.map { TextWidth.of($0.text) } ?? 0
                let room = max(usable - indent - markerWidth, 1)
                // Each source row wraps on its own, so a line break stays a
                // line break; only its continuation starts at the margin.
                for source in rows {
                    let wrapped = wrapSpans(source, width: room, continuation: room)
                    for row in wrapped {
                        var spans: [StyledSpan] = []
                        // The indent always shows; the marker sits inside it.
                        if !pad.isEmpty { spans.append(StyledSpan(pad)) }
                        if isFirst, let marker = presentation.marker {
                            spans.append(marker)
                        } else if let marker = presentation.marker {
                            // A wrapped bullet keeps its text aligned under the
                            // first row's text, not under its marker.
                            spans.append(StyledSpan(String(repeating: " ", count: TextWidth.of(marker.text))))
                        }
                        spans += row.map { span in
                            var span = span
                            span.style = merge(span.style, over: presentation.style)
                            return span
                        }
                        result.append(StyledLine(spans))
                        isFirst = false
                    }
                }
                if rows.isEmpty || (isFirst && presentation.marker != nil) {
                    let spacer = pad.isEmpty ? [] : [StyledSpan(pad)]
                    result.append(StyledLine((presentation.marker.map { [$0] } ?? []) + spacer))
                }
            }

            if presentation.spaced { appendSeparator() }
        }

        // Keep the block separator rows out at the edges.
        while result.first?.spans.isEmpty == true { result.removeFirst() }
        while result.last?.spans.isEmpty == true { result.removeLast() }
        return result.isEmpty ? [StyledLine()] : result
    }

    /// Wraps styled spans at spaces, keeping each span's style. Words are
    /// never split except when one is wider than a row.
    static func wrapSpans(_ spans: [StyledSpan], width: Int, continuation: Int) -> [[StyledSpan]] {
        var rows: [[StyledSpan]] = []
        var current: [StyledSpan] = []
        var used = 0
        var limitNow = width

        /// Joins one token onto the current row, wrapping first when it no
        /// longer fits and dropping the space that a wrap consumed. A word
        /// wider than a whole row is split, or it would overflow.
        func emit(_ text: String, style: Style) {
            var remaining = Substring(text)
            while !remaining.isEmpty {
                let w = TextWidth.of(remaining)
                if used + w > limitNow, used > 0 { finishRow() }
                if used == 0 && remaining.first == " " { return }  // no leading space after a wrap
                if used == 0 && w > limitNow {
                    // Split the word itself: take what fits, carry the rest.
                    let chunk = TextWidth.truncate(String(remaining), width: limitNow)
                    if chunk.isEmpty { return }
                    current.append(StyledSpan(chunk, style))
                    used += TextWidth.of(chunk)
                    finishRow()
                    remaining = remaining.dropFirst(chunk.count)
                    continue
                }
                current.append(StyledSpan(String(remaining), style))
                used += w
                return
            }
        }

        func finishRow() {
            // A wrap eats the spaces at the join.
            while let last = current.last, last.text.hasSuffix(" ") {
                var trimmed = last
                trimmed.text.removeLast()
                if trimmed.text.isEmpty { current.removeLast() } else { current[current.count - 1] = trimmed }
            }
            rows.append(current)
            current = []
            used = 0
            limitNow = continuation
        }

        for span in spans {
            var token = ""
            for character in span.text {
                if character == " " {
                    if !token.isEmpty {
                        emit(token, style: span.style)
                        token = ""
                    }
                    emit(" ", style: span.style)
                } else {
                    token.append(character)
                }
            }
            if !token.isEmpty { emit(token, style: span.style) }
        }
        if !current.isEmpty || rows.isEmpty { rows.append(current) }
        return rows
    }

    /// `over` underneath `base`: bold and dim add up, a colour the span
    /// already has wins.
    static func merge(_ span: Style, over base: Style) -> Style {
        var result = span
        result.bold = span.bold || base.bold
        result.dim = span.dim || base.dim
        result.color = span.color ?? base.color
        return result
    }
}
