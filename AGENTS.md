# AGENTS.md

This file follows the https://agents.md/ standard: it holds the instructions
for AI coding agents working in this repository. It is living documentation —
update it as the project evolves.

## Project overview

This SwiftPM package is **Nawa** (نواة, "kernel"), a **basic agent harness** (a "fundamental agent
runtime") in Swift. It embeds the agent loop described in the Claude Code Agent
SDK's agent-loop documentation, plus a configurable AI Gateway (OpenAI-compatible
chat completion API and the Anthropic Messages API, with multiple providers and auto model discovery), tool calls
and the MCP protocol, AGENTS.md loading per the agents.md standard, and the ACP
protocol (streamable HTTP + WebSocket, and stdio) as the way agents communicate
with users/clients.

The package follows **CUPID** principles: Composable, Unix-philosophy (do one
thing well), Predictable, Idiomatic, Domain-Based, plus Locality of Behavior.

## Layout

- `Sources/AgentCore` — domain model: `Message`, `Role`, `ContentBlock`,
  `ToolCall`, `ToolCallResult`, `Session`, `Usage`, `AgentEvent`, `AgentResult`,
  `JSON` (a small dependency-free JSON value), `ToolRegistry`. No external deps.
- `Sources/AgentGateway` — `LanguageModel` protocol, `OpenAICompatibleClient`
  (chat/completions + SSE streaming + tool calling; streamed reasoning
  becomes `StreamChunk.thinkingDelta`; asks for usage with
  `stream_options` and retries once without it on servers that refuse
  it), `AnthropicClient`
  (Messages API, streamed by `AnthropicStreamAssembler`, which rebuilds
  the blocks `complete` would get; keeps `thinking` blocks as
  `ContentBlock.opaque` and sends them back unchanged; reads refusals
  (`stop_details` → `ModelResponse.refusal`) and asks for server-side
  fallback (see Refusals below); authenticates with an API key or Workload Identity
  Federation via `WorkloadIdentityTokenSource` in `WorkloadIdentity.swift`,
  one cached token per process), `Gateway` with multiple
  providers (each `ProviderConfig.api` is `openai` or `anthropic`), fallback
  providers tried in order when one can't serve (`fallbackProviderNames`,
  `GatewayFailover` cooldowns; `ModelRequest.mayFailOver` opts out;
  `ModelResponse.providerName`/`replacedProvider` say who answered) and auto
  model discovery (`GET /v1/models`, cached per provider for the
  Gateway's life; a whitelist nothing on the server matches is an error),
  `ProviderConfig` (its `headers` go with every request, the client's own
  winning; an `env:NAME` key whose variable is unset fails with
  `GatewayError.configuration` before the call and never fails over; its
  `requestTimeout`, 600 s by default, is how long a call waits before it
  fails over; its `reasoningEffort` is sent as given, as `reasoning_effort`
  on OpenAI-compatible APIs and `output_config.effort` on Anthropic's,
  and nil sends nothing, the provider's default, which is the maximum on
  some; `ModelRequest.reasoningEffort`, from the `effort` setting, wins
  over it). An OpenAI stream that ends without `[DONE]` or a
  `finish_reason` is `incompleteStream`. Tool arguments that aren't JSON
  (cut off at `max_tokens`) reach the loop as `JSON.string(raw)`, never `{}`.
  `AgentConfigStore` (the per-directory config file written by `nawa config`).
- `Sources/AgentJSONRPC` — JSON-RPC 2.0 envelope shared by MCP and ACP.
- `Sources/AgentTools` — built-in tools: `ShellTool`, `ReadFileTool`,
  `EditFileTool`, `SearchTool` / `ListFilesTool` (ripgrep; without it,
  `FileWalk` gives the same results, .gitignore included), `CurrentTimeTool`,
  `EchoTool` (tests/demos), and `ToolSearchTool` / `CallToolTool`, which put
  large MCP tool sets behind two tools. Tools that touch files take the
  session's `workingDirectory`. `shell` runs `<shell> -c` with the first
  `bash` on `PATH`, else `/bin/sh` (its description then asks for POSIX
  syntax). `read_file` reads whole files by default,
  since paging costs a model call per page, up to 2000 lines or 40K
  characters, stopping at a whole line and saying where to go on.
  `search` stops at 100 matches or 12K characters, names the files
  holding the rest, and pages on with `offset`. `list_files` without a glob shows a directory of more than 200 files as
  an overview (two levels, deeper folders with file counts). Long output
  is cut to head + tail with the full text saved to a private temp file
  (`CapturedOutput`: 0600 in `$TMPDIR/nawa-<uid>/`, 0700; output over
  256 KB is read at its ends only). `shell` takes `timeout_seconds`
  (default 600); on timeout or cancellation (Esc) the command's process
  group gets SIGTERM, then SIGKILL after 2 s; a signal death reads `killed
  by signal N`. Lines split on `\n` and `\r\n`. `search` skips files over
  10 MB (rg `--max-filesize`, the same in `FileWalk`) and keeps its matches
  when rg reports errors (exit 2). `read_file` cuts lines at 500
  characters and names the command for the rest. `edit_file` writes
  through symlinks and keeps file modes. Paths expand `~`; rg is found on
  `PATH` (the parity tests run only where a real `rg` binary is).
- `Sources/AgentInstructions` — the system prompt (proposal 0006).
  `ProjectInstructions` loads the AGENTS.md chain from the cwd up to the
  git root (outside git, the cwd only; a folder without one uses its
  CLAUDE.md), root-first / nearest-last so the closest file wins. Files
  that aren't regular UTF-8 files of at most 256 KB (AGENTS.md, SOUL.md,
  SKILL.md) are skipped.
  `SystemPrompt.firstPrinciples` (working style, accuracy, safety)
  starts every session's system message: `AgentLoop` puts it there and
  adds its caller's `systemPrompt` after it (`SystemPrompt.composed`).
  No caller, library user or project file can drop it.
  `SystemPrompt.load(for:)` builds what the CLI adds, in a fixed order:
  - persona and reply style (Nawa's, or the user's
    `~/.config/nawa/SOUL.md`);
  - the project's `SOUL.md`;
  - AGENTS.md;
  - the skills list;
  - cwd and platform.

  It also returns the tools the prompt relies on. `Skills.swift` finds
  skills (`SkillCatalog`): `<name>/SKILL.md` in `.agents|.claude|.nawa/skills`
  from the cwd up to the git root, then the user's
  `~/.config/nawa|~/.agents|~/.claude/skills`, nearest name wins. The list
  is kept under `SkillCatalog.indexBudget` by shortening descriptions; once
  shortened, `SkillSearchTool` (`skill_search`) is added. Keep the prompt
  free of per-turn values: it is the cached prefix.
