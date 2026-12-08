# Global configuration by default, and switching model in the repl

- Status: Implemented
- Depends on: 0006 (settings), 0005 (journals, for `model` replay)

## 1. Summary

Make `~/.config/nawa/config.json` hold a **global layer** of providers and
settings, used by every directory that doesn't override it, and add
`/model` to the repl so the model is changeable without leaving the chat
(the `effort` setting and `/effort` already do this).

## 2. Motivation

Two everyday frictions.

**A global setup has to be copied into every directory.** `nawa config`
writes providers *per directory* (`AgentCLI.gatewayConfig`, precedence 1–4
below), so a person who works in ten repositories runs `nawa config` ten
times, and each copy holds the same API key reference. Start the repl in a
fresh directory today and, with no file and no `NAWA_*` variables, it
silently targets `https://api.openai.com/v1` with `OPENAI_API_KEY` —
global configuration, but only the one the provider picked for you.

**The model can't be changed mid-session.** `effort` is a setting
(`/effort high`), but the model is fixed when the repl starts
(`gateway.activeProvider?.model`); changing it means quitting and editing
the config. `AgentLoop.model` is already settable and journalled
(`modelChanged`, ACP `session/set_model` uses it), so the loop can do it —
only the repl can't ask.

## 3. Goals / Non-goals

Goals:

- One global layer for providers **and** settings; a directory's own
  values win over it, and the environment still wins over both.
- `nawa config` and `/config` can write to either layer, visibly.
- `/model` in the repl: list what the provider offers, switch, go back to
  the default. `/effort` keeps working as it does.

Non-goals:

- No new ACP feature (`model/list`, `set_model` stay as they are); `acp`
  and `serve` change only in that they resolve config the same way (see
  §4.1: a directory with saved providers behaves exactly as today).
- No per-session config file, no `Gateways.json` format change.
- No change to `nawa prompt`.
- Not a model *catalogue*: `/model` lists what the provider advertises,
  not a curated list with prices.

## 4. Design

### 4.1 Two layers in one file

`AgentConfigStore` (`Sources/AgentGateway/AgentConfigStore.swift`) gains
two fields next to the existing ones:

```json
{
  "version": 1,
  "global":         { "activeProvider": "anthropic", "providers": [ … ] },
  "directories":    { "/Users/me/app": { … } },
  "globalSettings": { "effort": "high", "compact_at": 200000 },
  "settings":       { "/Users/me/app": { "helper_model": "small" } }
}
```

Both are `decodeIfPresent ?? nil`, like `settings` today, so files written
by older builds still load and version stays 1 (an older build drops the
global layer when it saves, which is the same trade `settings` already
makes — better than a bump that stops it reading its providers).

**Settings** merge in `AgentConfigStore`:

```swift
/// `directory`'s settings over the global layer: a directory sets what it
/// needs and inherits the rest.
public func resolvedSettings(for directory: URL) -> DirectorySettings {
    globalSettings.overlaid(by: settings(for: directory))
}
```

`Settings.resolved(for:store:environment:)` then overlays
`fromEnvironment(environment)` on top exactly as today. Precedence becomes
**environment → directory → global → default**, one line in the docs and
one line in `Settings.describe` (a global value reads `(global)`, a
directory one `(saved)`).

**Providers** merge in one place, `gatewayConfig(for:)`:

```swift
/// The directory's providers, or the global ones when it saved none; a
/// directory provider that names a global one and sets no key/api/URL of
/// its own takes them from it ("same endpoint, this project's key").
public func gatewayConfig(for directory: URL) -> GatewayConfig?
```

- No directory entry (or one with no providers) → the global layer.
- A directory entry with providers → it replaces the global layer
  wholesale, provider by provider inheriting *only* what it left empty:
  `apiKey`, `api`, and `baseURL` are required-ish today, so the rule is
  narrow: **a provider in the directory layer with the same name as a
  global one and no `apiKey` of its own uses the global one's key and
  auth** (workspace ID, workload identity, headers). Everything else is
  the directory's.

`AgentCLI.gatewayConfig` then reads:

