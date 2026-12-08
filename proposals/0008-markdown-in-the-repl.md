# 0008: Markdown in the repl

- Status: Implemented
- Depends on: 0003

## Summary

Model replies are written in markdown, and the repl used to show them raw
(`**bold**`, `##`, fences and backticks all visible). 0003 listed "render
markdown basics (code fences dimmed and indented, `**bold**`, headings
bold)" as an out-of-scope item, so this closes that gap with a small
renderer of our own: `Sources/AgentTUI/Markdown.swift`, no dependencies.

It is deliberately not a markdown library. What models actually write in a
chat reply is a narrow subset — headings, bullets, numbered lists, fences,
inline bold and code, quotes, rules — and a full CommonMark implementation
would bring links, tables, HTML and footnote machinery that a terminal
cannot show anyway, plus wrapping rules that fight the transcript's.

## Goals

- The model's **structure shows**: headings stand out, code is dimmed and
  indented, lists are marked, quotes are marked, rules are drawn.
- **The text is never lost or rewritten.** Markers disappear, words don't.
  Nothing is reordered or truncated except at the terminal's edge.
- **Broken input still reads.** Replies are cut off at `max_tokens` and by
  interrupts all the time, so an unclosed `**`, backtick or fence must
  render as the text it is, not swallow the rest of the reply.
- **Every row fits.** The transcript contract already says a row never
  reaches the last column (no terminal auto-wrap); markdown output keeps it,
  including for a single word wider than the row.
- **One linear pass**, so a 20K-character reply costs nothing worth
  measuring. No regex backtracking over the whole reply.

## Non-goals

- Links (the URL stays visible as text), images, tables, HTML, footnotes,
  definitions, setext headings — none appear often enough in a chat reply to
  pay for themselves.
- Syntax highlighting inside fences: the language is parsed but unused.
  Dimming is what 0003 asked for.
- Rendering the *prompt* as markdown. A person's typed text is shown as
  typed; someone who types `**` means it.
- A pager or a "view source" toggle. The transcript is scrollback.

## Design

Three pieces, each testable on its own:

- `Markdown.parse` — blocks (`paragraph`, `heading`, `bullet`, `numbered`,
  `quote`, `code`, `rule`) plus the inline spans inside them.
- `Markdown.presentation` / `spans(for:)` — what a block looks like: marker,
  base style, indent, whether its rows are literal. No terminal knowledge.
- `Markdown.lines(for:width:)` — layout for a width, returning the same
  `StyledLine`s everything else produces.

Two decisions worth calling out:

- **A single newline is a line break, not a space.** CommonMark's soft break
  joins the lines, which is right for prose and wrong for models, which use
  a bare newline where they mean a break. Each source line in a paragraph is
  its own row.
- **Code rows are cut, not wrapped.** Wrapping a long line inside a fence
  reflows what the model wrote as one line (a URL, one-line JSON), which is
  worse than truncating it.

Style comes from `Layout.Style` (bold, dim, cyan), the same palette as the
rest of the transcript, so a theme change reaches markdown for free.

## Testing

One suite, `MarkdownTests`, at the boundary that has the contract:
`Markdown.lines(for:width:)` and `Markdown.parse`. It pins the behaviours a
reader would notice (markers gone, words kept, structure visible), the
robustness cases (unclosed markers, unclosed fence), the recogniser edges
(`#nawa` is not a heading, `-n` is not a list, `--` is not a rule), and the
width invariant at several widths. `inline` and `parse` are `internal` for
that reason, not public.

## Alternatives considered

- **swift-markdown** (Apple's, cmark-gfm): correct CommonMark, but a
  dependency, and its AST then needs a separate layout pass that undoes the
  soft-break and wrap decisions above. Also gives no inline styling — we
  would still write the span logic.
- **Converting markdown to ANSI in one pass** with a single regex sweep:
  short, but cannot handle nesting or fences correctly, and backtracks
  over long replies.
