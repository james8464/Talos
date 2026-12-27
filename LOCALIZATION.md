# Localization

Talos ships English as the source language and **French** as its supported
non-English localization. Both languages are covered by automated checks and a
live accessibility traversal. The earlier traversal predates the project-sidebar
refresh; current project labels also have catalog and source coverage checks.

The catalog lives at `apps/macos/Talos/Localizable.xcstrings` and compiles into
`Talos.app/Contents/Resources/fr.lproj/Localizable.strings`.

## Coverage

French currently covers:

- Sidebar: search prompt, New chat, project groups, pin/move/rename actions,
  archived controls, project header copy, and empty state.
- Welcome screen, composer, transcript states, tool cards, inspector, and
  command palette.
- File, Chat, Model, View, and Help menus; the menu-bar extra menu.
- Rename/delete dialogs, approval sheet, hook-trust prompt, provider editor,
  recent documents, MCP elicitation and sampling, MCP app shell, worktree sheet,
  project browser, Git panel, and Quick Switcher.
- All Settings pages: General, Projects, Models, Providers, Tools, Profiles,
  Hooks, Memory, Chronicle, Policy, Skills, Plugins,
  MCP, Remote, Appearance, Usage, Advanced, and About.
- Accessibility labels and help text on the audited controls.

Provider names, model identifiers, paths, user content, shell commands, and
technical tokens such as `JSON-RPC` or `Authorization: Bearer` stay in English.

## Try it

```sh
defaults write app.talos.macos AppleLanguages -array fr
defaults write app.talos.macos AppleLocale -string fr_FR
killall cfprefsd 2>/dev/null
killall Talos 2>/dev/null
open apps/macos/.build/Build/Products/Debug/Talos.app
```

To return to English:

```sh
defaults delete app.talos.macos AppleLanguages
defaults delete app.talos.macos AppleLocale
killall cfprefsd 2>/dev/null
```

## Automated tests

```sh
make localization-check      # catalog completeness and placeholders
make localization-coverage   # source scan for untranslated UI literals
make localization-eval       # live French AX traversal; needs Accessibility
make localization-test       # validator regression tests
make localization-format-eval # compiled English/French plural formatting
make test                    # parser and interaction unit tests
make check                   # localization checks + build + unit tests
```

`localization-check` validates every translatable catalog entry, including
plural variants, review state, argument types, and positional placeholders.
Technical strings and brands explicitly marked **Don't Translate** are excluded.

`localization-coverage` scans SwiftUI call sites, multiline conditional titles,
fallback strings, and explicit localization wrappers. It also rejects literal
conditional titles passed as plain `String`, which bypass SwiftUI localization.

`localization-test` exercises the validator against missing translations,
changed or reordered arguments, escaped percent signs, and incomplete plurals.
`localization-format-eval` compiles the catalog and checks 64 English/French
count labels through Foundation, including zero, one, two, and 21. It does not
launch the app or change preferences. System microphone and speech permission
text is localized separately in `fr.lproj/InfoPlist.strings`.

`localization-eval` launches the app with `AppleLanguages=fr`, creates a task,
checks the main window, menu bar, rename/delete, Quick Switcher, Help, Project
Browser, Git panel, approval, MCP elicitation/sampling, recent documents,
provider editor, hook trust, MCP app, and worktree sheet, then visits all 20
Settings pages. It fails on English UI strings, missing French labels, or
unlabeled controls.

Current validation (28 November 2026):

- Catalog: 870 French translations, 10 explicitly non-translatable technical
  entries, zero failures.
- Source scan: 687 UI literals, zero missing French entries or detected plain
  conditional strings bypassing localization.
- Eight validator tests and 64 compiled plural-format checks pass.
- Manual French smoke test: main window, menu titles, General and Advanced
  settings, and clear-history confirmation. The confirmation was cancelled;
  saved tasks were preserved. Temporary launch arguments were removed after
  testing, without changing the user's language defaults.
- Native Xcode build: zero compiler warnings/errors; 17 app unit tests pass.

The broader live AX traversal above has not been rerun for this revision.
Xcode 27.2 still emits an untraced negative-view-geometry diagnostic and
AppIntents service-connection messages in this environment. The settings
publication and invalid model-picker selection runtime warnings no longer
appeared in the tested navigation flow. These remaining diagnostics are not
suppressed.

French copy was authored for this project with machine assistance and reviewed
for UI consistency; a native-speaker review is still recommended before shipping
broadly.

## Adding a language

Only English and French are supported today. Adding another language means
adding a localization set to the String Catalog and extending the live
traversal’s page titles and required labels. No source changes are required for
strings that already use `Text`, `Button`, `Toggle`, `Picker`,
`accessibilityLabel`, or explicit `String(localized:)`/`LocalizedStringKey`.
