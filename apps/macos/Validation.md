# macOS validation

This report separates exercised behavior from capability claims. Talos has not
been certified equivalent to Codex, tested for uninterrupted multi-day model
execution, or shown to control arbitrary applications perfectly.

## 29 December 2026 — coverage follow-up

The [previous run](https://github.com/james8464/Talos/commit/2fe0b7ea07ddf8dce4e250ac05d9b0f8301255f5) left 9,952 of 28,577 mapped Swift lines unexecuted. Both measurements count each production file and line once across targets. The line total changes with the code. Runs with real models are measured separately.

The complete `make coverage-live` run reached **25,056 of 28,809 lines (86.97%)** across all 94 production Swift files. That leaves 3,753 missed lines, down 6,199 from the baseline. No production files were excluded. The largest reductions were in AppModel (1,140), MCP (540), Tools (529) and SettingsView (458). The largest remaining gaps are in AppModel (389), ContentView (307), SettingsView (268) and Tools (209). Line execution alone cannot establish branch coverage or correctness.

The new checks caught stale workspace selection during commands, duplicate hook context during retries, sampling charged to the wrong chat after a switch, invalid PDF and diagnostics limits, and unexpected handling of unreadable history. A worktree test now waits for the new listing. The foreground keyboard driver verifies the disposable app identity and process after reacquiring focus.

### Reproducing the checks

- `make check semantic-eval` passed 366 native tests, 54 agent checks, 20 browser and phone tests, eight localization tests and 72 count formatting cases. Search placed an accepted file first for all 15 held-out and 20 development queries. The session suite uses disposable repositories, isolated preferences, a local MCP peer and a scripted model. It switches tasks during running commands and retries to check where edits, replies and usage land.
- Run `make workflow-smoke` to navigate the 18 settings sections, edit profiles and memories, exercise the composer, and stage and unstage a real file in an isolated window. A loopback provider asks a question, receives the selection, and requests two edits. The driver checks the exact replacement and patch previews and verifies the file is unchanged after denial.
- Run `make coverage-live` on a Mac with Accessibility permission. Keep the disposable windows in front during the keyboard checks. An interrupted pass may leave `lines-partial.tsv`. Only the completed suite writes `apps/macos/.build/qa/coverage/lines-live.tsv`.
- The provider fixture verified six streaming routes through AppModel. Local handlers tested GitHub review drafts across authentication failures, changed branches and changed endpoints. The suite also exercised failed plugin updates, token replacement on a loopback listener and two rapid Markdown exports.
- The desktop test read the expected digits from the private editor image with Vision's fast recognition. Accurate recognition timed out on this machine. Deterministic tests verified timeout, cancellation, a busy worker and recovery. Tests recorded pointer events in memory. Real browser scrolling, physical microphone input, hosted credentials, Developer ID signing and notarization remain unverified.

### Local model runs

Each model completed four runs of the same 15 synthetic cases via `make agent-all LIVE_MODEL=<name>` on the Debug builds under review. The cases include random values, image and PDF input, Swift edits with undo, three streaming transports and multi-turn tasks. All four runs produced the same pass counts and missed cases. Results may vary on other runs.

| Installed model | Passed per run | Result |
| --- | ---: | --- |
| `qwen3.5:4b-q4_K_M` | 15/15 | All cases passed. |
| `qwen3.5:2b-q4_K_M` | 11/15 | Unexpected answers for the plain read, skill and question. The goal paused without verification. |
| `gemma4:12b` | 15/15 | All cases passed. |

In a separate diagnostic run, the 2B model returned the requested digits with extra text in its plain, skill and question replies. Its goal response omitted the required verification marker. Talos paused the goal. The exact-answer checks remain in place.

An additional `read` case outside the 15-case suite exposed a 4B compatibility issue. The model nested a valid read request in a single JSON string. After the parser change, the same model passed the case three times with fresh values. The parser validates advertised tools and argument types after unwrapping one layer. Conflicting fields and wrapped edits are rejected. The separate guided edit passed on all three models. The 2B model missed the exact-answer check on the additional read, while the 12B model passed it.

## 28 December 2026 — release verification

[Distribution steps](Release.md) cover separate local and Developer ID packages. This pass used Apple silicon, macOS 27.3.1 and Xcode 27.3. It found and fixed draft loss, stale Git operations, goal recovery after compaction, side chat cancellation, replaced terminal roots, malformed stream handling, missing browser integration, slow pastes, incorrect tokenizer counts and delayed browser cancellation.

### Reproduction and evidence

- `make check semantic-eval` ran 302 native tests, 35 agent checks, 20 browser and phone checks, eight localization tests and 64 plural cases. Search ranked an accepted file first on all 15 held-out and 20 authored queries. The comparison worksheet passed five Node tests.
- `make coverage-live` reached 18,625 of 28,577 mapped production Swift lines (65.17%) across all 94 files. See `apps/macos/.build/qa/coverage/lines-live.tsv` after running it. These measurements exclude live models. The run left 9,952 mapped lines unexecuted. The protocol client reached 444 of 449 lines and the tokenizer 274 of 277. Line coverage does not measure every branch.
- The isolated interface passed 26 views and 18 Settings pages in Debug. The release driver exercised 11 views and the same 18 pages. The packaged helper saved a synthetic page and selection. The File menu added the hostname and quoted selection to a draft without sending or queuing a message.
- The desktop fixture initially failed to confirm pasted text. Repeating the test with a 360 ms editor delay reproduced early clipboard restoration. The updated desktop and browser fallback share one paste operation. The fixture verified cancellation, overlapping requests, multiple clipboard items and a newer copy. A clipboard read does not identify the reader. If the clipboard changes after dispatch, the target can still receive that newer copy. The three-second wait is bounded and an unconfirmed operation requires checking the destination.
- The tokenizer checks used both shipped vocabulary files, an independent merge implementation for short pieces, a 16,384-byte input, cached counts and a separate process with no vocabulary. Browser protocol tests used real loopback HTTP and WebSocket connections with scripted replies. They never opened a personal browser profile.
- The stress run passed 200 concurrent and queued turns. Package tests covered replacement of stale files, rollback, missing credentials and simulated notarization outcomes. The local universal app and extracted ZIP passed strict signature checks. The app and helper both include arm64 and x86_64.

### Real models

The 15-case suite used installed Ollama models with temporary workspaces. It exercised images, PDFs, reading and editing, three compatible streaming APIs, side chat, staged review, planning, a skill, a question, steering and goal verification.

| Local model | Passed | Observations |
| --- | ---: | --- |
| Qwen 3.5 4B Q4_K_M | 15/15 | The release UI also showed the small-model warning, completed a real Chat turn and verified the exact visible answer, local history and reported token use. |
| Qwen 3.5 2B Q4_K_M | 10/15 | Missed the plain read, standalone edit, skill, clarification and goal. Talos paused the goal without verification. |
| Gemma 4 12B | 15/15 | Passed the two edit checks with read-back, type-checking and undo. No small-model warning. |

The model suite ran on local Debug builds during the review. The release UI check used a re-signed copy with an isolated home and bundle ID. The browser debugging query initially ranked Settings first after the connection changes. Documenting the new connection lifetime in the protocol client restored the result. The ranking rules, queries and expected files were unchanged. This is a regression check on this repository, with no claim of accuracy on unrelated codebases.

Paid hosted services, physical phones, all microphone and speech permission combinations, a fresh installation on macOS 14, and Apple notarization remain unverified on this build. Gatekeeper rejected the local ad hoc signature. Public release requires a valid Developer ID Application identity, Apple acceptance, stapling and a clean-machine check.

## 28 December 2026 — desktop workflow follow-up

[App revision c3545985](https://github.com/james8464/Talos/commit/c3545985ad43264b05d35b0068803502e6ed9aad)
adds the [workflows compared here](../../CODEX_PARITY.md#desktop-feature-review-28-december-2026).
The earlier December results below describe previous builds.

- `make check` passed 275 XCTest cases, 32 agent checks, 19 browser and
  phone checks, eight localization tests and 64 plural formats. The French
  coverage scan found no missing or bypassed UI strings. All five comparison
  worksheet tests passed. The staged patch passed Gitleaks.
- The loopback tests exercised side-chat isolation during an active turn,
  opt-in context, inert tool text, cancellation, changed endpoints, attention
  indicators and goal controls. A real project PTY retained shell state,
  blocked a write in read-only mode, streamed output, handled interruption
  and closed when permissions changed.
- Git checks used disposable repositories and the system Git executable.
  They exercised partial staging, nested folders, filenames with special
  characters, missing or stale diffs, line endings and selective hunk updates.
- The first search run missed the approval handler. The index previously
  stopped at about 2,710 lines. After changing window planning and rebuilding
  the cache, all 20 authored queries and all 15 held-out queries returned
  an accepted file first. Twelve held-out queries returned the primary file
  first. The queries and thresholds stayed the same.
- `make localization-eval` passed on the debug app with an isolated
  preferences domain, home directory and repository. It verified the main
  window, menu bar, 25 additional views and 18 Settings pages in French.
  The test opened the model picker from the small-model warning and
  dismissed the warning. It searched for a project file by keyboard,
  previewed it, added only its path to an existing draft and stepped
  forward and backward through a transcript search. Earlier runs under
  load reached the UI before its window appeared. The harness now waits
  for the accessibility tree before interacting with the fixture.
- The stress run passed 200 concurrent and queued turns using the scripted
  provider. `make release-local` produced both arm64 and x86_64 slices.
  Strict local ad hoc signature verification passed. The Intel slice was
  cross-compiled. Developer ID distribution and notarization were outside
  this test.

### Local model runs

The live tests ran `Tools/LiveAgent/run.py all` (also available through
`make agent-all LIVE_MODEL='<id>'`) against each installed Ollama model listed below. The suite now includes a temporary side conversation with an exact
random answer and an unchanged main transcript. It has 15 cases in total.
The three compatibility endpoints were served locally. These checks make no
claim about hosted providers or their credentials.

| Local model | Final full run | Small-model notice |
| --- | ---: | --- |
| `gemma4:12b` | 15/15 | Off |
| `qwen3.5:4b-q4_K_M` | 15/15 | On |
| `qwen3.5:2b-q4_K_M` | 10/15 | On |

An earlier 4B run passed 14/15. The model requested clarification on a goal
that provided the needed file. It passed one of two isolated retries. After
the goal instructions were clarified to check available files and results
first, the next full run passed. One successful run cannot establish
reliability or attribute the change to that wording alone.

The 2B run missed the exact answer in the file read, manual skill and
clarification cases. The edit reached the step limit, and the goal paused
without verification. It passed the project edit, staged review and side
chat. Model size alone cannot predict whether a particular task will succeed.
The app uses an 8B threshold as an advisory hint and never blocks a model
on that basis.

## 28 December 2026 — application verification

The local run used Apple silicon, macOS 27.3.1 and Xcode 27.3. These results
apply to the scenarios below. They do not establish feature parity with
Codex or Claude Code, or certify that every code path is correct.

### Automated checks

- `make check` passed 257 XCTest cases, 28 agent checks, 19 browser and
  phone checks, eight localization tests and 64 plural format checks. The
  French catalog covered all 774 UI literals identified by the scanner.
  Xcode's test action independently passed all 257 cases. Targeted SwiftFormat
  checks for duplicate imports, unused arguments and unused private
  declarations passed across 112 Swift sources.
- The local Release passed strict ad hoc signature verification. Both arm64
  and x86_64 slices target macOS 14.0. Running on macOS 14 or a physical
  Intel Mac, Developer ID signing and notarization were outside this run.
- The agent driver used a disposable home and scripted loopback provider.
  It verified retries, rate limits, disconnected streams, interrupted
  multi-page compaction, resumed approval and goal verification, branch
  history and saved attachments. Its stress configuration passed 200
  overlapping and queued turns, followed by recovery in a fresh process.
- Search returned an accepted file first on 15 of 15 held-out queries
  (12 primary choices) and 20 of 20 authored queries. New smoke drivers
  initially displaced implementation files on two searches. Naming the
  drivers as test sources resolved both without changing the evaluation.
- `make coverage` measured 11,484 of 26,573 mapped production Swift lines
  (43.22%). The three headless suites reached 60 of 90 files. All 90 were
  mapped. LLVM line hits are combined by path and line number so shared
  code in the app and test bundle counts once.
- Adding the live desktop and UI suites reached 15,919 of 26,573 lines
  (59.91%) across all 90 files. This leaves 10,654 mapped lines unexecuted.
  Both measurements exclude real model trials. A line hit alone says
  nothing about untested branches or assertions. Run `make coverage-live`
  on a Mac with Accessibility access to generate both per-file reports in
  `apps/macos/.build/qa/coverage`.

### Additional regressions

The driver checked audit JSON for transcript exclusion, per-session totals,
bounded hook diagnostics and overflow. Usage checks exercised rejected
negative counts, saturating totals, both London daylight-saving transitions
and a saved history reload. The OpenCode tests constructed local requests
and decoded fixture responses. Notification checks verified distinct silent
requests without asking for permission or posting a notification.

### Live interfaces

The French accessibility traversal passed the main window, 104 menu items,
20 additional views and all 18 Settings pages. The runner uses a disposable copy
with a unique preferences domain, temporary home and synthetic repository.
It scrolls the sidebar and verifies the title of each selected page.
This includes a rendered transcript with a code block and retry controls,
the background task list, a worktree manager, an MCP resource, diagnostics
and the GitHub panel's missing-remote state. The fixture has no GitHub
origin and does not publish a pull request.

The desktop driver passed four groups in a disposable editor. It checked
process identity, keyboard events, accessibility readback, private clipboard
restoration, delayed paste during cancellation and coordinate conversion
from the editor's rendered view. It did not click the global desktop,
capture other windows or prove that every editor consumes paste within 150 ms.

The remote-control tests used a real loopback listener with token rotation
and rejection checks. JavaScript tests simulated phone controls and Chrome
APIs. The native messaging host and installer ran locally. Physical phones,
live Chrome interaction and launching the installed app from Chrome remain
outside these checks.

### Live local models

The separate Apple on-device check produced a nonempty chat title with
fallback disabled. This checks availability and output, not title quality.

Each Ollama case uses an installed model, randomized synthetic data and a
fresh process. The 14 cases include visual reading of a PNG and a scanned
PDF, file retrieval, two edit tasks with undo, three streaming API formats,
staged review, planning, a manual skill, a user question, steering and a goal.
The Chat Completions, Responses and Messages checks use local compatibility
endpoints. Hosted credentials and hosted model behavior remain unverified.

Results on [the verified app revision](https://github.com/james8464/Talos/commit/1231a5037354183af32b8763109f5458a79155bb)
are listed alongside the earlier full runs in this review.

| Ollama model | Earlier full run | App revision 1231a503 |
| --- | ---: | ---: |
| Gemma 4 12B | 14/14 | 14/14 |
| Qwen 3.5 4B | 14/14 | 14/14 |
| Qwen 3.5 2B | 10/14 | 9/14 |

- Gemma 4 12B returned the correct digits in both visual tasks and verified
  completion of the multi-round goal in both runs.
- Qwen 3.5 4B passed every case on the final revision. An earlier edit returned an
  invalid response. A separate staged review failed during fixture setup
  when Git status competed for the index lock. Status now avoids optional
  locks, and staging finishes before the app starts polling.
- Qwen 3.5 2B missed the exact answer after the basic file read, manual skill
  and question in both runs. The goal paused as unverified after one
  successful tool action. In the second run the multi-file edit also failed
  the check for a correct, approved edit with the required reads and preserved ID.
  The combined check does not identify which condition failed.

## 27 December 2026 — follow-up review

### Checks and boundaries

The integrated suite passed 247 XCTest cases without skips, eight
localization tests and 64 plural format checks. Semantic search returned an
accepted top result for all 15 held-out queries, with the designated primary
file first for 12. The authored set scored 20 of 20 at rank one.
The universal local Release build includes arm64 and x86_64. Its ad hoc
signature passed `codesign --verify --deep --strict`. This check excludes
notarization and execution on a physical Intel Mac.

The macOS checks exercise provider streams, file operations, search, review,
steering, project instructions, imported skills, plan changes, approvals and
interruption recovery. The app uses a single selected workspace. Project
Markdown imports support a limited set of fields. Shell effects and external
systems are outside native file undo.

The targeted SwiftFormat scan checks duplicate imports, unused arguments
and unused private declarations across all 109 Swift files. The five
comparison tests, browser extension syntax checks and host installer shell
syntax check also run locally.

The integration driver verifies that a correction can suppress an earlier
pending write in the same run. It checks a three-turn restore, mismatched
confirmation, native question replay, tool-aware token counts across
Chat, Plan and Agent modes, and disabled skills. The separate
stress run uses a loopback fixture for 200 overlapping and queued turns.
The isolated accessibility run examines eight French UI surfaces.

Real-model trials run in disposable homes with randomized values and no
hosted credentials. The Swift edit checks require an approved change, a
subsequent read, type checking of the validated fixture and restoration of
the original file. The three protocol cases use local Ollama compatibility
endpoints. They do not validate a hosted provider's authentication, billing,
rate limits or model quality.

### Live local models

Use `make agent-all LIVE_MODEL=gemma4:12b` or substitute another installed
model. The 12 cases cover exact file retrieval, two Swift edits, three
streaming interfaces, staged review, a pending plan step, a manual skill,
a clarification, mid-run steering and a verified goal. Acceptance requires
the requested result and the expected recorded actions.

- `gemma4:12b` passed all 12 cases in one run.
- `qwen3.5:4b-q4_K_M` passed all 12 on the repeat run. Earlier trials asked
  unnecessary follow-up questions after a successful action or wrapped
  question arguments in an extra JSON string. Talos now checks a single
  bounded wrapper for questions and plans and gives local models a completion
  reminder. The test still rejects unexpected questions and extra answer text.
- `qwen3.5:2b-q4_K_M` passed 8 of 12. The basic file read, skill and
  clarification cases recorded successful tools but missed the exact
  six-digit final answer. The goal paused without a verified conclusion.
  Both Swift corrections passed, including read-back, type checking and undo.
  The three streams, staged review, plan and steering also passed.

These are individual runs on randomized fixtures. They do not measure the
likelihood of success on arbitrary repositories.

## 27 December 2026 — agent workflows and regression checks

The review covered the macOS client, tool parser, provider adapters,
workspace and Git operations, permission dialogs, MCP, session recovery,
attachments, indexing and the accompanying test tools. These results apply
to the cases below. They cannot establish complete feature parity or rule
out defects in untested interactions.

### Automated coverage

- The Debug build and all 224 XCTest cases passed without skips. The
  tests used real temporary Git repositories, PTYs, Swift and Clang
  language servers, loopback HTTP and two local MCP subprocesses.
- The AppModel smoke run checked Plan restrictions, answer, skip and
  cancellation, file previews and denial, recovery, queued messages,
  simultaneous workspaces and native Ollama result handling. The stress
  run completed 200 concurrent and queued turns and a fresh-process
  recovery check.
- Localization checks covered 1,009 catalog keys, 766 UI literals,
  eight validator tests and 64 plural format cases.
- The background French accessibility run (`make localization-surfaces`)
  confirmed the required labels on the main window, approval, hook trust,
  provider editor, recent documents, MCP sampling, MCP elicitation and
  MCP app. It found no unlabeled controls or untranslated catalog strings
  on those screens. The interactive traversal stopped at its focus guard
  before keyboard input, so menus and Settings were not verified live.
- After two first-place regressions, workspace search now scores matching
  words within each declaration. The unchanged benchmarks passed with
  20/20 first-place matches on the standard set and 15/15 acceptable
  first-place matches on the held-out set, including 12 preferred files.
- All five Node tests for the offline worksheet passed. The browser
  extension scripts and native host installer passed syntax checks.

### Live local model

All three tasks passed with `qwen3.5:4b-q4_K_M` on local Ollama. Each ran
in a separate process and temporary home with a fresh workspace. The model
read a random six-digit value, corrected a Swift function, then solved a
separate task where the increment came from a specification file. Both
edit tasks required an approved write, preservation of a random identifier,
a read-back, Swift type-checking and restoration of the original via undo.
The harness did not execute generated code.

An earlier trial stopped at approval when macOS used two spellings of the
same temporary path. The harness now checks the physical target, filename
and absence of a final symlink. To repeat with that model installed, run
`make agent-capable LIVE_MODEL=qwen3.5:4b-q4_K_M`. Model behavior can vary.

### Scope of the checks

Provider fixtures exercised streaming, rejected credentials, function
schemas, call and result pairing, and malformed or interrupted responses.
Hosted inference, real OAuth logins, arbitrary third-party MCP servers,
speech input and multi-day tasks were outside this run. The Chrome scripts
had syntax and simulated DOM checks. A live browser session was not tested.
The phone remote still uses HTTP and belongs on a trusted private network.

## 23 December 2026 — provider and coding trials

The saved OpenCode Go credential and the local OpenCode login both returned
HTTP 401 during catalog discovery. Inference with the OpenCode login also
returned HTTP 401. The public catalog returned models without credentials.
No hosted coding task completed. Credentials were left unchanged.

The integration fixture checks that a rejected key removes the unavailable
models, leaves other providers intact and cannot invalidate a newer key.
It exercises a real loopback 401, structured Ollama writes requiring approval,
isolated reasoning preferences and a single retry for empty local replies
before tool execution. Empty replies after an action stop the run.

Live testing used Ollama with `gemma4:12b` and disposable workspaces.
Early trials returned empty text, timed out, or used all tool rounds.
Stream inspection showed some apparently empty messages carried native
tool calls. Talos now buffers those calls until the stream finishes and
routes them through the normal parser. The first corrected trials passed
the exact read and direct Swift edit. The specification task used its
step budget after two nested tool calls were rejected. The parser now
recognizes the exact nested envelope and the specification test uses the
app’s default eight rounds.

The final Debug run passed 183 XCTest cases, eight localization tests, 64
plural-format checks, 200 scripted turns and fresh-process recovery.
Search returned an acceptable first result on 15/15 held-out queries
(12/15 primary) and 20/20 authored queries. The universal Release app
passed strict ad hoc signature verification, launched in isolation and
had 24 labeled controls with none missing in the initial window.

The final `make agent-capable` run used the default reasoning setting
with Gemma 4 12B. Exact retrieval passed. The direct Swift fix passed
the source comparison, read-back, Swift type check and undo. The
specification-based edit exceeded 165 seconds, so the suite failed.
An isolated rerun with the same deadline also timed out. The last
observed checkpoint had a successful directory listing and no verified
file change. This build has not established reliable multi-file coding.
No generation settings or credentials in the user’s app were changed.

## 23 December 2026 — earlier local model checks

The local model update passed all 168 XCTest cases and a 200-turn scripted
stress run. The isolated AppModel fixture checked that Chat only hides the
notice, a repeated refusal pauses without executing a tool, and a corrected
read succeeds after a single reminder. Accessibility checks in isolated
Debug windows verified the warning opened the model picker both with the
local endpoint unavailable and with Qwen selected. Dismissal also worked.
The rebuilt universal Release app passed strict ad hoc signature verification
and launched in isolation. All 24 initial controls had accessibility labels.

Live Ollama checks used Qwen 3.5 2B Q4_K_M. All three random-value reads
paused with `missingFileAction` after a skipped tool call. None retrieved
the value. The guided Swift edit passed. The plain-language edit paused
with `repeatedFailure`. A pause protects against reporting success for
these cases. It does not make the model reliable. The reminder recognizes
common English refusals and promises to read a file. Other wording can
still go undetected.

## 22 December 2026

The Debug build passed on Xcode 27.2. All 166 XCTest cases ran with zero
failures or skips. Coverage includes Swift and Clang language servers,
terminal sandbox changes, edit history and conflict handling, and provider
streams over loopback HTTP. Eight localization tests and 64 plural-format
checks passed. Search returned an acceptable first result on 15 of 15
held-out queries, including 12 primary implementations. The authored set
scored 20 of 20. Run `make check` and `make semantic-eval` from the root.

### Agent workflow checks

`make agent-smoke` drives the built AppModel with an isolated home and
scripted loopback responses. It checks project instructions, attachment
replay after a source changes, rejected malformed edits followed by a
corrected request, approval before writing, read-back, queue consumption,
and pausing when the endpoint changes during approval. It exercises
specialist routing, cancellation and fan-out, independent project runs,
ordered approvals, stopping one run, and multi-file undo.

`make agent-stress` passed 200 scripted concurrent and queued turns.
A fresh process recovered an interrupted approval without replaying it.
These checks do not establish multi-day reliability.

### Live model checks

Local Ollama trials used temporary workspaces and Qwen 3.5 2B Q4_K_M.
The model remained sensitive to wording and sometimes denied file access
without requesting a tool. No live hosted provider accounts were tested.

| Command | Result |
| --- | --- |
| `make agent-live` | One of three consecutive trials with the explicit read instruction returned the exact random six digits. Two produced no successful read. |
| `make agent-guided` | Passed a read, approved write, ID preservation and read-back with the solution and call syntax supplied. |
| `make agent-edit` | Failed to complete the same correction from plain instructions. Earlier attempts also produced malformed JSON. Talos rejected those calls and requested a retry. |

A separate plain-language trial with local Gemma 4 12B ended without a
provider reply. Treat autonomous coding as unverified for daily use.

### Local Release

`make release-local` produced an arm64 and x86_64 app. Its ad hoc signature
passed strict verification. The app launched with an isolated chat store.
All 22 controls in the initial window had accessibility labels. Both sidebar
toggle actions worked in the earlier Debug audit. VoiceOver narration, all
other windows, Intel runtime behavior, Developer ID signing and notarization
remain unverified. The historical observations below describe an earlier build.

## 29 November 2026 results

| Area | Evidence in this pass | Limit |
| --- | --- | --- |
| Native UI | Inspected real empty and populated windows; exercised project chat creation, rename, pin, move, archive, selection and settings | Light appearance, VoiceOver narration, every window size and every animation are not exhaustively covered |
| Build | Native Xcode build and launch; latest activity log has zero compiler warnings/errors | Shell app builds encounter host sandbox restrictions in macro/Icon Composer tooling |
| Regression suite | 52 XCTest cases, 51 passed, one skipped, zero failures | Test target includes production services and models; it does not instantiate the entire AppModel/provider agent loop |
| Compaction | 250 summary/recent-turn compaction and JSON round trips; stale/empty summaries rejected; chat reordering preserves target identity | Summaries are synthetic; factual retention by a model remains unmeasured |
| Durable goals | Goal and memory persist through 100 store reloads; a goal dated three days earlier remains active | An aged timestamp is not a three-day autonomy run |
| Queue | 60 jobs claimed once across six concurrent workers; completion persists; cancelled jobs reject late completion; authentication/API validation and failed transport writes checked | Interrupted running jobs persist without automatic replay; no crash-recovery lease/heartbeat |
| Code execution | Real Swift source created, compiled with swiftc and executed; actual tool read/write/unified patch/shell round trip | Fixture workspace only |
| Cancellation | Shell cancellation and timeout return promptly; partial streamed text preserved; empty stopped output labeled; MCP cancellation leaves connection usable | Arbitrary non-cooperative descendants and every provider termination path are not exhaustively measured |
| Terminal | Real PTY preserves exported variables and exit status; timed-out foreground command rejects overlapping run; subsequent command succeeds after completion | Interactive full-screen programs and remote shells are not covered |
| Output | Large shell output drains without blocking and is bounded | Throughput and multi-hour memory use are not benchmarked |
| Workspace boundaries | Traversal, sibling-prefix and new-file symlink escapes rejected; patch cannot edit through a symlink outside the fixture | Shell full-access mode deliberately has broader access; filesystem races require OS sandbox enforcement |
| Git | Real local repository, stage, commit, worktree, branch merge and status exercised | No remote push or user repository mutation |
| GitHub | Mock HTTP verifies bearer authentication, draft PR and review payloads, enterprise API base path, remote parsing and 401/403/422/500 failures | No live PR/review published; authentication/account-specific permissions remain unverified |
| Plugins | Real local install/dependency/skill discovery/uninstall; escaping paths rejected; Ed25519 catalog signature and tampering checked | Not every third-party plugin or remote archive format |
| MCP | Real stdio fixture: initialize, tools, resources, error results, noisy stderr, cancellation and continued connection | Synthetic server; OAuth, remote transports and vendor-specific behavior need separate live checks |
| Language servers | Real clangd detects a C error, clears it after edit and reports symbols | Swift check skipped only for host error `SOURCEKITD FATAL ERROR: Service is invalid`; other missing language servers remain unavailable |
| Local titles | Native Talos process used Apple FoundationModels to generate “Sidebar Adjustment” from a synthetic prompt; fallback/sanitization/privacy and manual-title preservation tested | Automatic post-conversation flow and semantic title quality not fully evaluated; standalone model probe returned service error 1008; Ollama was not listening locally |
| Semantic search | Existing held-out evaluation: acceptable top result 13/15, primary implementation 11/15, top three 15/15, MRR 0.933 | Small repository-specific retrieval set; not a universal coding benchmark |
| Localization | 880 catalog keys; 870 French translations and 10 verbatim keys; 687 UI literals with no detected missing French; eight validator tests and 64 compiled plural-format checks pass | Earlier live French traversal predates the new sidebar; machine checks do not prove translation style |
| Computer control | Native Tools settings inspected: Accessibility and Screen Recording both **Not granted** | Desktop screenshot/click/type end-to-end test blocked; no permissions changed |

## Defects corrected during this pass

- Added project groups, project-aware chat actions, persistent pinning/disclosure,
  and privacy-preserving local title generation with an immediate fallback.
- Simplified the real rendered UI: compact aligned new-chat state, fewer repeated
  controls/model captions, quiet transcript, readable tool summaries, native
  menus, reduced-motion behavior and contrast-adjusted forest/olive accent.
- Fixed compaction targeting after chat insertion and rejected stale snapshots.
- Made run cleanup generation-specific so an old cancelled task cannot clear a
  newer task; cancellation resolves pending approval and preserves partial text.
- Made shell cancellation/timeout bounded and output capture bounded; closed
  parent output descriptors after launch to avoid a pipe stall.
- Kept timed-out terminal commands from accepting an overlapping foreground run;
  cancelled terminal sessions close, and closed sessions can be recreated.
- Resolved existing ancestors before checking new-file symlink destinations.
  Removed the alternate patch-engine fallback that could bypass git apply checks.
- Required normal approval for MCP mutations and document creation, and denied
  these operations in read-only research contexts.
- Drained noisy MCP stderr and cancelled pending requests promptly.
- Replaced blocking language-server pipe readers with callbacks, retained bounded
  stderr for errors, stopped treating missing diagnostics as a clean file, and
  propagated initialization failure. Subprocess input pipes disable SIGPIPE so a
  dead server throws rather than terminating the client.
- Preserved enterprise GitHub API path prefixes; surfaced failed queue log/status
  HTTP writes; created missing persistence parent directories.

## Reproducing

Normal environment:

```sh
make project
make build
make test
make localization-check localization-coverage localization-test localization-format-eval
```

In this restricted host, the app was built/launched in native Xcode. The test
bundle was built separately and run directly to avoid testmanager restrictions:

```sh
xcodebuild -project apps/macos/Talos.xcodeproj -scheme TalosTests \
  -configuration Debug -derivedDataPath apps/macos/.build \
  CODE_SIGNING_ALLOWED=NO build-for-testing
"$(xcode-select -p)/Platforms/MacOSX.platform/Developer/Library/Xcode/Agents/xctest" \
  apps/macos/.build/Build/Products/Debug/TalosTests.xctest
```

Tests use temporary synthetic workspaces, injected HTTP sessions and isolated
stores. They do not use provider credentials or post to GitHub. One empty UI
fixture chat named “Workspace UI check” was archived and remains recoverable.

## Remaining work before claiming sustained autonomy

The agent loop currently allows 1–24 tool steps (default eight). Durable goals
provide context; they do not schedule work across days. A crash leaves claimed
queue jobs running until explicitly recovered/cancelled. Reliable unattended work
needs checkpointed execution state, worker leases, explicit recovery decisions
for non-idempotent effects, retry/backoff policy, sleep/relaunch handling, and a
real elapsed-time soak test with model/provider fault injection.

Compaction also needs an evaluation of retained requirements and verified facts,
not just bounded storage. Desktop automation needs granted permissions and a
controlled fixture app covering coordinate scaling, multiple displays, focus,
keyboard layouts, cancellation and recovery. Live GitHub/plugin authentication,
provider disconnects/rate limits, and sustained tool selection should be tested
with dedicated test accounts and repositories before any parity claim.


## Follow-up verification

The later native build includes tracked background commands, explicit run recovery,
a computer activity overlay, and the Settings and sheet refinements. All 20
Settings pages and the main menus were inspected across the review passes.
The rebuilt About panel displays the neutral Icon Composer art. The running app
sets the same bundled artwork for its Dock icon. Direct Dock inspection timed out.

The updated suite ran 62 cases with 61 passes and one SourceKit service skip.
It covers restart recovery, unknown tool outcomes, concurrent terminal startup,
background job limits and timeouts, high-volume output, and Retina coordinates.
The French catalog and all 64 compiled plural checks passed. Accessibility and
Screen Recording are unavailable for Talos on this Mac. Live control, full
multi-day execution, and the full set of live integration states remain unverified.

## Self-hosted worker recovery

Claims now carry a persisted ID and a two-minute lease. The bundled worker renews
it every ten seconds and cancels its execution task when a heartbeat is rejected
or fails. The queue rejects stale log, heartbeat and completion requests.
Interrupted running tasks without a lease from an older build are treated as
expired. A failed or cancelled task can be retried explicitly in a fresh
worktree. The previous task and any recorded worktree are available for review.
The queued provider and model are used even if the selected chat model changes.
A job that exhausts the worker's tool-step limit is marked failed.

Custom HTTP workers must send the returned `claimID` with events, terminal
status updates, and `POST /v1/worker/tasks/{id}/heartbeat`. The retry endpoint
is `POST /v1/tasks/{id}/retry`. A lease is evaluated when the queue is accessed.
An expired claim may have completed some actions before it disconnected.
Talos requires an explicit retry.

The native app built in Xcode. The suite ran 63 tests with 62 passes and one
SourceKit service skip. The queue tests cover expiry across reload, renewal,
worktree preservation, explicit retry, and stale HTTP claim rejection. A
multi-day run with a real provider and a live Retry Task interaction are
still unverified.

## Goal runs, parallel implementation, and file undo

- `/goal-run <outcome and verification criteria>` opts into a 256-round budget.
  Talos can resume an interrupted goal on relaunch if the same model is available
  and selected and the saved run was between tool calls. Interrupted tools,
  interrupted hooks, and pending approvals require explicit continuation.
  Provider requests retry selected transient failures before any text arrives.
  Compaction keeps up to 8,000 characters of the original request verbatim and
  includes that text on later provider calls. The summary remains model-written.
- `/implement-parallel task one | task two [| task three]` queues a batch using
  the selected project's committed HEAD and model. Start the local worker in
  Cloud Tasks to execute it. The worker runs up to
  three jobs concurrently in separate worktrees. Open each worktree from the
  task entry to review its changes. Uncommitted parent edits are outside the
  pinned baseline. Talos leaves integration to the user.
- `/undo-edit` shows the latest eligible native file write in the chat.
  `/undo-edit <path>` confirms it. Talos checks the workspace and the current
  file contents before restoring the previous bytes or moving a newly created
  file to Trash. The checkpoint covers one workspace `write_file` operation up
  to 256 KiB per chat. Shell commands, patches, document creation, LSP changes,
  and arbitrary side effects have no file undo checkpoint.

Xcode built and launched Talos. The regression suite ran 68 tests, with 67
passes and one SourceKit service skip. It exercised safe recovery boundaries,
retry timing, 250 compaction round trips, a real worktree pinned to an older
commit, and rollback that refuses a subsequently changed file. Localization
validation and coverage passed. A multi-day provider run, live desktop
control, a full run of the new commands through the current UI, and live
GitHub and plugin workflows remain unverified.


## Local worker and queue durability

The built-in worker now talks directly to the task queue. It runs without a
listener, a bearer token, or local-network access. The optional HTTP server is
for remote workers and has its own switch and lifecycle. Each queue mutation
writes its snapshot before updating in-memory state. A failed snapshot write
does not issue a claim, and a corrupt snapshot is preserved for recovery.
Server startup and shutdown serialize readiness handling. The listener bounds
request sizes and rejects invalid request framing before dispatch.

Validation exercised two simultaneous claims through the production local
worker and queue. One executor completed a fixture write and the other received
cancellation through its heartbeat before writing. Both outcomes survived
queue reload. Storage tests verified that a failed claim write leaves the task
queued and that invalid saved bytes are preserved. The local listener test is
separate because the shell sandbox denies loopback listeners.

## Agent loop reliability

Main and delegated runs now return tool-batch feedback to the model when a
request contains malformed calls or sends more calls than Talos can run in one
round. An empty provider reply is a failure. Tool-looking markup inside fenced
code is kept as literal content. Delegated runs limit accumulated tool history,
retain the task verbatim, and include a short ledger of earlier tool outcomes
when output is trimmed. Fan-out starts the next queued child when any slot opens,
and stopping the parent cancels active children.

A scripted provider drove the production delegated engine through a malformed
request, a real file write, a read-back, and a final response. A separate
24-round fixture preserved the goal and bounded transcript growth with large
tool outputs. A fan-out fixture verified that a slower first child does not
block a free slot. The suite ran 77 tests with 75 passes. SourceKit and the
loopback listener were skipped due to the host sandbox. French localization
validation and coverage passed.

## Precision desktop and browser controls

Desktop captures can request a rectangle within a display. Talos reports the
PNG's actual pixel dimensions and a capture ID, then maps coordinates from
that image back to Quartz desktop points. Capture IDs are short lived.
Desktop actions include pointer movement, middle-button drags, modifier
clicks and keypad shortcuts. Drags release the button if interrupted.
An optional expected-app check rejects input when another app has focus.
Browser reads support filtering by control label and return a snapshot ID.
Indexed actions check the browser window, page URL and live element role.

Regression tests exercised Retina crop offsets, half-point precision on a
display with a negative origin, drag interpolation, out-of-bounds rejection,
and existing approval requirements. The suite ran 79 tests with 77 passes.
SourceKit and the loopback listener remain skipped on this host.

Live Tools settings reported Accessibility and Screen Recording as
**Not granted**, so this pass could not validate screenshots or event delivery
from Talos to Blender or a browser. The live Blender check should exercise
a viewport orbit, a keypad view change, and a numeric Transform control on a
disposable scene, with before-and-after captures. The browser check should
use a dense page with filtering, small controls, a drag target and navigation,
and verify that a stale indexed action does not act on the new page.

## Live permission and local-only follow-up

The updated macOS app removes Cloud Tasks and App Server, including their
settings and dependent CLI and remote daemon. The browser bridge still saves
page context. The separate phone control and read-only agent fan-out remain.
Earlier server and worker entries above describe historical builds.

After adding the exact Xcode-built Talos bundle to macOS Device Control and
Data Access, Talos reported Accessibility as granted. A live local model
called the desktop identification tool successfully. Talos also read the
Blender Wikipedia article in Safari and returned its actual search field and
snapshot ID. The following Ollama turn returned HTTP 400 after the large tool
response. Browser reads now paginate controls and omit the general page text
when filtering. A separate input trial requested a click instead of the
specified type action and was denied. The local model did not dispatch a valid
Blender activation call. Screen Recording was still missing for this build.

The cursor overlay now uses a high-contrast outlined pointer, tracks drag
movement and gives brief click feedback. The suite ran 69 tests, with 68
passes and one SourceKit skip. The native messaging host responded to ping and
rejected the removed submission route. Localization checks passed.

## Activity glow and desktop hot paths

The display border has a thin animated gradient over a soft halo. Consecutive
actions reuse the display overlay, and Reduce Motion and Reduce Transparency
are respected. The browser reader resolves the URL during traversal, batches
accessibility attribute reads, and only fetches bounds for controls on the
returned page of results. Approval summaries show the proposed app, key,
coordinates, or browser element as applicable.

Streamed replies coalesce transcript updates and reuse validated message
indices. Delegated history compaction removes its dropped prefix in one
operation. Semantic search reuses file-level scores across chunks and keeps a
bounded list of top hits instead of sorting every matching file.

Xcode built and ran the app. The regression suite ran 70 tests, with 69 passes
and one SourceKit service skip. The rebuilt browser tool reached its permission
check but macOS no longer granted Accessibility to that build. The previous
live Safari test still establishes that the browser integration read the page.
The host's window capture omits the independent desktop glow layer.

Desktop and browser approval reviews skip the unrelated Git diff and include
the latest user request. The held-out search fixtures replaced two queries
for removed server code. Baseline and optimized rankings matched on the
current repository, with 13 of 15 acceptable first results and all 15 in
the top three. The strict first-result threshold still fails.

## App and test reliability follow-up

Implementation queries now favor source files over test fixtures. Explicit
test queries retain normal weighting for test files. The held-out suite
improved from 13 to 15 acceptable first results. Twelve queries ranked the
primary file first, meeting the strict threshold. The authored suite returned
20 of 20 acceptable first results. Both evaluators detect missing fixture
references before scoring. Empty and oversized files no longer cause repeated
index rebuilds, and same-size edits with a new modification time invalidate the
index. Linked files outside the selected workspace are skipped.

Browser navigation reports platform errors and asks the model to verify the
new page. Indexed actions revalidate the element's label and enabled state.
Browser screenshots use the bounded, asynchronous capture process. Desktop
activation waits for macOS to confirm the foreground app before succeeding.

The hostless XCTest target runs in its own build directory. It passed 72
tests, with one SourceKit service skip. Localization checks passed, including
all 64 compiled plural cases. The French UI harness compiled and now launches
an exact fixture bundle with per-process language arguments. It closes only
the process it launched. The accessibility audit rejected a wrong PID and
can no longer pass when it sees zero controls.

Xcode built and ran the app, and the Tools pane showed the exact running bundle
path. The restricted shell build could not load the SwiftUI macro plugin.
The rebuilt app still reports Accessibility and Screen Recording as not
granted. No development signing identity was available to verify stable
permissions across rebuilds. Live desktop and localization traversal remain
separate from the automated results above.

## Durable chat history and tool outcomes

The session store distinguishes missing history from unreadable history. It
preserves an unreadable file and reports the problem rather than replacing it
with an empty snapshot. Tool and hook execution pause if the required
checkpoint cannot be saved. Talos records a completed tool result before
running its post-tool hook, so recovery can identify the hook as uncertain
while retaining the original tool result and completed-step count.

The regression suite ran 75 tests, with 74 passes and one SourceKit service
skip. Fixtures verified that an unreadable snapshot is preserved byte for
byte and that a completed tool result survives a relaunch during a post-tool
hook. Localization checks passed.

## Local editing and MCP migration

The suite ran 81 tests, with 80 passes and one SourceKit service skip.
Parallel editing used two distinct worktrees based on the same committed
revision and left the source checkout untouched. Patch undo restored a
two-file patch and rejected an overlapping manual edit without changing
either file. The Codex MCP import fixture checked argument boundaries,
disabled-by-default imports, duplicate names, and credential-bearing
transport settings. English and French coverage checks passed.

Xcode built and launched the app. Talos imported Context7, discovered two
tools and one resource, and returned `/react/react` from a live documentation
lookup after one-time approval. The local model's automatic approval review
returned HTTP 400 during that lookup. Connector approvals now display the
arguments sent to the MCP server and omit the unrelated workspace context
from the review. Goal runs now pause if the model ends its turn without a
verification report. Continuing from the recovery bar retains the original
goal and uses the goal-run budget.

The final native build succeeded. A live local-model goal returned a verified
arithmetic result. A second goal with deliberately missing evidence paused
and remained paused after Continue, retaining the original request.

System Settings showed Talos enabled for Device Control and Data Access and
Screen & System Audio Recording. The exact debug bundle still reported both
permissions denied after it was quit and relaunched. No valid code-signing
identity was available. Re-adding the rebuilt bundle opened a macOS
authentication prompt that requires the user. The shell could not reach
GitHub's API, so the live repository and draft pull request workflow are
pending. Multi-day behavior
has fixture coverage for elapsed time and repeated restarts. A real-model
run over multiple days is pending.

## Final macOS validation

The native build succeeded. The recovery banner now shows the saved pause
reason, including missing goal evidence, and the live app displayed that
reason for the interrupted fixture chat. New automatic titles retain their
prompt-derived fallback when the title model returns a generic error.

The native Xcode runner passed all 82 tests, including the live Swift
SourceKit diagnostic test that the terminal runner skipped. All 64
plural-format checks and eight validator tests passed. Semantic search
returned an acceptable first result for all 15 held-out queries, with 12
primary results.

The exact debug bundle was re-added to both macOS privacy panes and relaunched.
System Settings showed both switches enabled, while the app continued to
report both permissions denied. The workspace and Xcode builds share a bundle
identifier but have different ad hoc designated requirements. Live Safari
and Blender control on the final build remains unverified.

## Live GitHub, coding, and compaction

Talos authenticated to GitHub from the native pull request panel. The
disposable private repository was initialized in GitHub, and a synthetic
`answer.py` change was added on `talos-smoke`. Talos created draft pull request
#1 and GitHub displayed the Draft badge. After relaunch, Talos loaded the
same draft and submitted an inline comment to the remote head commit. The
GitHub API returned a discussion link. The branch was prepared on GitHub,
so this did not validate a push from Talos.

In the isolated local workspace, a live local model changed `answer.py`
from `print(6 * 6)` to `print(6 * 7)`, executed it through Talos, and
received `42`. The app's live compaction retained the edit and result, and
the summary and tool history reappeared after relaunch.

GitHub refreshes now distinguish a verified empty PR list from a failed
request, check the API endpoint against the origin host, and disable PR
actions until the connection is verified. Review comments use the PR's
remote commit. Transcript updates coalesce overlapping scroll requests.
The latest debug build still reported both desktop permissions as denied.
The native Xcode runner passed all 84 tests, including live SourceKit.
English and French localization checks passed.

## Duplicate builds and macOS permissions

The old workspace build and a temporary verification app were moved to
Trash with 330 old diagnostic files. The retired remote daemon products
and their local caches were also removed. The current Xcode-built app
was launched directly from Finder after cleanup. Archived source copies,
current app settings, and chat history were preserved.

The workspace and Xcode copies shared `app.talos.macos` but had different
ad hoc designated requirements. System Settings showed Talos enabled,
while the current process reported both permissions denied. Tools now
shows the exact running bundle and a refresh control, and `/doctor` reports
the code-signing team when present. No valid signing identity was available.
Replacing the old record requires macOS authentication.

Compaction now assembles only the requested transcript suffix. A regression
test compares its output with the original rendering across all clipping
boundaries, including a multi-scalar emoji. A synthetic benchmark returned
the same 80,000-character input for both implementations. Git refresh now
loads status and worktrees concurrently from the same workspace and ignores
outdated results after project switches.

The final native build succeeded and all 85 tests passed in Xcode, including
SourceKit. English and French localization coverage passed.

## Live branch push

Git push now uses Talos's bounded process runner, with terminal prompts
disabled and a distinct timeout result. A local bare-remote fixture confirmed
that the named branch and its upstream were the only refs created. In the
native app, Talos pushed a separate synthetic branch to the private GitHub
fixture. GitHub returned the expected file on that branch, and the local
branch tracked the new upstream. The native build and all 86 Xcode tests
passed, including SourceKit. The Talos-only macOS permission reset still
awaits local authentication.

After local authentication, the old Talos entries were removed and the
current bundle was added back under Device Control and Data Access and
Screen & System Audio Recording. Talos reported both granted after a full
quit and relaunch of the same build. In live chats, the computer tool
captured a 160 × 120 point region as a 320 × 240 pixel image and completed
an approved pointer move. Permission continuity across rebuilds and
application-specific Safari and Blender workflows remain unverified.

## Replacement verification and duplicate cleanup

| Area | Result | Remaining check |
| --- | --- | --- |
| Native build and launch | Xcode built the updated app, and the retained bundle launched | The restricted shell cannot start the Swift macro plugin sandbox |
| Core coding, sessions, and recovery | All 86 tests passed in native Xcode, including SourceKit. The suite covers real file edits, patch undo, large process output, cancellation, terminal state, Git worktrees, compaction, and restart recovery | A real multi-day model run with interruptions is still pending |
| GitHub, MCP, and plugins | Prior live checks verified a private fixture push, draft PR, inline review, and Context7. The suite covers local plugin dependencies, catalog signatures, and MCP cancellation | Full live provider, plugin, OAuth, sampling, and remote transport coverage is pending |
| Safari | Talos opened a local 48-row form and selected row 37. It reported successful typing without changing the field. It also returned text from the browser chrome | Browser reads now start inside the page and typing verifies the actual field value. The updated build needs both macOS grants before the live retest |
| Blender and desktop | Earlier live checks verified Retina region capture and pointer events. The Blender command-line fixture crashed on this Mac | End-to-end Blender editing, multiple displays, and input recovery are pending |
| Localization | English and French static checks, eight validator tests, and all 64 compiled plural-format checks passed | Full live French and VoiceOver traversal on the updated build is pending |
| Semantic search | All 15 held-out queries had an acceptable first result. The authored suite found 19 of 20 first results and all 20 in the top three. File-level frequency now counts each token once per file | The authored test for tool approval resolution still ranks the view first and the implementation third |
| CI | The workflow now builds the macOS app on the macOS 26 runner and no longer calls removed schemes | The hosted workflow has yet to run on this diff |

Activity Monitor showed that the duplicate process came from the old
`Documents/ChatGPT/Talos/source` build. That process and its generated
products were removed, along with another temporary macOS build, retired CLI
artifacts, and both Talos installs on the test simulator. The old iCloud
checkouts were evicted from local storage. One contains a branch and local
edits absent from the active repository. The current Xcode bundle remains the
only runnable Talos bundle found in the accessible locations scanned.

## Desktop permission and Safari retest

Both stale privacy entries were replaced with the rebuilt Xcode bundle.
After relaunch, Talos reported Accessibility and Screen Recording granted.
Safari independently showed assembly 37 selected in the disposable form.
The local model claimed to finish the full workflow after only three tool
calls. A separate approved typing call returned a foreground activation
failure, and Safari confirmed the field stayed empty. The fallback now
yields activation to the browser before waiting for it to take focus.
That source change still needs a live retest on a rebuilt bundle.

## Live focus retest and browser targeting

The next native build passed all 86 XCTest cases, including SourceKit.
After replacing the stale macOS privacy entries, Talos filled the selected
fixture field with `Cedar`. Safari independently showed the updated value.
The submit click did not complete. A later read exposed that browser
selection could fall through to a standalone web app with a browser-like
bundle identifier. The tool now selects supported browser bundles by exact
identifier. When a caller supplies `expected_url`, a mismatch fails before
the tool can return page content or create a usable snapshot. The regression
covers different hosts and queries and equivalent local file paths.

The authored search benchmark remains at 19 of 20 first results and 20 of
20 within the top three. The held-out benchmark has 15 of 15 acceptable first
results. The eight localization validator tests and 64 plural-format checks
passed.

## Live Safari submission and Blender activation

The final native build passed all 87 XCTest cases, including SourceKit and
the browser target regression. After the privacy entries were refreshed,
Talos found the Apply button on the expected fixture URL and used that
snapshot to click it. Safari displayed `Verified 37 / Cedar` in both the
window title and page status. A separate live read with a mismatched URL
failed without creating a snapshot.

Talos initially failed to activate Blender's untitled startup scene. The
desktop tool now tries cooperative activation and falls back to requesting
activation through Launch Services. It verifies the original process is
frontmost before reporting success. The live retry succeeded. A later
independently approved Escape action was rejected by the focus guard
because Blender was no longer frontmost. This confirms the guard prevents
input from reaching another app, and the complete Blender editing workflow
still needs verification. Both desktop permissions were restored and
verified on the final build. An elapsed multi-day run and complete hosted
provider and connector coverage also remain open.

## Desktop input after approval

A guarded keyboard action can now resume after its approval sheet brings
Talos to the foreground. Talos records the intended foreground process
before showing the sheet. It can restore that same running process, then
send input directly to it. A different app taking focus or the original
process restarting causes the action to fail. The change covers approved
desktop key and typing actions.

The full app built in Xcode and all 88 native tests passed. The added test
covers the focus decision, including an unrelated foreground app, a missing
target, and reuse of the original process ID. The live Blender
approval-to-input sequence remains unverified on this revision.

## 12 December 2026 — conversation and recovery checks

The macOS app built in Xcode. All 93 native tests passed, including the
Swift language server check skipped in the restricted shell. The French
catalog and UI coverage checks passed, as did eight localization tests
and 64 plural-format checks.

- Opening an old chat in a missing temporary folder displayed a warning.
  A controlled draft survived switching to that folder, attempting to send,
  and switching back to the Talos project. An earlier trial showed unexpected
  input in the text field. The controlled repeat did not reproduce it.
- In Agent mode the local model requested an unnecessary shell command
  for arithmetic. Declining paused the run. The paused state and denial
  persisted across relaunch. The model also printed a purported result
  before execution. Only the tool record establishes whether a tool ran.
- In a fresh Chat only session the same model returned 42 directly for
  19 + 23, including after Retry. Parser tests check that a valid tool
  fence remains literal text. Chat only controls model-generated calls.
  Explicit slash commands and configured lifecycle hooks remain separate.
- Automated checks cover missing folders, persisted mode and activity
  metadata, and stopping repeated identical failures. Live queue recovery
  during hook failure and interrupted edits still need stress testing.

On first launch the new ad hoc build reported neither Accessibility nor
Screen Recording granted. No valid code-signing identity was available.
The previous build's successful desktop tests do not establish that the
new executable can control Blender.

## 12 December 2026 • macOS follow-up

The Debug app built in Xcode. All 106 native tests passed with no skips.
The shell runner skipped one integration test and had no failures.
Localization checks covered 720 interface strings, eight Python tests
and 64 plural cases. Semantic search returned the expected first result
for 20/20 standard queries and an acceptable result for 15/15 held-out
queries, including the primary result for 12.

### Live checks

- Rebuilding with ad hoc signing repeatedly left both switches enabled in
  System Settings while the app reported no access. Re-registering the
  exact rebuilt bundle restored both grants. Talos confirmed Accessibility
  and Screen Recording on the last build. Repeat after changing signatures.
- In a disposable Python project, the original order-preservation check
  failed. With explicit tool instructions, Qwen wrote the fix and ran the
  verifier in separate chats. The terminal record matched all three passing
  checks. Independent checks passed for mixed types and a million-item
  generator. The autonomous attempt did not produce the fix.
- Talos activated Blender 5.2.3 and sent a targeted Escape after approval.
  The splash was gone and the untitled default scene was intact. On the
  final build the first key request failed the foreground check, then Qwen
  activated Blender and retried successfully. Both actions had completion
  records. The request supplied the exact calls. No modeling task was verified.
- Dolphin repeatedly imitated tool results and the run paused. Qwen also
  claimed a keypress after activation alone. The result check catches
  unbacked protocol lines outside code fences. It cannot verify ordinary
  prose or infer that a successful action satisfied the whole request.

### Remaining release checks

Use a stable signing identity and verify access across an upgrade.
Run unscripted coding, browser, Blender and GitHub/MCP tasks with a
connected tool-capable provider. Verify state independently after each
task. Exercise multi-day goals through sleep, relaunch, compaction and
network loss. Recheck queue recovery and cancellation during writes.
The current results do not establish parity with Codex.

## 12 December 2026 • Goal verification and approvals

The 20:33 Xcode test run passed all 113 tests, with zero skips, warnings
or failures. The command-line run passed 112 and skipped one. Xcode also
compiled the updated AppModel and ContentView individually. The installed
app was left in place to preserve its privacy grants. This run did not
exercise the new interface in a linked app.

The new regressions cover real file edits and unrelated reads, restoring
pending checks after serialization, separate browser and desktop checks,
legacy checkpoints, moving a goal to another project, repeated premature
completion and all supported language-server edit aliases.

A goal needs a completion report and a recorded observation. A successful
command can satisfy a workspace check even when it did not test the right
thing. A screenshot records a capture, not proof that the UI is correct.
The checks cannot establish whether the model attempted every requested
step. Ordinary chat does not use this goal completion rule. Live autonomous
coding and desktop work still need independent outcome checks.

## 12 December 2026 • Authentication and live agent checks

OpenCode Go returned HTTP 401 on a synthetic request. A separate native
request to the documented chat endpoint indicated expired authentication.
Neither request established hosted coding ability. Qwen ended without a
successful write, including with file contents provided. Gemma listed the
directory and later returned an empty response. The fixture remained
unfixed. These live trials were removed from the routine offline suite.

Provider models now refresh from session credentials. Loading a saved key
requires an explicit action in Providers. The OpenCode login option reads
the existing login into memory for that session. It does not update or
remove the saved Keychain item. MCP background queries require a
noninteractive context and abort if the system cannot provide one.

Two model refreshes and opening Providers showed no authentication dialog
on the first revised build. The final build also started on a local model.
Mac automation timed out during the final refresh recheck. The 22:59 native
suite passed 114 tests with no skips or warnings. The shell run skipped one
integration test and had no failures. Desktop grants need checking again
after ad hoc rebuilds.

## 2026-12-13 — Stream completion and queued work

Xcode built the Talos macOS app and passed all 119 tests with no skips or
warnings. Five new tests cover incomplete hosted streams containing tool
text, provider errors, usage events, queue destinations after reload and
conversation reset. Hosted events came from fixtures. No live cloud request
was made. The shell suite skipped SourceKit, which passed in Xcode. The
shell app build failed at icon export. The native Xcode build succeeded.

Localization checks passed for 733 UI strings, eight tests and 64 plural
formats. After reopening Talos, refreshing the model picker showed three
local models and kept the previous selection without a Keychain dialog.

## 2026-12-13 — Long conversations and MCP discovery

The native Mac app build succeeded at 16:42. The shell suite ran 123 tests
with 122 passes, one SourceKit skip and no failures. Computer control timed
out while switching schemes. The earlier 119-test Xcode result predates
these changes. Localization coverage found no missing French strings among
734 UI literals. All 64 plural format checks passed.

The new fixtures check chronological coverage of 10,000 historical messages,
the latest correction and attachment after reload, Unicode page boundaries,
two million-character tool results, active steps from a 1,002-step plan,
and search plus schema pagination across 1,000 MCP tools. Discovery does
not execute a server call or count as goal verification. Conflicting MCP
names fail closed.

The tests check the input to summarization, not the quality of summaries
from a live model. The context budget estimates text tokens and uses 16,384
tokens for an unknown window. Image costs and provider-specific tokenization
can differ. The existing 256-round goal pause remains. Live multi-day and
cross-provider comparisons remain unverified.

## 2026-12-18 — Goal recovery and repeated reads

The final Xcode test result contains 128 tests, zero failures, zero skips
and zero warnings. The shell run passed 127 and skipped the SourceKit
integration. Xcode built the macOS app and the running Tools picker showed
64, 256, 1,024 and 4,096 with 256 selected. Xcode separately offered a
project settings upgrade. No migration was applied.

Fixtures simulated a 4,096-round budget with repeated checkpoint reloads,
replaced a workspace at the same path and changed the server address.
Repeated static reads stopped at three cycles. Changing results and
background job polls continued. A separate subagent read 23 distinct large
files while keeping recent context bounded. These tests do not establish
multi-day live performance or parity across model providers.
