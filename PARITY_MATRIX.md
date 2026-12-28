# Cross-tool parity matrix

> For the December Codex desktop review, see [Codex feature coverage](CODEX_PARITY.md).
> Current measured evidence and limitations: [macOS validation](apps/macos/Validation.md).
> Checkmarks below describe implementation coverage, not proof of Codex equivalence
> or unattended multi-day reliability. The shipped app is macOS only.


Approximate audit of Talos against documented Codex, Claude Code, and Cursor
surfaces as of November 2026. Peer cells describe public/documented capability,
not exhaustive testing of those products.

Legend: ✅ supported · 🟡 partial, preview, or workflow-dependent · ❌ not offered/not implemented · ➖ out of scope by product decision.

**Scope.** Talos is a local-first macOS app that brings real tools to models
from any provider. It does not host its own cloud agents, embed an editor or
debugger, run a team/SSO/billing backend, sync through a Talos cloud, or target
Windows/Linux/Android. Those cells are marked ➖ by decision, not as pending
work.

| Surface | Codex | Claude Code | Cursor | Talos | Talos evidence / remaining gap |
| --- | --- | --- | --- | --- | --- |
| **Core agent** | | | | | |
| Local models | 🟡 | ❌ | 🟡 | ✅ | Ollama discovery, capabilities, vision, provider token counts |
| OpenAI / Anthropic / Gemini | ✅ | ✅ | ✅ | ✅ | Native clients, streaming usage, images, PDF |
| Subscription routing | ✅ | ✅ | ✅ | ✅ | OpenCode Go chat/Responses/Messages transports |
| Streaming output and cancel | ✅ | ✅ | ✅ | ✅ | SSE/NDJSON clients and per-chat Stop |
| Reasoning controls | ✅ | 🟡 | ✅ | ✅ | Capability-driven options; no fake levels |
| Exact token accounting | ✅ | ✅ | ✅ | ✅ | cl100k/o200k BPE plus Anthropic/Gemini/Ollama counters |
| Context meter and compaction | ✅ | ✅ | ✅ | ✅ | Live meter, auto/manual compaction |
| Session persistence and resume | ✅ | ✅ | ✅ | ✅ | JSON sessions, archive, fork, rename and searchable `/resume` |
| Retry/edit/fork individual messages | 🟡 | 🟡 | ✅ | ✅ | Persisted lineage, selected-message actions |
| Image and PDF input | ✅ | ✅ | ✅ | ✅ | Fingerprint-checked media replay and selectable PDF text extraction, plus rendered pages on vision models |
| Uncatalogued vision models | 🟡 | 🟡 | 🟡 | ✅ | Per-model vision override |
| **Editing and repo workflow** | | | | | |
| Shell and PTY-like commands | ✅ | ✅ | ✅ | ✅ | Sandboxed `shell` for one-shot commands plus a persistent PTY-backed `terminal` tool (`run`, `send`, `read`, `interrupt`, `close`) that keeps working directory, environment, and shell state across calls, reports exit codes, and returns partial output on timeout |
| File read/write/search/patch | ✅ | ✅ | ✅ | ✅ | Native tools, exact single-match text replacements and unified-diff apply |
| Approvals and sandbox | ✅ | ✅ | ✅ | ✅ | Approval policies, write previews, MCP connection checks, sandbox-exec, network gate |
| Git diff/stage/commit | ✅ | ✅ | ✅ | ✅ | Staged and unstaged diffs, file and hunk staging, draft comments and commit |
| Worktrees and branch lifecycle | ✅ | 🟡 | 🟡 | ✅ | Create, list, switch, merge, cleanup |
| PR creation and review comments | ✅ | 🟡 | ✅ | ✅ | GitHub service reads `origin`, uses the `gh` CLI token or `GITHUB_TOKEN`, and supports draft PR creation, open-PR lookup, inline review comments, and review submit from the Changes panel; verified against live GitHub and a mock API |
| LSP diagnostics and refactors | ❌ | ❌ | ✅ | ✅ | JSON-RPC client for `sourcekit-lsp`, `clangd`, and installed TypeScript/Python/Go/Rust/JSON servers: diagnostics, document symbols, code actions with workspace-edit application, and formatting; model tool plus a Diagnostics panel in Changes; verified live against sourcekit-lsp and clangd |
| Inline autocomplete/Tab | ❌ | ❌ | ✅ | ➖ | Out of scope: Talos is a model client, not an editor |
| Semantic codebase index | 🟡 | ❌ | ✅ | ✅ | `search_codebase` builds a cached on-device index with `NLEmbedding` word vectors plus IDF, file-level, path, basename, and declaration ranking; 20/20 authored and 15/15 held-out acceptable top-1 results on this repository |
| Debugger integration | ❌ | ❌ | ✅ | ➖ | Out of scope: no embedded editor/debug adapter |
| Multi-file apply preview | ✅ | ✅ | ✅ | ✅ | `apply_patch` approvals render a parsed per-file preview with hunks, +/− counts, new/deleted markers, and colored lines before anything is written; verified live on a two-file patch through the approval flow |
| IDE extensions | ✅ | ✅ | ✅ (IDE) | ➖ | Out of scope for the macOS app |
| Headless chat CLI | ✅ | ✅ | 🟡 | ➖ | Removed from the current app |
| **Tools and desktop** | | | | | |
| Web fetch/search | ✅ | ✅ | ✅ | ✅ | Network-gated tools |
| Browser automation | 🟡 | 🟡 | ✅ | ✅ | Safari accessibility, Chrome CDP, packaged extension |
| Full desktop control | ❌ | 🟡 | ❌ | ✅ | Screenshot, click, type, keys, windows |
| MCP tools | ✅ | ✅ | ✅ | ✅ | stdio and Streamable HTTP |
| MCP resources and templates | 🟡 | 🟡 | 🟡 | ✅ | Standalone browser/reader |
| MCP apps | 🟡 | 🟡 | 🟡 | ✅ | Sandboxed WKWebView plus tool bridge |
| MCP OAuth/elicitation/sampling | 🟡 | 🟡 | 🟡 | ✅ | Discovery, DCR, PKCE, forms, sampling approval |
| Skills | ✅ | ✅ | 🟡 | ✅ | SKILL.md discovery and read_skill |
| Hooks | 🟡 | ✅ | 🟡 | ✅ | Typed events, trust, JSON context, blocking |
| Plugins/marketplace | 🟡 | ✅ | 🟡 | ✅ | Local and signed remote catalogs, dependencies |
| Profiles/config | ✅ | ✅ | ✅ | ✅ | Named profiles and managed policy |
| Memory and goals | 🟡 | ✅ | ✅ | ✅ | Persistent injection plus model tools |
| Chronicle/ambient suggestions | 🟡 | 🟡 | ✅ | ✅ | Opt-in local history and dismissible rules |
| **Agents and remote execution** | | | | | |
| Subagents | ✅ | ✅ | ✅ | ✅ | Read-only delegation and approved local write-capable worktree batches |
| Nested delegation / fan-out | ✅ | ✅ | ✅ | ✅ | Depth-2 nesting and bounded parallel fan-out |
| Automatic review before approval | ✅ | ✅ | 🟡 | ✅ | Read-only reviewer in approval sheet |
| Self-hosted cloud task queue | 🟡 | 🟡 | 🟡 | ➖ | Removed from the current app |
| Vendor-hosted cloud agents | ✅ | 🟡 | ✅ | ➖ | Out of scope: use provider APIs and logins instead of a Talos-hosted cloud |
| Parallel cloud workers | ✅ | 🟡 | ✅ | ➖ | Local worktree batches and read-only fan-out are available |
| App server / SDK transport | ✅ | 🟡 | 🟡 | ➖ | Removed from the current app |
| Remote-control daemon | ✅ | ✅ | 🟡 | ➖ | Removed from the current app |
| Native mobile client | ✅ | ✅ | 🟡 | ➖ | Talos ships for macOS |
| Menu-bar quick panel | ✅ | ❌ | ❌ | ✅ | Status, model, new task, stop, show/settings |
| Voice dictation | ✅ | ✅ | ✅ | ✅ | Speech + AVAudioEngine, verified live |
| **Enterprise, platform, operations** | | | | | |
| MDM/signed managed policy | ✅ | ✅ | ✅ | ✅ | Managed preferences, Ed25519 file, local file |
| Signed plugin catalogs | 🟡 | 🟡 | 🟡 | ✅ | Ed25519 + SHA-256 + dependencies |
| SSO/OIDC and SCIM | ✅ | ✅ | ✅ | ➖ | Out of scope: single-user local app |
| Team admin, billing, quotas | ✅ | ✅ | ✅ | ➖ | Out of scope: no Talos backend or billing |
| Cloud sync across devices | ✅ | ✅ | ✅ | ➖ | Out of scope: local storage by design |
| Central audit export | ✅ | ✅ | ✅ | ✅ | JSON export of sessions, token usage, policy, and hook activity from Settings → Usage; usage is pruned at 365 days and the hook log is capped at 40 entries; no vendor-hosted collection |
| Auto-update and notarized distribution | ✅ | ✅ | ✅ | ➖ | Out of scope by decision: local development builds |
| Windows and Linux | ✅ | ✅ | ✅ | ➖ | Out of scope: macOS-only by decision |
| Accessibility of the client UI | ✅ | ✅ | ✅ | ✅ | Explicit labels on icon-only and form controls; `make ax-audit` walks the live AX tree and reports 0 unlabeled app-owned controls in the main window, Changes/Diagnostics, GitHub panel, and General settings; no full WCAG contrast certification |