- `Sources/AgentJournal` — the session journal (proposal 0005): one JSON
  Lines file per session, recording every message, model call (request
  by message ids, usage, cost, timings, failed attempts, `WireFacts`),
  tool run and context rewrite. The record types (`JournalRecord`,
  `SessionJournal`) are in `AgentCore`; `JournalFormat` is the line
  format (snake_case, nils left out; change both sides together and keep
  `modelCallUsesTheDocumentedFieldNames` passing), `JournalFile` the
  writer (0600 file in a 0700 directory, one line per record, never fails
  a run; one writer per file, held with `flock`: `init(continuing:)` locks
  up front and throws `JournalFileError.inUse`), `JournalReader`
  the reader (skips cut-off lines, rebuilds requests and contexts;
  `replay()` gives the `SessionState` that `AgentLoop(restoring:)` goes
  on from; `missingContextMessageIDs` names messages a context rewrite
  needs that the file lacks). `model_call` records carry `helper`
  (whether the helper model answered); replay counts helper usage from
  it, and from the purpose for older journals. `SessionStore` is the CLI's
  sessions directory: file names, lookup by listing (never by joining an
  id into a path), pruning (`pruneJournals` keeps journals a running nawa
  holds), `defaultDirectory(environment:)` (reads no `NAWA_*` variables).
  `AgentLoop(journal:)` writes it; nil records nothing. A message's id
  must always mean the same content: rewriting a message gives it a new id.
