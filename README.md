# Talos

Talos is a Mac app for working with local and hosted language models. I wanted to be able to ask the same question of a model on my Mac and one running elsewhere, then look back through the chat and know which one wrote each reply.

You can run a model locally with Ollama or connect OpenAI, Anthropic, Gemini or OpenCode Go. If you just want to see how two answers compare, the worksheet below runs in a browser without an API key.

[Build on macOS](#build) · [Projects and tools](#projects-and-tools) · [Codex feature guide](CODEX_PARITY.md) · [Privacy](#privacy)

## Compare two models

Would you pick the same answer if you couldn’t see the model names?

[Download the comparison worksheet](https://github.com/james8464/Talos/raw/refs/heads/main/comparison.html) and open it on your Mac. Try **Revenue growth**, **Debugging Python** or **Project planning**. Each question has two sample replies, a worked answer and three checks. No key or installation needed.

1. Start with **Try sample answers**. For your own comparison, paste the same prompt into two fresh Talos tasks with tools off. Copy each reply and its model label into the worksheet. Hosted requests go to your provider and may cost money.
2. Choose **Hide labels and shuffle**. Mark each check before revealing which model wrote which answer. In the growth example, a model can get the percentage right and still miss why the original figure was wrong.
3. **Save results** downloads a JSON file for that question. It includes the model labels and scores. Replies and notes are optional. Changing questions keeps your progress until you reload.

The [worksheet](comparison.html) runs offline. To check its scoring and export behaviour, run `node --test tools/comparison.test.mjs`. One question tells you how two answers held up on that task. Try more than one before choosing a model.

<details>
<summary>Full list of models, tools and integrations</summary>

- Local models through Ollama, plus OpenCode Go, OpenAI, Anthropic, and Google Gemini
- OpenCode Go subscription import from the local OpenCode login, with live
  context, vision, and reasoning metadata; chat-completions, Responses, and
  Anthropic Messages models are all routed
- Model controls beside the composer: model, only the reasoning options the
  model actually exposes, response speed, provider state
- Optional two-finger trackpad gestures for task navigation, Quick Switch, and
  the inspector, with persisted mappings and an Option-key gate
- A customizable task-first macOS interface: group tasks by date, project, or
  none; toggle previews and message counts; a ⌘K quick switcher for
  tasks and commands, searchable Settings, a guided welcome screen, a live plan
  strip, an inspector with semantic-index status, a focused composer with image
  and PDF attachment thumbnails, live context and a working status bar, and
  tool results as compact cards
- Keyboard navigation in Quick Switch (↑/↓, Return, Escape), task-specific
  in-window drafts and attachments, editable queued messages, and fenced code
  blocks with Copy Code
- Transcript scrolling that pauses follow mode while you read earlier messages,
  with Jump to Latest to resume; inspector visibility is remembered
- Project switcher, project-scoped tasks, a file browser with previews, a
  Git changes panel with colored diffs, staging, and commit, plus a worktree
  manager that creates, switches, merges, and cleans up task branches
- Tools that work with every model: shell, a persistent PTY-backed terminal,
  file read/write, patch, file search,
  document creation, web fetch/search, task plan, computer use, and browser
  control (page reading, indexed actions, navigation, and screenshot OCR),
  plus Chrome DevTools Protocol control with DOM selectors and JavaScript
- On-device semantic code search (`search_codebase`) using Apple word
  embeddings plus lexical ranking and a persisted per-file vector cache; see
  [`SEMANTIC_INDEX.md`](SEMANTIC_INDEX.md) for data flow, privacy, cache path,
  performance, limits, and the 20-query evaluation
- Swift Charts usage visualization with labeled axes, an average line, and
  peak/average summaries
- Recent documents with File > Open Recent and a browser that persists files
  you attach, preview, or open
- Language-server diagnostics, symbols, quick fixes and refactors, and
  formatting through `sourcekit-lsp`, `clangd`, and other installed servers,
  exposed to every model and in the Changes panel
- Delegated read-only subagents that work in a fresh context and return a
  report with the files and facts they found, including nested delegation to
  a bounded depth with isolated contexts
- Parallel fan-out across isolated read-only tasks with a concurrency cap and
  per-task reports
- Automatic read-only review of high-impact tool calls, shown in the approval
  sheet with a verdict, risk, and concrete reasons
- Persistent memories and goals that are injected into every task, with a
  local editor and model-facing `remember` and `update_goal` tools
- Opt-in Chronicle history and dismissible ambient suggestions based on local
  activity, with no server dependency
- Named config profiles that switch model, reasoning, sandbox, approvals, and tools
- Managed policies from MDM preferences, signed envelopes, or local files that
  lock model, safety, hooks, and MCP settings
- Event hooks for prompts, tools, and sessions, with command output, blocking,
  added context, and explicit trust confirmation
- Audit log export as JSON with sessions, token usage, policy, and hook
  activity, from Settings → Usage
- Multiple windows with File > New Window (⇧⌘N), plus undo and redo for task
  deletion through the standard window UndoManager
- Approval prompts with a parsed multi-file patch preview before edits are
  applied, per-task “always allow”, sandbox modes, network control
- Message queueing while a response is streaming, attachments, inline
  image/file previews, native image input for vision models, PDF input through
  extracted text plus rendered pages, and a per-model vision override for
  uncatalogued models
- Context-window accounting with exact cl100k/o200k tokenizers for supported
  OpenAI models plus Anthropic, Gemini, and Ollama provider counters,
  automatic and manual conversation compaction
- Token usage history with a 12-week heatmap and per-model totals
- Slash commands including `/new`, `/clear`, `/compact`, `/stop`, `/retry`,
  `/fork`, `/branch`, `/archive`, `/rename`, `/model`, `/queue`, `/steer`, `/context`, `/status`,
  `/usage`, `/cost`, `/diff`, `/review`, `/security-review`, `/rewind`,
  `/export`, `/doctor`, `/init`, `/memory`, `/resume`, `/permissions`,
  `/providers`, `/models`, `/skills`, `/skill`, `/plugins`, `/profiles`, `/hooks`,
  `/mcp`, `/remote`, `/browser`, `/worktree`, `/worktrees`, `/merge`, `/subagent`, `/fanout`,
  `/todos`, `/help`
- A plugin marketplace with local or signed remote catalogs, dependency
  resolution, verified downloads, and install/update/remove flows
- Skills, plugin bundles, stdio and HTTP MCP servers, including OAuth sign-in,
  interactive elicitation forms, approved model sampling, a read-only resource
  browser with templates, and sandboxed HTML MCP apps that can call their own
  server's tools
- An optional [Chrome extension](apps/macos/Extension/talos-browser/README.md)
  and bundled helper. Use **Settings → Tools → Set Up Chrome Extension…**,
  then **File → Insert Saved Browser Text…** to review text before adding it
  to a draft
- A menu-bar quick panel for status, model switching, new tasks, stop, and
  opening the main window
- Composer dictation through macOS Speech and AVAudioEngine, with on-device
  preference, permission handling, and verified live microphone transcription
- Local phone control with a token-protected web page and QR code
- Session persistence with archive, fork, rename, retry, and edit-and-resend
- Persisted message lineage with retry, edit, and fork for any selected message
- Notifications, appearance controls, and a native sidebar Settings window

</details>

## Build

Requirements: macOS 14+, Xcode 26+, and [Ollama](https://ollama.com) for local
models.

```sh
make run
```

The Xcode project is checked in, so `open apps/macos/Talos.xcodeproj` also works.
After changing `apps/macos/project.yml`, run `make project`.
Set `XCODE_JOBS=3` on a busy Mac to limit simultaneous compilation jobs.

Run `make check` for the build, localization checks, XCTest suite, agent smoke
test, browser and phone checks, and held-out search evaluation. This requires
Xcode, Python 3 and Node.js 20 or newer. `make agent-smoke` runs the built Debug
app’s chat model against a scripted loopback server in a temporary home. It
requires Xcode’s Debug dylib. No provider account is needed.

`make browser-bridge-test` exercises the extension, native messaging host
and phone controls. The installer runs under a temporary home. Chrome APIs,
the phone DOM and the app launch command are simulated. XCTest also connects
to a real loopback listener.

`make coverage` instruments a separate Debug build. It combines production
Swift line hits from XCTest, the agent driver and the native messaging host
without counting shared files twice. See `apps/macos/.build/qa/coverage/lines.tsv`
for each file's hit count, mapped line count and missed lines. The opt-in
`make coverage-live` also runs the native workflows, foreground French UI and
disposable desktop editor. It writes `lines-live.tsv` in the same directory.
If an app takes focus, the last completed interactive suite is saved in
`lines-partial.tsv` when available. The full report still requires a successful
run. The reports exclude live model runs. Use `make coverage-build` to compile
the instrumented targets separately.

`make workflow-smoke` runs the native workflows on their own. The driver
navigates all settings sections, saves and edits profiles, manages memories,
checks approval and recovery controls, and stages and unstages a change in
a temporary Git repository. It reads and presses controls in its own hidden
window without sending global keyboard or mouse events.

On a Mac with Accessibility access, `make localization-surfaces` checks
the French main window and 11 additional views in isolated Debug app instances.
It runs in the background without keyboard or mouse input. The broader
`make localization-eval` also navigates menus, Git panels and Settings, and requires
the fixture to have keyboard focus.

`make desktop-live` briefly activates a disposable AppKit editor and sends
keyboard events to its process. It checks focus, cancellation, delayed
paste, clipboard restoration and coordinate conversion using a private
pasteboard and an image rendered by the editor. It also reads a simulated
web area in that editor, checks stale snapshots, and tries text recognition
on the rendered image. A recognition timeout and a successful transcription
are reported separately. It needs Accessibility access.

`make agent-stress` runs 200 scripted turns in overlapping pairs of chats,
then verifies recovery in a new process. `make agent-live` uses an existing
local Ollama installation and `qwen3.5:2b-q4_K_M`. It checks whether the model
can retrieve a random value through the file tool when given the call syntax.
Two live editing checks use a disposable Swift file and approve only writes
to that file. `make agent-guided` supplies the expected edit and tool format.
`make agent-edit` asks the model to work out the correction from instructions.
Both check the preserved random identifier, changed source and read-back,
then type-check the validated fixture with Swift and restore it via undo.

`make agent-capable` runs three independent live tasks with the installed
Ollama model `gemma4:12b`. Set `LIVE_MODEL` to select another installed
model. It tests an exact file read, a Swift fix, and a Swift fix using a
random increment from a second specification file. All three tasks run
even if one fails. The target fails if any task fails. The temporary
settings disable background token counting and request a five-second
model keep-alive to reduce competition for memory.

`make agent-workflows` checks staged review, planning, a manual project skill,
a question and answer, a temporary side chat, mid-run steering and goal verification. `make agent-transports`
streams the same kind of randomized task through the Chat Completions, Responses
and Messages interfaces exposed by local Ollama. Both use `LIVE_MODEL` and run
in isolated temporary homes. They do not authenticate to hosted model services.
`make agent-media` tests a vision model with random digits drawn into a PNG
and an image-only PDF. It also checks whether replacing either file prevents
the changed pixels from being replayed under the saved fingerprint.
Run `make agent-all LIVE_MODEL=gemma4:12b` to exercise all 16 cases serially,
including a chat-only JSON response checked against an exact field and string value.
The driver pins the compiled app library for the duration of the run.

For a longer test, `make agent-soak SOAK_SECONDS=3600` repeats complete stress
and recovery batches against a pinned build. It finishes the last batch and
stops on any error. Peak child memory includes compilation and helper processes.
This measures repeated relaunches. It does not measure a single process's memory
growth during a continuous conversation.

See the [100-task comparison guide](apps/macos/Tools/Benchmark/README.md)
for fixture design, local Talos and CLI commands, and scoring limitations.

In Settings → Providers → Local, **Check model** sends three synthetic prompts to
a loopback server. Talos checks exact replies, JSON and a file-read request
without executing the request. A passing model can be suggested in the picker.
You decide whether to switch. Results are temporary and specific to the endpoint
and model listing. Passing these checks cannot predict performance on larger tasks.

`make agent-title` runs separately on a Mac with an available Apple on-device
language model. It requires a nonempty chat title with all fallback providers
disabled. It does not require Ollama.

The live checks depend on model behavior and run separately from `make check`.
See the [validation report](apps/macos/Validation.md) for observed failures.

`make release-check` builds and verifies a universal, ad hoc signed app and
ZIP for local testing in `apps/macos/.build/Release`. On a Mac with Accessibility
access, `make release-smoke` also drives a disposable copy of the release app.
Follow the [distribution guide](apps/macos/Release.md) for Developer ID
signing, Apple notarization and the public release checks.

## Provider connections

An HTTP 401 from OpenCode Go removes the rejected credential from the
running session and hides its models from the picker. The saved Keychain
entry remains available for replacement or removal. In Settings → Providers,
replace the key or use a refreshed OpenCode login. A model list alone
does not establish that inference works.

## Choose how the model works

The composer saves a mode for each chat. You can change it from the menu
or start a request with a command. Finish the current run and empty its queue
before switching.

| Command | What the model can do |
| --- | --- |
| `/plan` | Inspect workspace files, search code, ask questions and propose steps. A batch containing any disallowed call stops before its first action. |
| `/agent` | Use enabled tools under the current approvals and sandbox. |
| `/chat` | Answer with text. Talos treats model tool blocks as text. |
| `/goal` or `/goal-run` | Start an Agent task with a larger step budget and completion checks. |
| `/resume [search]` | Search unarchived chats by title, project path or conversation text and reopen one. No model call is made. |

For example, use `/plan Find how retries work and suggest tests`. Review
the proposal. To proceed, send `/agent Implement the approved plan and run the tests`.
The mode restricts model actions. Your own explicit app commands and enabled
lifecycle hooks are separate. Hooks can run commands.

The model can pause with `ask_user`. Choose an option, type a custom answer
or select **Skip and pause**. The answer goes into the transcript and back to
the model. Never enter credentials. Answering does not approve another tool.

Ollama models that report tool support and the built-in OpenAI, Anthropic
and Gemini endpoints can receive native file, question and plan functions.
Plan updates require the plan tool to be enabled. Talos rejects a malformed
step list as a whole to preserve the existing plan. Other tools and
compatible custom endpoints can use fenced JSON. Both formats share the
same approval and execution checks. During a run, Talos pairs recent native
calls with their results on supported Ollama, OpenAI Chat and Anthropic
requests. It falls back to text for older calls, large arguments, limited
context and unsupported formats, including Anthropic extended thinking.
Hosted provider tests use fixtures. Check compatibility with your model.

<details>
<summary>Troubleshooting local models</summary>

## Local model reliability

The model writes the reply and chooses which tools to request. Talos runs
approved actions and reports their results. A smaller model may miss a step
or describe a change it never made. Check the tool results, diff and tests.

**Small model** appears in the model picker, composer and side chat when
Talos can identify a model with up to 8 billion parameters. The size is a
rule of thumb, not a benchmark. Talos prefers Ollama’s reported total size,
then its installed model catalog, then an explicit tag such as `4b` or
`350M`. It never infers a size from download bytes, quantization or “mini.”

The composer warning appears in Chat, Plan and Agent. Dismiss it or use
**Change model** to open the picker. Talos never changes the model for you.
Plan and Agent also report local tool support. An advertised capability
cannot guarantee that a particular call will succeed.

If a local model refuses an explicit file request or promises a pending
read without starting a tool, Talos can ask for a corrected call once
within the current step budget. A second text-only answer pauses the run.
Select a model and press **Continue** to resume. Talos keeps the original
approval settings and never changes providers automatically. Detection
covers common English phrasing and can miss other wording.

</details>

## Working across chats

- **⌥⌘S** or `/side` opens a temporary conversation. Use `/side <question>`
  to ask immediately. It starts without the main transcript. To share a limited
  snapshot, open it first and check **Include recent messages** before sending.
  Talos includes up to eight recent completed user and assistant messages
  within 8 KiB. It excludes tool results, attachments and command reports.
  The selected provider receives the question. Prompt hooks apply and usage
  counts toward totals. Closing or switching chats discards the side thread.
- **⌘F** finds text in the current transcript, including rendered replies,
  code and tool results. **⌘G** advances, **⌥⌘G** goes back and **Escape**
  closes search. **⌘K** or **⇧⌘P** opens Quick Switch.
- **⌥⌘A** moves to the next chat needing attention. **⇧⌘U** toggles unread
  state and **⇧Escape** clears indicators. Pending requests stay pending.
- **↑** in an empty composer recalls a prompt. **⌥⌘↑** and **⌥⌘↓** browse
  earlier text and return to the draft. Attachments stay as they are.
- **⌃⇧M** or `/reasoning` shows options supported by the selected model.
  The Help menu lists chat, project and text size shortcuts.

<details>
<summary>Running several chats, undoing changes and adding project context</summary>

## Concurrent chats and undo

Start an Agent run in one project, then switch to another project or Git
worktree and send a request. Each run retains its starting model, generation
settings, workspace and skills. The sidebar shows active chats. Stop affects
the selected chat. Approval prompts appear one at a time and show the
requesting chat and project path. When a connected MCP server reloads,
Talos drops remembered approvals for its tools and checks pending calls
against the connection that advertised them. Overlapping workspace roots cannot run
simultaneous Agent tasks. Chat-only conversations can run alongside them.

During a run, plain follow-ups and `/queue <message>` wait until completion.
Use `/steer <instruction>` for a text correction within the current run.
Talos finishes the current model request or tool, drops any unstarted actions
from that reply and checks prompt hooks before continuing. A pending correction
can be edited or removed. If the run stops before delivery, inspect the queue
and send it manually. A correction cannot cancel a side effect already in progress.

Use `/review` for tracked working changes, `/review --staged` for the index,
`/review --base main` for the diff from a merge base, or `/review --commit HEAD`
for one commit. `/code-review` and `/security-review` accept the same options.
The selected provider receives the scoped diff in an isolated, read-only
request. Review excludes untracked files. Use `/compact <focus>` to indicate
what should be preserved when summarizing older messages.

Use `/undo-turn` to preview the latest tracked set of native writes, text
patches and supported language-server edits. Review the paths before typing `/undo-turn confirm`. This restores
prior contents and permissions and removes unchanged files created by that
turn. To restore several tracked turns, preview with `/undo-turn 3` and
confirm with `/undo-turn 3 confirm`. The preview must still match the history
and count. A combined restore is limited to 32 paths and 1 MiB of snapshots.
Undo preserves the conversation. Use `/rewind` to remove the latest
conversation turn instead. Rewinding, editing or retrying older messages
discards prior undo checkpoints.

`/retry` looks for a model reply to the latest user message and skips command
notices. When a fork, rewind, edit or retry removes a plan update, Talos
restores the last retained successful update if it has a saved snapshot.
Snapshots hold up to 64 steps and 8 KiB of title text. If the needed
snapshot is unavailable, the stale plan is cleared.

Undo history is saved locally with the chat, including copies of earlier file
contents. It covers up to 10 turns and 4 MiB of snapshots per chat, 32 paths
and 1 MiB per turn, and 256 KiB per file. Unsupported native edits invalidate
the stack. The app checks every tracked path for conflicts before restoring.
Shell, document, external service and worktree edits need
separate review. Use Git to protect work outside these limits.

## Project instructions and attachments

In Agent mode, `/instructions` lists active guides. A personal
`AGENTS.override.md` or `AGENTS.md` in `~/Library/Application Support/Talos`
precedes the first nonempty workspace guide in this order — `AGENTS.override.md`,
`AGENTS.md`, `.talos/AGENTS.md`, `CLAUDE.md`, then `.claude/CLAUDE.md`.
Workspace instructions take priority within a shared 30,000-character budget.
File reads and directory listings
also return nested guides for the inspected path. Direct writes and shell
commands do not automatically discover nested guides.

**Attaching a text file shares its contents with the selected provider.**
Talos saves up to 32 KiB of UTF-8 text per message in local chat history at
send or queue time. A retry or fork keeps that snapshot. Remove secrets before
attaching files. Talos records content fingerprints for images and PDFs
at submission. The original files must remain available. Changed files,
symbolic links and media from older messages without fingerprints are
omitted from provider replay. Reattach the current file to share it again.
Limits are 10 MB per media file and up to 16 media files totaling 32 MB
per user message. A PDF can contribute up to eight rendered pages.
Queued messages wait for manual sending when their original model, endpoint or
workspace cannot be confirmed. Configure provider URLs at the final endpoint
because inference requests reject HTTP redirects.

</details>

## Projects and tools

**⌘P** searches filenames and paths. Use the arrow keys and Return to
preview a file, then **⌘Return** to add its quoted relative path to the
draft. Use the attachment picker to share the actual contents. Search skips
hidden items, symlinks, packages and selected dependency directories. It
doesn’t parse `.gitignore`. It visits up to 100,000 entries and lists the
best 100 matches.

Open **Changes** with **⇧⌘G**. Staged and unstaged versions of a file are
separate. Stage or unstage a file, or choose an individual hunk in an
eligible text diff. Review comments go into the draft for you to check
before sending. Talos won’t commit changes staged outside an open subfolder.

Use **Control + grave accent** or `/terminal` in Agent mode to open the
project shell. Commands run when you submit them, using the current shell,
sandbox and network settings. The model has a separate terminal. This panel
supports command output, Ctrl-L to clear it and **Interrupt** for a running
command. Closing the panel, changing chats or changing shell permissions
ends the session. Use a full terminal for interactive programs.


For small edits, `write_file` accepts `old_text` and replacement `content`.
The existing text must match exactly once in a workspace file up to 256 KiB.
Without `old_text`, the tool writes the entire file. The approval window
shows the target and the proposed contents. For a targeted replacement,
it also shows the exact text to match. A parallel implementation
task reports success only after a successful edit and a Git change on the
prepared worktree branch. Review the diff and run the relevant tests.

Open a folder from the folder menu in the toolbar. The project folder becomes
the workspace for shell commands, file edits, search, documents, and the file
browser. In a Git worktree, `list_files`, `search_files` and semantic search
exclude ignored untracked paths. Ignore rules affect discovery. A direct read
can still open an ignored file, subject to the workspace permissions. If a
long UTF-8 line exceeds the output budget, `read_file` returns a continuation
using `start_line` and a one-based `start_byte` within that line.

One-shot commands, background shells and interactive terminals share the same
filesystem and network policy. In read-only and workspace-write modes,
`sandbox-exec` restricts commands and denies network access unless enabled.
A policy change starts a fresh terminal on the next call. Already launched
background jobs retain their original policy. Native file edits check the
selected sandbox and workspace directly. Computer use requires macOS
Accessibility and Screen
Recording permissions.

## Long-running goals

In Agent mode, enter `/goal-run` followed by the outcome and how to verify it.
Use **Settings → Tools → Goal round limit** to choose 64, 256, 1,024 or
4,096 rounds. A round can include multiple tools. The default is 256.
Use **Pause goal** to stop at the current step. After pausing, **Continue**
resumes the work. **Goal → Edit goal** starts a revised objective in the same
conversation. **Clear goal** removes the checkpoint and keeps the transcript
and files. If a tool’s result is uncertain, inspect its effects first.

Increasing the limit can increase provider charges. The limit applies to
new goals and manual continuations. Automatic recovery keeps the original
limit and the number of rounds already used.

Talos checks the project folder identity, provider, model and server address
before automatically resuming. Older checkpoints without a saved destination
require manual continuation. Review the current project and provider before
continuing. If Talos stopped during a tool call, check what actually changed
before repeating the action.

Talos pauses after three identical cycles of file reads or searches. If
that happens, provide a new lead or a different verification step. Checking
a background job for completion is exempt.

## Skills, plugins, and MCP

- Skills live in `~/Library/Application Support/Talos/skills` and the current
  project's `.talos/skills`, `.agents/skills` and `.claude/skills` folders.
  Each skill is a folder with `SKILL.md`. Single Markdown commands directly in
  `.claude/commands` are also supported. Use `/skills` to list available names
  and `/skill "name with spaces" task` to invoke one. Task text replaces
  literal `$ARGUMENTS` or follows the instructions. Discovery never executes
  scripts. The scalar fields `user-invocable` and `disable-model-invocation`
  control visibility. This importer supports a subset of YAML front matter.
- Simple project specialists in `.claude/agents/*.md` inherit the active model
  and are limited to supported read-only tools.
- Plugins live in `~/Library/Application Support/Talos/plugins`. A `plugin.json`
  can bundle skills and declare stdio MCP servers; plugin-bundled MCP is still
  experimental.
- MCP servers are configured in Settings → MCP. Stdio and Streamable HTTP
  endpoints are supported. Their tools are exposed to every model as
  `mcp__server__tool`.

## Phone control

Enable it in Settings → Remote and scan the QR code from a phone on the same
network. The page can send prompts, stop the current turn, compact history, and
show project/model/context/queue state. The token in the URL is required for
every API call. Open `/remote` to see the link in Settings. The connection
uses HTTP. Use it only on a trusted network and rotate previously shared
tokens. Opening older chats removes Talos-generated control links from
their command messages. This cannot retract past exports or provider requests.

## Privacy

The optional Chrome extension keeps the latest capture in
`~/Library/Application Support/Talos/browser/page-context.json`. The popup
saves page text and the current selection. Choosing the context menu on a
selection excludes the surrounding page text. Both can store the page title
and full URL. The draft contains the hostname and the excerpt you reviewed.
Delete the JSON file to clear the capture. Existing drafts and sent messages
keep their own copies.

Local requests go only to the Ollama server configured in Settings. Hosted
requests use the selected provider or a personal specialist’s configured provider. Keys stay in the macOS Keychain. The
repository contains no credentials or prompt history.

## Read-only specialist agents

Use `/agents` to inspect configured specialists and `/subagent @test-review Check coverage` to select one. Add a JSON array to `.talos/agents.json` in the workspace. Ask Talos to delegate by name, for example “Have test-review inspect the test suite.” A model can select a specialist with `"agent":"test-review"` on a `subagent` call or an individual `fanout` task.

```json
[
  {
    "name": "test-review",
    "description": "Find missing regression tests",
    "instructions": "Inspect changed behavior and report untested cases with paths and line numbers.",
    "tools": ["list_files", "search_files", "read_file"]
  }
]
```

The tool list is required. Use `[]` for reasoning only. The other supported tools are `web_search` and `web_fetch`. Settings can further restrict access. Specialists cannot write, launch a shell, use MCP, or delegate. File tools check paths against the workspace. Specialists receive the delegated task and project guidance even with no tools.

Personal agents live in `~/Library/Application Support/Talos/agents.json` and take precedence over project entries with the same name. Only personal entries can specify both `provider` and `model`, for example `"provider":"local","model":"qwen3:8b-16k"`. Use an enabled model's exact ID and one of `local`, `openCode`, `openAI`, `anthropic`, or `gemini`. This authorizes sending delegated tasks, instructions and results to that configured endpoint, which can incur charges. Missing models fail the task. Omit both fields to inherit the parent's selection. Project entries requesting either field are ignored.

Use lowercase names of up to 40 letters, digits, underscores or hyphens, starting with a letter or digit. Each file accepts up to 16 profiles and 64 KiB. Keep descriptions on one line up to 160 characters and instructions within 8,000 characters. Avoid symlinks. The personal file must belong to you and cannot be writable by group or others.

## Development notes

[Feature coverage](CODEX_PARITY.md) · [Tool comparisons](PARITY_MATRIX.md) · [Mac interface](HIG_AUDIT.md) · [VoiceOver](VOICEOVER_AUDIT.md) · [Accessibility review](INCLUSION_AUDIT.md) · [English and French](LOCALIZATION.md)