1. `NAWA_GATEWAY_URL` (unchanged),
2. `store.gatewayConfig(for:)` — now the layered lookup,
3. `NAWA_GATEWAY_CONFIG` / `Gateways.json` (unchanged),
4. the API's own endpoint from `OPENAI_API_KEY` / `ANTHROPIC_API_KEY`
   (unchanged).

So a directory with saved providers, or a process with `NAWA_GATEWAY_URL`
set, behaves exactly as it does now; only a directory with nothing saved
starts using the global layer, which is empty until someone writes to it.

### 4.2 Writing to either layer

One new type, shared by the CLI and the repl, so there is one grammar:

```swift
/// Which layer a `nawa config` / `/config` change goes to.
struct ConfigScope { var isGlobal = false }  // parsed from `--global`
```

- `nawa config add|use|remove|set|unset|get` and
  `nawa config settings` take `--global`; it is stripped from the
  arguments at the top of `ConfigCommand.run` (one place) and
  `add`/`use`/`remove` pass it on to the store (`for: scope`,
  defaulting to the directory), so the call sites in
  `ConfigCommand.swift:28,36,42` change but their behaviour doesn't.
- `nawa config add` asks, when a terminal is attached: `Save to
  (directory/global) [directory]`, overridable by `--global`. Default
  stays "this directory", so nothing existing changes scripts' behaviour.
  `nawa config list` prints the global providers after the directory's,
  marked as such.
- In the repl, `/config --global set effort high` and
  `/config --global unset effort` reach the same code; the confirmation
  line says which layer changed:
  `effort = high; takes effect now (global: every directory)`.
- `nawa config list` / `/config` printed by `Settings.report` gain a line
  above the settings: `providers: 2 from this directory (1 global) ·
  settings: this directory + global`, and every `Setting` line says where
  its value comes from.

`AgentConfigStore` writes go through the existing `modify(at:)` (lock,
0600 temp + rename), so a repl `/config --global` and a `nawa config
--global` in another terminal can't lose each other's change.

### 4.3 The `model` setting

`LoopSettings` (`AgentCore`) gains one field, `model` (`"model"`), so it
is settable the same way as `effort` and reachable by `nawa config set
model …`:

