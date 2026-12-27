# Codex Parity

This is the feature-by-feature status against the Codex app and Codex CLI
surface. “Implemented” means the behavior exists in Talos and is not a
placeholder. “Partial” means a real implementation exists with a narrower
scope. “Not yet” is deliberately not exposed as a working control.

## Replacement readiness

The [validation report](apps/macos/Validation.md) covers the current build.
Several differences still affect a daily switch.

| Reference workflow | Talos coverage |
| --- | --- |
| [Codex parallel worktrees](https://learn.chatgpt.com/docs/environments/git-worktrees) | `/implement-parallel` starts two or three editing tasks from committed HEAD. Each gets a worktree with file tools. Agent chats run concurrently in separate workspaces. Overlapping roots wait for the other run to finish. |
| [Codex project instructions](https://developers.openai.com/codex/guides/agents-md) | Personal and workspace overrides plus nested guides on reads and listings. Discovery stops at the selected workspace. |
| [Claude Code subagents](https://code.claude.com/docs/en/sub-agents) | Named read-only specialists with tool lists, instructions, cancellation, fan-out and personal model overrides. Editing tasks use the worktree workflow. |
| [Claude Code checkpointing](https://code.claude.com/docs/en/checkpointing) | Conversation rewind and multi-file undo for up to ten tracked edit turns. Shell commands, external tools, and unsupported patches are outside the snapshot history. |

## Implemented

| Area | Talos |
| --- | --- |
| Model selection | Local Ollama models plus OpenCode Go, OpenAI, Anthropic, Gemini |
| Provider setup | Compact provider list, one editor sheet, editable base URL/model/discovery, Keychain keys, OpenCode subscription import |
| OpenCode Go | OAuth access imported from the local OpenCode CLI; live model metadata drives model list, context, vision, and reasoning effort for 30 models routed over chat-completions, Responses, and Anthropic Messages |
| Reasoning effort | Only options reported or supported by the selected model |
| Response speed | Fast / Balanced / Thorough output budgets |
| Chat | Streaming, stop, per-message model labels, copy, retry, edit-and-resend |
| Message queue | Edit, remove, clear and automatically send queued follow-ups. `/steer` redirects the same run before its next action. Interrupted corrections require manual delivery. |
| Attachments | Bounded UTF-8 snapshots, file picker, file/image chips, inline image previews, native image blocks sent to vision models |
| Projects | Project switcher, recent projects, project-scoped tasks |
| File browser | Lazy project tree, text/image preview, open/reveal, new file |
| Git review | Branch/status, changed files, colored diff, stage all, commit and read-only model reviews scoped to tracked changes, staged changes, a base branch or a commit |
| Git worktrees | Create, list, switch, merge, and clean up worktrees from a manager panel, `/worktree`, `/worktrees`, `/merge`, or Settings prefix; merges require a clean tree and roll back on conflict |
| Documents | `create_document` for md, txt, html, csv, json, rtf, docx |
| Shell | Sandboxed zsh commands under workspace root |
| Files | Line ranges, UTF-8 byte continuations, write, Git-aware directory listing, text and semantic search, and previewed undo across multiple tracked turns |
| Patches | Unified diff through `git apply` |
| Computer use | Screenshot, frontmost app, windows, click, type, keys, scroll, activate app, open URL |
| Browser CDP | `browser_cdp` talks to Chrome's DevTools Protocol for status, page read with selectors, navigation, JavaScript evaluation, click by selector/text, typing, and PNG screenshots; endpoint configurable, mutating actions approval-gated |
| Browser extension | Packaged Manifest V3 extension plus a native messaging host; saves page or selection context and opens Talos; installer pins the extension ID and registers the host. Verified loaded in Chrome for Testing with popup ping, native page save, and the “Save page context for Talos” context menu |
| Browser | Safari/Chrome accessibility page reading, indexed click/type, navigation, back/forward/reload, screenshot OCR; verified live against Safari and example.com |
| Web | Fetch and search, gated by network setting |
| Plan | Read-only `/plan`, editable Agent mode, `ask_user` clarification and `update_plan` with inspector progress |
| Image viewing | `view_image` and automatic tool-result previews |
| Approvals | On-request or never, Allow Once, Always Allow for This Task. File writes show the proposed contents. Reconnecting MCP invalidates earlier MCP approvals. |
| Sandbox | Read-only, workspace-write, full access via `sandbox-exec` |
| Network | Denied by default in sandbox; explicit toggle |
| Context | Capability/model/override window, live usage meter, exact tokenizer counts for supported families |
| Compaction | Automatic threshold + `/compact`, same-model summarization |
| Usage | Reported provider tokens, exact cl100k/o200k BPE fallback for supported OpenAI/OpenCode GPT families, character estimate elsewhere, 12-week heatmap, per-model totals |
| Slash commands | `/plan`, `/agent`, `/chat`, `/goal`, `/goal-run`, `/new`, `/clear`, `/compact`, `/stop`, `/retry`, `/rewind`, `/undo-turn`, `/undo-edit`, `/undo-patch`, `/fork`, `/branch`, `/archive`, `/rename`, `/model`, `/queue`, `/steer`, `/context`, `/status`, `/usage`, `/cost`, `/diff`, `/review`, `/code-review`, `/security-review`, `/export`, `/doctor`, `/init`, `/instructions`, `/memory`, `/resume`, `/permissions`, `/config`, `/providers`, `/models`, `/skills`, `/skill`, `/plugins`, `/profiles`, `/policy`, `/hooks`, `/mcp`, `/remote`, `/browser`, `/worktree`, `/worktrees`, `/merge`, `/agents`, `/subagent`, `/fanout`, `/implement-parallel`, `/todos`, `/help` |
| Subagents | `subagent` tool and `/subagent` run a read-only child task in a fresh context and return a report with tool trace; read-only enforcement blocks writes and shell |
| Nested subagents | Children can delegate again while under an explicit depth limit of 2 (parent → child → grandchild); deeper calls are blocked, every level keeps its own read-only context, and nested delegation is only advertised while allowed |
| Fan-out | `fanout` tool and `/fanout` run multiple isolated read-only tasks concurrently with a configurable cap, up to 32 tasks, independent failures, and one bounded report per task |
| Auto-review | A read-only reviewer runs against the pending tool call, arguments, and working tree diff before an approval prompt; the sheet shows verdict, risk, reasons, and reviewer model |
| Hooks | Typed `session_start`, `session_end`, `user_prompt_submit`, `pre_tool_use`, and `post_tool_use` hooks with JSON/env payloads, tool matchers, block decisions, additional context, timeouts, activity log, and per-hook trust confirmation |
| Profiles | Named profiles switch provider, model, reasoning, sandbox, approval, network, speed, and tool toggles; persisted with the active profile shown in status |
| Managed policy | Loads MDM/managed preferences (AnyUser/CurrentHost), an Ed25519-signed envelope, or a local policy; managed preferences override the file field by field and accept wrapped or flat keys; locks provider, model, reasoning, sandbox, approval, network, tool toggles, hook list, and MCP server list; read-only Policy pane with source, signature status, and locked values |
| Skills | Personal, plugin and workspace `SKILL.md`, project `.claude/commands/*.md`, manual `/skill` invocation, literal `$ARGUMENTS`, independent user/model visibility and `read_skill` |
| Plugins | Local `plugin.json` bundles; skills are verified, declared stdio MCP servers are supported experimentally |
| Plugin marketplace | Local JSON catalogs plus signed remote catalogs over HTTPS/localhost; Ed25519 envelope verification, SHA-256 zip downloads, plugin dependency resolution with cycle/missing checks, install/update/remove, numeric version ordering, a persisted installed registry, safe plugin IDs, and dependency-aware uninstall guards |
| MCP | Real stdio and Streamable HTTP MCP client: initialize, tools/list, tools/call, resources/list, resources/templates/list, resources/read, enable/disable, elicitation forms, OAuth discovery + dynamic registration + PKCE + refresh |
| MCP sampling | `sampling/createMessage` is bridged to the active model with an approval sheet showing the server, prompt, system prompt, token/temperature limits, and image count; per-server session approval is supported |
| MCP apps | Tool `_meta.ui.resourceUri` and `_meta.ui/resourceUri` are read, `resources/read` fetches text or base64 HTML, and a sandboxed WKWebView renders it with a scoped `window.talos.callTool` bridge to the owning server |
| MCP resources | Standalone `resources/list` and `resources/templates/list` discovery with a read-only browser in MCP settings; the reader shows text, images from base64 blobs, MIME type, byte count, copy, and per-resource reload |
| Connectors | Any stdio MCP server, including connector-style servers |
| Phone control | Token-protected local page, QR, send/stop/compact/status |
| Sessions | Persisted history with backwards-compatible decoding, archive, fork, rename, retry |
| Appearance | System/light/dark, transcript font size, bronze brand tint |
| Notifications | Completion sound and optional macOS notification |
| Permissions | Accessibility and Screen Recording status plus request buttons |
| Branding | New graphite/bronze Talos icon, in-app mark, About page |
| Settings | Native sidebar Settings window with General, Projects, Models, Providers, Tools, Skills, Plugins, MCP, Remote, Appearance, Usage, Advanced, About |

## Partial

| Area | Current scope |
| --- | --- |
| Function calling | Native file, question and plan schemas on supported endpoints. Recent results can be paired with calls on Ollama, OpenAI Chat and Anthropic. Text fallback for unsupported formats and older history. Other actions use fenced JSON. |
| MCP | stdio and Streamable HTTP; elicitation, OAuth, sampling, standalone resource browsing, and tool-linked MCP apps are implemented; app launch remains tool-linked |
| Project imports | Scalar command metadata and simple inherited-model, read-only Markdown specialists. Arbitrary YAML, scripts and full agent configuration are unsupported. |
| Plugins | Local skill bundles and signed remote catalogs with installation UI. Plugin MCP is experimental. |
| OpenCode Go | all advertised models with a chat-completions, Responses, or Anthropic Messages endpoint are routed; other transports are filtered out |
| Computer use | Native CGEvent/AppKit actions, accessibility/OCR, optional Chrome CDP and a context-saving extension. Desktop control depends on macOS grants. |
| Images | attachments and tool screenshots are sent as native image blocks to models identified as vision-capable |
| Vision override | Per-model Automatic / Send images and PDF pages / Text only override persisted by provider and model; drives native image payloads even when metadata reports no vision. Verified with an uncatalogued local model receiving one image plus one rendered PDF page, and no images when disabled |
| Provider token counting | Exact Anthropic `count_tokens`, Gemini `countTokens`, and Ollama `prompt_eval` context counts when no attachments are present; cached by a context fingerprint and preferred over local estimates. Anthropic and Ollama verified against live provider results; Gemini verified against its countTokens protocol fixture |
| PDF input | PDF attachments are text-extracted for every model and rendered page-by-page for vision models (8 pages, 16-image cap); image-only PDFs work through page rendering |
| Reasoning | provider-specific options only where the transport exposes them |
| Usage | provider-reported where available, otherwise clearly marked estimated |
| Sandbox | shell/file enforcement via `sandbox-exec`; no managed network proxy/domain allowlist |
| Remote | In-app local-network page with token authentication |
| Menu bar | NSStatusItem quick panel with live ready/working/error status, model menu, context and queue state, New Task, Stop while running, Open Talos, Settings, and Quit |
| Voice input | macOS Speech + AVAudioEngine live dictation with on-device preference, composer mic control, partial-transcript merging, permission status/request UI, and a 15s authorization timeout. Verified with a generated AIFF through file transcription and live microphone capture, including a recognized transcript in the composer |
| Memory and goals | Persistent local memories and active goals injected into every system prompt; enabled/disabled state, goal status, add/edit/delete UI, `/memory`, and model-facing `remember` and `update_goal` tools |
| Message lineage | Persisted `parentID`, `revisionOf`, and `retryOf` links; edit-and-resend, retry any selected assistant message, and fork from any message into a new session with `forkedFromSessionID` and `forkedFromMessageID`; context-menu actions |
| Chronicle | Opt-in local activity history and rule-based ambient suggestions for repeated failures, completed runs, and working-tree changes; dedupe/cooldown, three-active cap, persisted dismiss/act state, composer banner, and Settings history/suggestion UI |
| Sessions | persist, archive, fork, rename, retry; `/resume` searches unarchived chats by title, project path and transcript |

## Not yet

The [current validation report](apps/macos/Validation.md) tracks the live
desktop, long-running goal, and integration checks still needed.

Talos is intentionally a local-first macOS app. Hosted cloud agents, an
embedded editor/debugger, team/SSO/billing infrastructure, cloud sync, and
Windows/Linux/Android are out of scope by decision, not missing work. See
[`PARITY_MATRIX.md`](PARITY_MATRIX.md) for the full audit.


The remaining list is intentionally explicit. Talos labels unimplemented tools
as unavailable instead of showing non-working controls.