## Historical verification

See the [current validation report](apps/macos/Validation.md) for outstanding live checks.

- **GitHub pull request workflow** — unit-level checks against a mock API passed,
  and a live draft PR round-trip on `james8464/Talos` (create, lookup, inline
  comment, review submit) passed; the verification PR and branch were then
  deleted. The native panel rendered the live PR in the app.
- **Language servers** — `sourcekit-lsp` and `clangd` both returned diagnostics,
  symbols, quick fixes, and applied edits in tests; the tool path was exercised
  through a live model session and the native Diagnostics panel showed the same
  errors. TypeScript, Python, Go, Rust, and JSON servers are supported when
  their executables are installed but were not present on this machine.
- **Multi-file patch preview** — a two-file unified diff was shown in the
  approval sheet as parsed files, hunks, and colored additions/removals, then
  applied in a development-build validation; both files changed and `git diff --stat`
  reported `2 files changed, 2 insertions(+), 1 deletion(-)`.
- **Audit export** — Settings → Usage exports local `talos.audit.v1` JSON.
- **Accessibility audit** — an AXUIElement audit (`make ax-audit`) counted
  app-owned interactive controls and found zero unlabeled ones after adding
  labels to icon-only composer controls, GitHub form fields, and General
  settings pickers/toggles. System scrollbar/window chrome and the menu bar are
  excluded.