- `LoopOptions` does **not** apply it: the model belongs to the loop, not
  to an option, and `LoopOptions.applying` has no loop to set it on. The
  repl (and `WakuCompatibility`'s one-shot, which already takes `--model`)
  reads `settings.loop.model` and sets `loop.model` in
  `AgentCLI.repl`'s `makeLoop` — so `/clear` picks it up — and again in
  the existing `/config` hook next to the options it already re-applies,
  nil meaning "the provider's". `AgentLoop(restoring:)` keeps the
  journalled model.
- `AgentCLI.defaultLoopOptions` is untouched, so `serve`/`acp` don't
  silently start pinning a model: ACP clients keep choosing it with
  `session/set_model`.

### 4.4 `/model` in the repl

A new `SlashCommand` case, next to `.effort`:

| word | does |
|---|---|
| `/model` | lists the provider's models, current one marked |
| `/model <id>` | `/config set model <id>`, applied to the running loop at once |
| `/model default` | `/config unset model`: back to the provider's model |

The listing needs the network, and `SlashCommand.perform` is synchronous.
So the repl fetches once **in the background** when the conversation
starts (`Task { await cachedModels.fetch() }`, a `Mutex<[String]>` filled
from `gateway.listModels()`), and `/model` prints what is there:

- fetched → the ids, `* ` on the active one;
- still fetching → `asking anthropic for its models; /model again in a
  moment`;
- failed → `could not list models: <error>` and the current model.

`ChatSession` (`AgentTUI`) gains two hooks beside `configure`:

```swift
/// Model ids the provider advertises, for `/model`; empty until fetched.
public var models: @Sendable () -> [String]
/// Switches the session's model; nil = the provider's own choice.
public var selectModel: (@Sendable (String?) -> String)?
```

`selectModel` in `AgentCLI.repl` saves the setting (so it survives
`/clear` and a new session in that directory), sets
`loop.withLock { $0 }.model = id`, and returns the one note line the UIs
commit:

```
· model: claude-sonnet-4-5 · effort: high   (was claude-haiku-4-5)
```

`/effort` gets the same note line: it already runs `/config` and is
applied at once, it just doesn't say what it changed to. The hook it
already uses is the one that gains `loop.model = …` (§4.3), so the note is
built after the change and reads the new value back.

The header (`SessionHeader`) is committed to scrollback once at startup
and is not redrawn; this note is what tells the user what is running now.
The status line under the prompt box can carry model and effort for the
rest of the session: which of the two goes there is a layout question for
step 4, and the note is the thing that must work either way.

Mid-run, `/model` behaves like `/config` today: `AgentLoop.model` is read
at each model call, so the next turn uses the new model; the reply in
flight keeps its model.

### 4.5 Where the model id is read

`AgentLoop.askModel` sends `request.model = model` (was nil), and the
gateway resolves `requested → provider.model → discovery` as today. So
`/model default` (nil) reproduces exactly today's behaviour, and a pinned
id overrides the provider's configured one.

## 5. Security

- No new file: the global layer lives in the same 0600 file, written by
  the same `save`/`modify` path (0600 temp, rename, `flock`).
- `--global` changes affect every directory. Confirmations say so, and
  the repl's note line names the layer.
- A project can no longer "borrow" a key by accident *silently*: it can,
  by design (provider same name, no key) — the `nawa config list` line
  names the source so it is visible.
- `/model <id>` writes the id to logs/journals (`model_changed`), never a
  key.
- Nothing here lets a directory reach a provider the global layer didn't
  already expose, and `NAWA_GATEWAY_URL` still beats both layers.

## 6. Testing

- `AgentConfigStoreTests`: global layer round trip; `decodeIfPresent`
  for old files; `resolvedSettings` (directory wins per field, global
  fills the rest); `gatewayConfig(for:)` — global used when the directory
  has none, directory replaces it when it has any, key inheritance by
  provider name.
- `SettingsTests`: `(global)` / `(saved)` / `(from NAWA_X)` in `report`
  and `describe`; `--global set` writes `globalSettings` and leaves
  `settings` alone; `resolved` precedence env → directory → global.
- `CLITests`: `nawa config --global set effort high` then
  `AgentCLI.gatewayConfig(directory:)` in a bare directory uses the global
  providers; a directory with its own providers ignores them.
- `AgentTUITests`: `/model` parses (`/model`, `/model X`, `/model
  default`), no hook → a warning like `/config`, help lists it;
  `/effort` still maps to `/config`.
- `ReplTests`: `selectModel("x")` sets the running loop's model, saves
  `model` for the directory, and notes it; `nil` clears it.
- `LoopSettingsContractTests`: `model` is in the documented JSON keys.

## 7. Plan

1. `AgentConfigStore`: `global` + `globalSettings`, `resolvedSettings`,
   layered `gatewayConfig(for:)`, key inheritance. Green: store tests.
2. `Settings.resolved` + `describe`/`report` and `AgentCLI.gatewayConfig`
   use the layers. Green: settings and CLI tests.
3. `ConfigScope` (`--global`) through `Settings.command`, `ConfigCommand`
   (`add`/`use`/`remove`/`list` too) and the repl's `/config`. Green.
4. `LoopSettings.model`, set on the repl's loop; `/model` command, the
   two `ChatSession` hooks, the background model fetch, the note line.
   Green.
5. `AGENTS.md` (Settings, Model/provider configuration, Refusals→model
   notes, the repl's commands), `proposals/README.md` index.

## 8. Open questions

1. **Does `/model <id>` persist for the directory, or only for the
   session?** Proposed: persist (symmetry with `/effort`), with `/model
   default` to undo. A session-only switch would need as `--session` flag
   or a second command.
2. **Key inheritance by provider name** (§4.1): worth the sharp edge, or
   should a directory provider be complete and the directory layer simply
   replace the global one?
3. **Should `nawa config add` default to global** when a global layer
   already exists? Proposed: no — always "this directory" unless
   `--global`.
4. **Do `acp`/`serve` see the global layer too?** Proposed: yes, they
   read the same config; only interactive model/effort switching is
   repl-only. The alternative (repl-only layering) makes a global key
   work in the repl and not in an editor, which is worse.