- `Sources/AgentLoop` — `AgentLoop`: the Runner/Event loop. Drives a session
  (init event → turns → tool execution → result), with maxTurns/maxBudget
  caps, usage accounting, and cost estimates. There is no turn cap by
  default: from turn 50 (`loopCheckAfterTurns`) `LoopDetector` stops a run
  whose last 10 turns repeat the same tool calls with the same results 3
  times. Runs never overlap: a new run cancels the one in progress and
  waits for it to end; a cancelled turn keeps the results of tools that
  finished. `maxBudgetUSD` is checked before each model call: a reply that
  crosses it is kept when it is the answer, and its tool calls don't run.
  Tool calls cut off at `max_tokens` or with non-object arguments get an
  error result instead of running. `onEvent` gets exactly what the stream
  yields. `steer(_:)` hands a running loop a message ("wrap up now"): it
  arrives as a user message after the current turn's tool results, and keeps
  a run going that would otherwise have ended (that call counts as a turn).
  A steer pending at `maxTurns` gets one more model call, once per run: a
  text answer is the run's `success`, tool calls still run and the run ends
  as `errorMaxTurns`. `LoopOptions` also turns on
  the token savers: `keepToolResults` / `keepToolResultChars` (clear old
  tool output in batches, by count or by size, leaving a one-line note of
  what each result was),
  `compaction` (summarize older messages; adds a `remember` tool whose notes
  survive), `subAgents` (a `task` tool running a fresh child loop), and
  `helperModel` (cheaper model for both, priced with `helperPricing`; a
  summary the helper can't make, e.g. a model the provider doesn't serve,
  is made by the session's model instead, with an informational event). See
  `ContextShrinking.swift`. Always on:
  - A tool result identical to one still whole in the context reaches the
    model as a pointer to it; events, the UI and the loop check still see
    the real output.
  - Compaction asks for fixed sections, updates an earlier summary, and
    appends exact `Files read:` / `Files changed:` lists.
  - `task` takes a `context` (what the parent already knows). Its answer
    is capped at 24K characters.
  - Several `task` calls in one turn run at once (at most 4), splitting
    the remaining budget. Other tools still run one at a time. The main turn streams (`streamReplies`, on by
  default; the `stream` setting turns it off) and yields `.stream` events
  as the reply arrives; summaries and sub-agents don't stream. ACP sends
  reasoning as `agent_thought_chunk`. A sub-agent's events are forwarded live as
  `AgentEvent.subAgent(SubAgentUpdate)`, tagged with the parent's `task`
  call id; ACP shows them as `tool_call_update`s of that call. A sub-agent
  may only spend what is left of `maxBudgetUSD`. A declined reply is
  dropped and retried on `fallbackModel` (see Refusals below).
- `Sources/AgentTUI` — the `nawa repl` chat UI (proposal 0003; depends on
  `AgentCore` only, gets the agent as a `ChatSession` of closures).
  `Transcript` reduces `AgentEvent`s to committed `Block`s (append-only
  scrollback) plus `LiveState`, whose `InFlight` holds the newest part of
  a streaming reply for the live preview (proposal 0004; never committed:
  the turn commits whole, after a `· thought for Ns` note); `Layout` / `TranscriptLayout` turn them
  into `StyledLine`s for a width (display-width wrapping, never the last
  column, agent text sanitized of control characters); `ToolDisplay` has
  the one-line tool labels and result summaries. Model replies are drawn by
  `Markdown.swift` (`TranscriptLayout.markdown`): headings bold with `#`/`##`
  kept, `**bold**`/`__bold__` bold, `` `code` `` cyan, fences dimmed and
  indented with their rows cut rather than wrapped, list markers and quotes
  marked, `---` drawn across the row. Parsing, presentation and layout are
  separate so each is testable, and everything is one linear pass:
  unclosed `**` or an unclosed fence still reads, because replies get cut
  off at `max_tokens` all the time. Text inside a fence is never styled.
  A single newline is a line break, not markdown's soft space — that is how
  models write. Wrapping keeps a bullet's continuation under its text, and
  a word wider than the row is split so no row can reach the last column.
  Replies only: prompts stay bold plain text, and tool output keeps its
  own dim styling. `ChatApp.run` picks the
  UI: `InlineChat` on a terminal, `PlainChat` otherwise (or `--plain`).
  `InlineChat` is one main-actor loop over keys, run events, ticks and
  resizes; Enter during a run queues, Esc / Ctrl-C interrupt (ending the
  run's stream cancels it); an interrupt puts the queued prompts back in
  the editor instead of running them. `InlineScreen` draws each frame as one string
  of relative moves (no alternate screen); `LiveRegion.swift` lays out the
  status line and the prompt box. `SlashCommand` (`/help`, `/clear`,
  `/cost`, `/tools`, `/config`, `/effort`, `/model`, `/exit`; only a
  single line is a command, and extra words after one other than
  `/config` / `/effort` / `/model` get a warning) runs the same in both
  UIs; `/effort high` is `/config set effort high`, `/effort default`
  unsets it; `/clear` calls `ChatSession.reset`. `/model` lists the
  provider's models, switches with an id and goes back with `default`,
  through the `ChatSession.models` / `selectModel` hooks; a session
  without them says it can't switch. The listing is fetched in the
  background, so `/model` never waits on the network. After a refusal
  both UIs ask whether to keep the
  declined prompt (`DeclinedRequest.swift`). `Terminal` is the only file touching
  termios, ioctl and signals. It restores the terminal on exit,
  SIGTERM/SIGHUP and crash signals (async-signal-safe handlers that then
  defer to the previous handler); a resume after Ctrl-Z re-enters raw mode
  and bracketed paste. `PlainChat` catches Ctrl-C during a run to
  interrupt it. `Terminal.readHiddenLine` reads secrets for `nawa config`
  (getpass truncates at 128 characters on macOS). Without bracketed paste,
  a CR with more bytes behind it in the same read is a newline; a paste
  whose end marker never comes is taken after ~2 s of silence. Tests replay frames on `VirtualTerminal`.
  `PlainChat` is line mode
  (pipes, `TERM=dumb`); it turns Shift-Enter
  sequences (`ESC[27;2;13~`, `ESC[13;2u`) typed in cooked mode back into
  newlines.
- `Sources/AgentMCP` — `MCPClient`: spawns MCP servers (a bare `command`
  is looked up on `PATH`; `MCPServerConfig.workingDirectory`, which the CLI
  sets to the session's cwd), speaks JSON-RPC 2.0 (`parseJSONRPCLine`, ids
  matched by `JSONRPCID`), exposes their tools. Server errors, server exit
  (stdout EOF), timeouts (60 s for initialize/list, 600 s for tool calls)
  and task cancellation fail the call with `MCPClientError`. Server
  requests are answered: `ping` with `{}`, others with method-not-found.
- `Sources/AgentACP` — `ACPServer`: ACP over streamable HTTP and WebSocket on
  a single `/acp` endpoint (Hummingbird), `ACPStdioTransport` (ACP over
  stdin/stdout), plus the JSON-RPC frames. `ACPConnection` owns dispatch and its sessions; `close()` ends
  it (DELETE, WebSocket close, stdin EOF): prompts cancelled, sessions and
  their MCP servers released, streams finished. Sessions reach their
  connection through a weak `ConnectionSink`. Every route checks each
  request in one place, `ACPServerConfiguration.admission`:
  - any `Origin` must be in `allowedOrigins` (empty by default), else 403;
    a `ws://`/`wss://` Origin is a native WebSocket client, not a page
    (swift-websocket's client always sends one), and passes;
  - with `bearerToken` set, `Authorization: Bearer <token>` must match
    (compared in constant time), else 401, and any Host is accepted;
  - without one, Host must be loopback or the bound address (DNS
    rebinding), else 403.

  Hummingbird answers any refused WebSocket handshake with 400.
  `ACPRemoteBridge` (`nawa connect`) is the client side: stdin lines to
  WebSocket text frames and frames to stdout lines, over
  `HummingbirdWSClient` (NIOSSL for wss); it reads stdin with the same
  `standardInputLines()` as `ACPStdioTransport`. When stdin ends it
  closes once every request it forwarded has its answer, so a script can
  pipe requests in and read the replies. A server that closes
  first, or a stdin read that fails, ends it with an error (exit 1). Each SSE stream has one reader
  (`attachStream`; a second GET gets 409, an unknown session 404). A new
  `session/prompt` cancels the running one and starts after it answers; a
  cancelled turn stops with `cancelled`; `session/load` of a session
  mid-turn is an error, and loads of one unloaded session share one
  restore. Prompts accept `resource` (as `<file uri>` text) and
  `resource_link` blocks; `usage_update.size` is the compaction point.
  Each transport picks its `ACPOutboundRouting` (`.perSession` SSE streams
  for HTTP, `.singleStream` for stdio/WebSocket) and feeds raw frames to
  `handle(text:)`, which also answers unparseable ones. With
  `ACPCapabilities.loadSession`, `session/load` rebuilds a session through
  `ACPSessionFactory.restoreLoop` and replays its conversation as
  `session/update`s, and `serve` unloads sessions idle for
  `ACPServerConfiguration.idleSessionTimeout`, rebuilding them on their
  next request.
- `Sources/nawa` — executable: `serve` (ACP server), `acp` (ACP over stdio),
  `connect <url>` (ACP over stdio bridged to a remote `serve`),
  `repl` (interactive), `config` (interactive per-directory provider setup,
  `ConfigCommand.swift`), `sessions` (`SessionsCommand.swift`), and
  `prompt [dir]` (prints the system prompt a session there would get). `WakuCompatibility.swift` implements the Kimi Code
  CLI commands Waku calls, so Nawa can stand in for Kimi Code inside Waku.
  In `acp` mode stdout carries the protocol: never `print` there.
  Usage errors go to stderr with exit status 2 (`UsageError`), other
  failures exit 1. SIGPIPE is ignored (a dead MCP server must not kill
  nawa). A failing MCP server is reported on stderr and stopped; MCP tool
  names are cleaned to `[A-Za-z0-9_-]` (server part at most 20
  characters, the whole name at most 64).
  `repl` builds a `ChatSession` from an `AgentLoop` (a fresh one on
  `/clear`) and hands it to `AgentTUI`. `RemoteAccess.swift` parses
  `serve --host/--port/--token` and `connect`: a token is `env:NAME` or
  `file:<path>`, never the value (it would show in `ps`); a non-loopback
  `--host` without `--token` uses `<state dir>/serve-token`
  (`SessionStore.stateDirectory`), made once with 32 random bytes (hex,
  0600, `O_EXCL`) and refused if not ours and 0600. `connect` defaults to
  `$NAWA_SERVE_TOKEN` (a secret like an API key, not a setting).
- `Tests/` — Swift Testing suites, one per module.
- `proposals/` — design proposals for larger changes (`NNNN-title.md`; format
  and index in `proposals/README.md`). Read the relevant one before building
  a proposed feature, and update its status when it lands.

## Build & test

```
swift build
swift test
```

Nawa builds on macOS and Linux. Linux Foundation lacks a few Apple APIs,
so a couple of spots pick their implementation per platform; keep any new
platform-specific code just as small:
- `URLSession.streamBytes(for:)` (`AgentGateway/StreamingHTTP.swift`) is
  `bytes(for:)` on macOS and `ResponseByteStream` (delegate-based) on Linux.
  Its requests share one long-lived `StreamingSession` per owning session.
  Never create and release a `URLSession` per request on Linux: releasing
  one after HTTPS aborts the process (swift-corelibs-foundation#5203).
  That covers streaming only. A non-streaming HTTPS call made directly on
  a short-lived session still hits the bug, so keep the sessions that
  `complete` and model discovery use long-lived (`URLSession.shared` is).
- stdin in `ACPStdioTransport` is `FileHandle.bytes.lines` on macOS and
  `InputLines` (`DispatchIO`) on Linux.
Both Linux types build everywhere and are tested on macOS too. To run the
suite on Linux: `docker run --rm --platform linux/amd64 -v "$PWD":/src -w /src swift:6.4 swift test`
(slow under emulation, and on Apple Silicon the emulated compiler and
test runners sometimes die with "Illegal instruction"; there, use
`--platform linux/arm64` instead: the same Linux Foundation, run natively).

## CI and releases

GitHub Actions (`.github/workflows/`):
- `ci.yml` builds and tests on every push to `main` and every pull request:
  macOS (`macos-26`, its default Xcode) and Linux (`swift:6.4.1` container).
  Both workflows cache `.build` with `.github/actions/swift-build-cache`
  (keyed on the compiler and `Package.resolved`), so CI compiles the
  dependencies only when they or the compiler change.
- `release.yml` publishes a release when a tag `vX.Y.Z` is pushed: on each
  platform it runs the same tests as `ci.yml`, then builds `nawa-X.Y.Z-macos-arm64.tar.gz` (ad-hoc signed, not
  notarized) and `nawa-X.Y.Z-linux-amd64.tar.gz` (fully static, Swift Static
  Linux SDK / musl), each with a `.sha256`, checks `--version` and an ACP
  `initialize` on both, then creates the GitHub release with generated notes
  (or adds the files to one that already exists, e.g. written by hand),
  then pushes the new formula to the Homebrew tap
  github.com/bunasys/homebrew-tap (`brew install bunasys/tap/nawa`).
  The formula comes from `scripts/homebrew-formula.sh`; pushing it needs
  the `HOMEBREW_TAP_TOKEN` secret (a fine-grained token with Contents
  read & write on the tap repo). Without it the job warns and skips.
  Run it by hand from the Actions tab for a dry run that publishes nothing.

To release: push `main`, then
`git tag -a vX.Y.Z -m "Nawa X.Y.Z" && git push origin vX.Y.Z`. No version
commit: the workflow writes the tag's version into
`Sources/AgentACP/Version.swift` before building, and `nawa --version`
prints it. Builds from the repo say `dev`; never commit a stamped
`Version.swift`.

The Static Linux SDK must match the container's compiler exactly: to move
to a newer Swift, change the `swift:` image in both workflows together with
`STATIC_SDK_URL` and `STATIC_SDK_CHECKSUM` in `release.yml` (verify the
SDK's `.sig` against swift.org's keys before taking its checksum).
`--static-swift-stdlib` alone is not enough: that binary still needs
`libcurl` on the user's machine.

## Running

```
# start the ACP server (streamable HTTP + WebSocket on 127.0.0.1:7878/acp)
swift run nawa serve

# reachable from other machines: needs a bearer token (here the generated
# ~/.local/state/nawa/serve-token). No TLS: put a TLS proxy in front, or
# keep it on a trusted network or VPN.
nawa serve --host 0.0.0.0 --port 7878
# or: NAWA_TOKEN=... nawa serve --host 0.0.0.0 --token env:NAWA_TOKEN

# on the other machine: an ACP client that launches a stdio command uses
# `nawa connect` (stdin/stdout ⇄ WebSocket), e.g. Zed's settings.json:
#   "agent_servers": {
#     "Nawa (devbox)": {
#       "command": "nawa",
#       "args": ["connect", "wss://devbox.example/acp", "--token", "file:/Users/me/.nawa-devbox-token"]
#     }
#   }

# interactive REPL against an OpenAI-compatible gateway
NAWA_GATEWAY_URL=https://api.openai.com/v1 \
NAWA_GATEWAY_API_KEY=$OPENAI_API_KEY \
NAWA_MODEL=gpt-4o-mini swift run nawa repl
```

## Model/provider configuration

The quickest path is `swift run nawa config` from the project directory: it
prompts for the API (`openai` or `anthropic`), a base URL and API key, lists the endpoint's models via
`GET /v1/models`, and saves the chosen provider + model in
`~/.config/nawa/config.json` (`$XDG_CONFIG_HOME` / `$NAWA_CONFIG_FILE`
honoured) — for that directory, or with `--global` for every directory
(`nawa config --global add`). Several providers can be saved per layer;
`nawa config list`, `nawa config use <name>`, and `nawa config remove <name>`
manage them, and each takes `--global`.
`serve` / `acp` / `repl` read that file for the current directory (ACP: the
session's `cwd`) unless `NAWA_GATEWAY_URL` is set (`NAWA_GATEWAY_API=anthropic`
selects the Anthropic wire API for that override; without a URL it means
`https://api.anthropic.com` with `ANTHROPIC_API_KEY`). A directory that saved
no providers of its own uses the global layer, so `nawa config --global add`
once is enough to start in any new project; a directory with providers of
its own replaces them whole, except that a provider with the same name and
no `apiKey` of its own takes the global one's key and auth
(`GatewayConfig.inheriting(credentialsFrom:)` — "same endpoint, this
project's key"). `Gateways.json` is
read from the session's directory. `serve` / `acp` keep one `Gateway` per
directory for the process (`GatewayCache`), so sessions share failover
cooldowns and discovered models; it is rebuilt when the directory's
config changes.

The repl's `/model` lists what the provider advertises (fetched once in the
background when the conversation starts, `ModelList`), `* ` on the model in
use; `/model <id>` saves the `model` setting for the directory, applies it to
the running loop at once and prints the note line; `/model default` goes back
to the provider's own choice. Typing an id the provider didn't list still
works.

Providers can also be configured in code through `ProviderConfig` + `Gateway`:
multiple OpenAI-compatible endpoints (OpenAI, Azure, Ollama, vLLM, LiteLLM,
LM Studio…) can be registered; the gateway routes to the active one and can
auto-discover models via `GET /v1/models` when none is configured. API keys
may be literals or `env:NAME` references. `Gateway` only routes: environment
fallbacks (`ANTHROPIC_WORKSPACE_ID`, the federation variables) are applied
once at load time with `GatewayConfig.withEnvironmentDefaults()`.

## Refusals

A model may decline a prompt (Anthropic's safety classifiers, e.g. the
`cyber` category, or OpenAI's `content_filter`): `StopReason.refusal`,
an HTTP 200, not an error. The loop drops that reply, partial text and
tool calls included, emits `AgentEvent.refusal(RefusalNotice)`, and asks
another model:
- On api.anthropic.com, `AnthropicClient` sends `fallbacks: "default"`
  (beta `server-side-fallback-2026-07-01`), so the server retries on the
  model Anthropic recommends for the category and the reply arrives with
  a `fallback` block (kept and sent back where it was; the declined
  model's tool calls and thinking before it are dropped). Set
  `ProviderConfig.serverFallbacks` to change the default; a 400 naming
  the field gets one retry without it.
- Otherwise the loop retries once per run on the `fallback_model` setting
  (`LoopOptions.fallbackModel`), or on the provider's
  `recommended_model`, and the conversation stays on that model —
  `removeDeclinedRequest` puts it back to the one the session was on
  (`AgentLoop.model`, the `model` setting's value).
  `reasoning_extraction` refusals are not retried: the prompt needs rewording.
No answer ends the run as `AgentResultKind.refused` (ACP: `refusal`).
`AgentResult.refusal` marks a run that had one; the repl then asks to keep
the prompt or remove it with `AgentLoop.removeDeclinedRequest`, which also
returns to the original model. A declined prompt left in the context is
resent with every request and can get later prompts declined too.

## Session journals

Every CLI session is recorded as a JSON Lines journal (proposal 0005):
`repl`, `acp`, `serve` and Waku's one-shot prompts, one file per session
named `<started-at>-<id>.jsonl`, in the `sessions_dir` setting, else
`$XDG_STATE_HOME/nawa/sessions`, else `~/.local/state/nawa/sessions`.
`sessions off` turns recording off (and with it resuming and
`session/load`); both are read from the directory nawa starts in. Journals hold everything the model saw, secrets in tool
output included, so they are `0600` in a `0700` directory.
- `nawa repl --resume [id]` goes on with a session (no id: the repl
  session in this directory written to most recently), showing its last
  prompts. A session open in another nawa can't be resumed or loaded
  ("session <id> is open in another nawa"), and prune keeps it. A journal
  whose context names lost messages is refused; unreadable lines are
  reported on stderr.
- ACP advertises `loadSession`; `serve` unloads a session after
  `session_idle_minutes` (default 30) without a prompt.
- `nawa sessions list [--all]`, `show <id>`, `path <id>` (for `jq` or
  DuckDB), `prune --older-than 30d`. Nothing is deleted automatically.
- A journal that can't be written says so once on stderr and stops; the
  session goes on.

## System prompt and skills

Every session's system message is `SystemPrompt.firstPrinciples` followed
by the caller's prompt. `AgentLoop` composes it, so programs that link
Nawa (Hafez) add their instructions and can't replace the principles.
`repl` / `acp` / `serve` add `SystemPrompt.load(for: cwd)` (proposal 0006;
`nawa prompt` prints the whole message).
- **SOUL.md:** the user's own replaces the persona; a repo's is only added
  on top; the safety section always stays.
- **Skills:** listed by name and description and loaded with `read_file`.
  `project_skills off` keeps only the user's skills; `skills off` turns
  skills off.
- **Changing the default prompt:** it teaches the habits that keep
  sessions cheap (find before reading, filter output, batch calls, use
  data for live systems). Keep it short, and measure changes with session
  journals.

## Settings

Settings are typed. Two layers:
- **`LoopSettings`** (`AgentCore`): the agent loop's settings as a
  published contract. Codable, fixed snake_case keys (`compact_at`,
  `helper_model`, `price` as `{input_per_million, output_per_million}`,
  `helper_price`, `max_budget_usd`, `fallback_model`, `stream`,
    `effort`, `model`), every field optional. `effort` is sent with each turn of
    the session's model in place of the provider's `reasoningEffort`
    (summaries and helper sub-agents keep the provider's). `model` is not
    an option: the program that builds the loop sets `AgentLoop.model` from
    it (repl, `/model`, Waku's `--model`), so `serve` / `acp` never pin a
    model on a session — ACP clients keep choosing it with
    `session/set_model`.
  - `LoopOptions.applying(_:)` (`AgentLoop`) puts them over options built
    in code, which is how a library user (Hafez) takes settings a server
    sends.
  - Keep the keys stable; `LoopSettingsContractTests` pins them.
- **`DirectorySettings`** (`AgentGateway`, next to `AgentConfigStore`):
  what `nawa config` saves per directory, which is `LoopSettings` plus
  the CLI's own `skills`, `project_skills`, `sessions`, `sessions_dir`
  and `session_idle_minutes`. In the file the fields sit flat, not
  nested.

Both layers live in the one `config.json`: `settings` per directory and
`globalSettings` for every directory (`AgentConfigStore.resolvedSettings(for:)`
lays the directory's over the global one, so a directory sets what it needs
and inherits the rest). Precedence is **environment → directory → global →
default**, and `Settings.report` / `describe` say where each value came from
(`(from NAWA_X)`, `(saved)`, `(global)`, `(default)`).

The CLI side (`Sources/nawa/Settings.swift`):
- **Changing settings:** `/config` in the repl (and `/effort` for the
  `effort` setting, `/model` for `model`) and `nawa config
  settings|get|set|unset`. Every write
  goes through `AgentConfigStore.modify(at:)`, which locks
  `config.json.lock`; `save` writes a 0600 temp file and renames it. A
  relative `sessions_dir` is saved absolute.
- **Which layer:** `ConfigScope` (`--global`, stripped from the words once
  in `ConfigCommand.splitScope` so every subcommand and `/config` read it
  the same way). Without it a change is saved for the current directory;
  with it, for every directory, and the confirmation says so. A directory
  with its own providers replaces the global ones whole.
- **What a person types:** each `Setting` maps the typed text (`200k`,
  `3,15`, `on`) to one `DirectorySettings` field through a key path, and
  shows it back.
- **The environment:** each setting also reads its `NAWA_*` variable,
  which wins over both saved layers; variables that don't parse are
  reported once at startup (`Settings.environmentProblems`), and
  resolving settings is silent. `Settings.resolved(for:)` gives the
  result. The libraries read no `NAWA_*` variables for these: callers
  pass typed values (`SystemPrompt.load(skills:projectSkills:)`).
- **Per session:** `repl`, `acp` and `serve` build each session's loop
  options (`defaultLoopOptions(settings:)`) and system prompt from its
  directory's settings.
- **While the repl runs:** `/config set` replaces the running
  `AgentLoop.options` (settable, behind its own lock) and `/model` sets
  `AgentLoop.model`; both print the one note line saying what the session
  runs now (`runningNote`: model and effort). Skills settings
  apply on `/clear`; `sessions*` the next time nawa starts.
- **Adding one:** add the field to `LoopSettings` (if the loop uses it)
  or `DirectorySettings`, and a `Setting` to `Settings.all`. Don't add a
  bare environment variable.
- **Not settings:** `NAWA_CONFIG_FILE` (where the config is) and the
  provider overrides (`NAWA_GATEWAY_*`, `NAWA_MODEL`,
  `NAWA_GATEWAY_CONFIG`); providers are configured with `nawa config
  add/use`.

## Token costs

Every turn resends the whole conversation, so keep its prefix stable:
`AnthropicClient` sets prompt-cache breakpoints on the last tool, the system
prompt and the newest message; OpenAI caches stable prefixes on its own.
Don't put changing values (dates, file lists) in the system prompt, keep the
tool order fixed, and rewrite old messages only in large batches. `Usage`
keeps cache reads/writes apart from fresh input; `Pricing` prices them.
The `helper_model` setting sets the helper model for `serve` / `acp` /
`repl`; `price` and `helper_price` (`"input,output"` USD per million
tokens) turn on cost estimates for the main and helper models.
`max_budget_usd` stops a prompt once the session's estimated cost
reaches it (needs `price`). `compact_at` (default 120k) is when older
messages are summarized. The repl footer reads `1.9M tokens used · context 80k/120k
(67%)`: the first number is the session's total spend over all calls;
the second is the last request's size against that compaction point,
not the model's window.
Streaming costs nothing extra: the reply is the same, it just arrives
in pieces. OpenAI-compatible streams only report usage when asked with
`stream_options.include_usage`, so keep that in the request (servers
that refuse it get one retry without it, and then no usage).

## Working with this repo (guidance for agents)

- Keep modules focused: each target in `Sources/` does one thing well.
- Domain types live in `AgentCore`; transports only ever speak `JSONRPCMessage`
  and domain types — never Thread/process primitives.
- Follow the Locality of Behavior principle: keep related code together, behaviors
  adjacent to the data they operate on.
- When adding a tool, add its test in the matching test suite.
- Commands: build with `swift build`, test with `swift test`. Both must stay
  green before committing.
- `origin` is the public repo github.com/bunasys/nawa. Push only `main`
  (`git push origin main`), never `--all` / `--mirror`: local
  `refs/waku/*` snapshots are not meant to be published.
- Never commit secrets: API keys go in environment variables or `env:NAME`
  references, never in tracked files. Before pushing, scan the outgoing
  commits (`git log -p origin/main..main`) for keys.
