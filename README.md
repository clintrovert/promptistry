# Promptistry

A macOS menu bar clipper for terminal AI prompts. Every prompt you type into
Claude Code, Codex, Grok, Kimi, or Gemini CLI is captured automatically from
the tools' own session logs, deduplicated, scrubbed of secrets, stored
encrypted, and made searchable one hotkey away — like a clipboard manager,
but for prompts you already wrote.

## How it works

Each agent CLI already logs your prompts to disk. Promptistry watches those
logs with FSEvents and tails only new bytes:

| Tool | Source | Status |
|---|---|---|
| Claude Code | `~/.claude/history.jsonl` + project transcripts | verified |
| Codex | `~/.codex/sessions/**/rollout-*.jsonl` | verified |
| Grok | `~/.grok/sessions/**/updates.jsonl` (ACP `user_message_chunk`) | source-derived |
| Kimi Code | `~/.kimi-code/sessions/**/wire.jsonl` (`turn.prompt`/`turn.steer`) | source-derived |
| Gemini CLI | `~/.gemini/tmp/*/chats/session-*.jsonl` | source-derived |
| OpenCode | `~/.local/share/opencode/opencode.db` (SQLite) | verified |
| Qwen Code | `~/.qwen/tmp/*/chats/*.jsonl` | source-derived |
| Copilot CLI | `~/.copilot/session-store.db` (SQLite) | source-derived |
| aider | `<project>/.aider.chat.history.md` (see below) | source-derived |

"Source-derived" adapters were built by reading the tool's actual source
(not docs, which were stale for two of them) but haven't been exercised
against real logs yet — the first time you use that tool, run
`promptistry doctor` to confirm capture, and `promptistry probe <logfile>` if
the format drifted.

Adapters come in four source formats: `jsonl` (tailed by byte offset),
`json` (whole-document), `lines` (plain text, a regex captures the
prompt — how aider's markdown history is read), and `sqlite` — a
read-only SELECT against the tool's own database with an incremental
cursor (timestamp or monotonic id), which is how OpenCode and Copilot
CLI are captured. Newer harnesses are trending toward SQLite stores, so
new tools often need only a manifest with a query, not code.

**aider** keeps its history per-project (`.aider.chat.history.md` in
each repo), so there is no central root to watch. Point the adapter at
the directory containing your projects: set `$AIDER_PROJECTS`, or edit
`roots` in `~/.promptistry/manifests/aider.json` (e.g. `"~/code"`).
Until then the adapter stays dormant.

**Amp** and **Cursor CLI** are researched but not yet shipped: both
require a logged-in session before they write anything capturable.
Amp's threads are cloud-side (`~/.local/share/amp` holds only a device
id pre-login). Cursor CLI writes `~/.cursor/chats/<md5-cwd>/<uuid>/
store.db`, but its `blobs` table holds protobuf-encoded conversation
state that needs a real sample to decode — log in, run one prompt, and
open an issue (or a PR) with the schema.

Machine-generated "user" messages (Codex approval assessments, Grok
agent-authored messages, Kimi non-user origins, OpenCode subagent
sessions, Claude Code skill expansions and sidechains) are filtered by per-manifest exclude rules.

## Privacy

- **Redaction on ingest**: API keys (`sk-*`, `ghp_*`, AWS, Slack), JWTs,
  bearer tokens, private key blocks, and `SECRET=`-style env lines are
  replaced with `«redacted:type»` *before* storage. The raw text is never
  persisted.
- **Encrypted at rest**: the SQLite database (with FTS5 search) lives in
  memory and is persisted as a single AES-256-GCM blob at
  `~/.promptistry/store.enc`. The key lives in your login Keychain.
  Plaintext never touches disk.
- **Denylist**: add glob patterns to `denylist` in `~/.promptistry/config.json`
  (e.g. `"/Users/you/secret-project**"`) and prompts from those projects are
  never indexed.
- Prompts only — assistant responses are not captured.

## Use

- **Menu bar**: click the icon or press **⌘⇧P**. Type to fuzzy-search, ↑↓ to
  navigate, **⏎ copies** to the clipboard, esc closes. Filter chips per tool.
- First launch will ask for Keychain access — click **Always Allow**.

CLI:

```
promptistry backfill      # import existing history (asks per tool)
promptistry scan          # one-shot incremental ingest
promptistry search <q> [--tool id] [--copy]
promptistry export [--tool id] > prompts.json
promptistry probe <file>  # analyze an unknown log, draft a manifest
promptistry doctor        # adapter status + drift warnings
promptistry install-agent # background scan every 5 min without the app
```

The app is the primary daemon (live FSEvents capture). The CLI takes the
same single-writer lock for writes; reads work anytime.

## Adding a tool

Drop a JSON manifest in `~/.promptistry/manifests/` — no rebuild. See
`Manifests/*.json` for the schema: `roots` (env-var aware), `glob`,
`match` (dotted-path equality), `text` (string or parts array),
`timestamp`, `sessionFromPath`, `exclude` rules. `promptistry probe` drafts
one from a sample log.

## Build

Plain SwiftPM, zero dependencies, no Xcode required (Command Line Tools
are enough — tests are a plain executable because XCTest doesn't ship
with CLT):

```
swift run ptests        # test suite
Scripts/bundle.sh        # dist/Promptistry.app + dist/bin/promptistry
Scripts/bundle.sh --install   # → /Applications + ~/.local/bin
```

Known limits: ad-hoc code signature (local use; right-click → Open on
first launch if Gatekeeper objects). Store re-encrypts fully on flush
(debounced 2s) — fine to ~250 MB of prompts, which is a lot of prompts.