- **Persistent terminal** — a standalone harness verified cwd and environment
  persistence, exit codes, multi-line output, timeouts, Ctrl-C recovery, and
  `send`/`read`; a live model session executed `echo TERMINAL-CLEAN-OK` through
  the tool and received exactly `exit 0` plus the output.
- **Semantic codebase search** — a clean sample workspace ranked the right file
  first for three conceptual queries, detected a newly added file as stale,
  rebuilt incrementally, and honored a path filter. A live model session queried
  the real Talos workspace (1,006 chunks from 97 files) and received approval
  related files. A held-out 15-query set scored 15/15 acceptable top-1 and 12/15
  primary-file top-1; the first run scored 10/15 and drove the ranking fixes
  documented in `HELDOUT_EVAL.md`.
- **Held-out parity scenarios** — four repository questions were run through
  Talos and Codex CLI 0.171.0. Talos initially scored 3/4 because a model
  switched to native DSML tool markup; after adding DSML/XML parsing, multi-call
  execution, and schema-based name recovery, both agents scored 4/4. Claude Code
  and Cursor CLIs were not installed, so this is not a three-tool benchmark.
- **Comprehensive parity** — this matrix is an audit, not proof of equivalence.
  Every remaining ❌ is a deliberate product boundary; the app focuses on
  provider-agnostic tools, a local-first workflow, and a polished macOS client.
