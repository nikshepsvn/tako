# Security, the ht command, keyboard and internals

[README](../README.md) · [Everything it does](features.md)

## Security model

Tako types into terminals on your behalf, so who may ask for what matters. The control socket (`~/.tako/control.sock`, user-only) identifies every caller from **kernel facts** (peer PID, process ancestry, and macOS's *responsible process*), never from anything the caller claims:

- **You:** processes outside Tako, or inside your own shell/server terminals.
- **Agents:** anything traced to an agent terminal. Agents can message other agents, read agents and servers (not shell scrollback), restart servers, start servers with your OK, set their own status, and rename only themselves (never over a name you chose).
- **Untrusted:** anything that came from inside Tako but escaped its session (backgrounded, double-forked, reparented to launchd). Read-only.

Only you can press keys, answer prompts, type raw text, open shells, or close terminals. That stops one agent from approving another's permission prompt or running commands outside its own checks. Session IDs and tasks typed into shells are validated and shell-quoted, peer messages are stripped of control and escape sequences, and git runs with repo hooks and fsmonitor disabled.

**Browsers.** Agents drive Chromium over its DevTools protocol on `127.0.0.1` only. Scoping each agent to its own browser is a default and a guardrail, not isolation: `chrome-devtools-mcp` sees every Tako browser, and while Chromium runs, any process on your Mac can connect to that port. Every Tako browser shares one profile (`~/.tako/browser`), so a login in one is a login in all, including logins imported from Chrome. Only sign in where you're happy for your agents to act. Agents on cloud boxes are the exception: their browsers share none of your logins and can't open your Mac or its network.

**Limit:** this is a boundary between agents and Tako, not an OS sandbox. An agent you allow to drive other apps (for example via `osascript`) could act outside it. Claude's sandbox mode closes that gap.

## Nothing global is modified

Hooks, the statusLine, the MCP server and permissions are attached **per launch** through wrappers in `~/.tako/bin` (`claude --settings … --mcp-config …`, `codex -c …`). They merge with your settings; your existing hooks keep running. `~/.claude/settings.json` and `~/.codex/config.toml` are never written. Antigravity is the exception: `agy` takes tools only from its own `~/.gemini/config/mcp_config.json`, so Tako adds its `tako` and `browser` servers there. They offer no tools outside Tako, and a server of yours with either name is left alone. Claude agents also get `--no-chrome` per launch, so they use Tako's browsers rather than your Chrome (App menu → *Let Agents Use My Chrome* drops it). Your Chrome profile is only read when you choose *Import Chrome Logins…*. One opt-in menu item writes config, and asks first: channels (`claude mcp add --scope user tako`). Each Codex agent gets its own private app-server, so its hooks and MCP servers stay with that agent; if that server doesn't start, Codex runs with `--no-daemon` instead.

## `ht` CLI

Add `export PATH="$HOME/.tako/bin:$PATH"` to `~/.zshrc` (App menu → *Use ht in Your Shell…*).

```sh
ht ls                                           # label · kind · state · ports · summary
ht new claude --cwd ~/Code/app --worktree --task "fix the flaky auth test"
ht new server @web -- pnpm dev                  # also: codex, shell
ht new browser @docs -- localhost:3000          # a browser session
ht send @api "users.name is now display_name"   # message an agent
ht approve @api   ·   ht always @api   ·   ht deny @api "use a migration instead"
ht read @web -n 50                              # recent output
ht heavy -- xcodebuild test                     # wait for a heavy-job slot, then run
ht key @api down enter                          # press keys
ht layout grid   ·   ht focus @ui   ·   ht restart @web   ·   ht rename @api backend   ·   ht close @scratch
ht doctor                                       # health: hooks, messages, memory trend, crash loops, channels
ht link status   ·   ht link pair Alex   ·   ht link approve <id>   # Tako Link from the shell
ht sumi                                         # start Sumi, as its button does
```

## Keyboard

| | |
|---|---|
| ⌘N / ⌘T / ⇧⌘C / ⇧⌘X | New terminal / shell here / Claude here / Codex here |
| ⌘P | Go to a terminal, run an action, or `@label message` |
| ⌘J | Jump to the agent waiting longest |
| ⌥⌘J | Standup: every agent, needs-you first |
| ⌃⌥ ← → ↑ ↓ | Move the selected tile to that side of the canvas |
| ⌥⌘R / ⌥⌘I | Review changes / toggle inspector |
| ⌃⌘O | Open or hide Sumi |
| ⌥⌘O | Open the selected workspace in your editor |
| ⌘⌥1 · 2 · 3, ⌘⏎ | Focus · split · grid, zoom tile |
| ⌥⌘0 | Even out tiles |
| ⌃⌥Space | Quick Ask from any app: type a task, Return starts an agent |
| ⇧⌘M | Park the selected tile (again to restore) |
| ⌘F, ⌘G | Find in terminal (scrollback included) |
| ⇧⌘B | New browser (on the selected terminal's dev server, if it has one) |
| ⇧⌘O | Open the selected server's port in a preview window |
| ⌘, | Settings: general, accounts, integrations |

## How status is detected

| Signal | Used for |
|---|---|
| Claude hooks: `UserPromptSubmit`, `PreToolUse`, `PostToolUse(Failure)`, `PermissionRequest`, `Notification`, `Stop`, `StopFailure`, `TaskCreated/Completed` | Turn state, the exact request being approved, activity, tests, todo progress, failure reasons |
| Claude statusLine | Cost, context, 5-hour/weekly usage |
| Codex hooks: `SessionStart`, `UserPromptSubmit`, `PreToolUse`, `PostToolUse`, `PermissionRequest`, `Stop`, `Interrupt` | The same as Claude's: turn state, thread id, the exact request being approved, activity, tests |
| Codex `notify` + OSC 9 | Fallback when Codex hooks are off: turn complete (summary, thread id), approval requests |
| The first screen | Folder-trust prompts; Codex's sign-in screen ("needs you: Sign in to Codex") |
| `~/.claude/sessions/<pid>.json` | Corrects a stale "working" after an interrupt |
| Process tree + libproc sockets | Ports, foreground command, an agent quitting back to its shell, server crashes |
| Browser tool calls (through `ht browser-mcp`) | Which agent is driving which browser, shown on its tile and sidebar row |

Hook events are stamped and ordered, so a slow hook can't roll state back. The state machine (`Sources/Tako/Status/StatusReducer.swift`) is a pure function with unit tests.

## Build

Requires macOS 15+, Xcode 16+, XcodeGen and Zig 0.15.2 (`brew install xcodegen zig@0.15`).

```sh
scripts/build-ghosttykit.sh   # once: builds libghostty (Ghostty v1.3.1, ReleaseFast) → GhosttyKit.xcframework
scripts/run.sh                # build + launch the debug app (first build downloads Chromium, ~130 MB)
scripts/install.sh            # optimized build → /Applications/Tako.app
xcodebuild -project Tako.xcodeproj -scheme Tako -derivedDataPath build/DerivedData test
scripts/linux-check.sh        # anywhere with Swift + Git: parse every file, design lint, pure-logic tests
scripts/smoke.sh              # end to end on a hidden copy with its own data: ht, every agent tool, quit leaves
                              # nothing running, restore, log rotation, parent death, the ~/.hyperterm migration
scripts/soak.sh -m 15         # memory soak: fake agents replay real hook traffic; footprint and heap over time
scripts/link-smoke.sh         # Tako Link between two hidden copies: discover, pair, ask, approve, answer
```

Run the test copies' `ht` with `env -u HT_SOCKET -u HT_SESSION_ID -u HT_LABEL` when you're inside Tako: those variables point at the Tako you're in and win over `HT_HOME`. The scripts do this themselves.

The interface is built on one design system, `Sources/Tako/UI/Design.swift`: six text styles, a 4-point spacing grid, three corner radii, sumi-ink neutrals with color from traditional pigments, reserved for meaning, and one motion curve that turns off with Reduce Motion. `scripts/lint-design.sh` fails on raw font sizes, radii or colors anywhere else.

Tako was called Hyperterm until October 2026. An existing install migrates automatically on first launch: `~/.hyperterm` moves to `~/.tako` and stays behind as a symlink to it (so PATH lines, worktrees and saved paths keep working), the CEF cache moves to `~/Library/Caches/Tako`, and Claude channels are re-registered as `tako`. The bundle id (`dev.hyperterm.app`) keeps the old spelling so your preferences and permissions carry over, as do the `ht` CLI (also linked as `tako`) and the `HT_*` environment variables.

Chromium comes from [CefSwift](https://github.com/Rajaniraiyn/CefSwift) (MIT), vendored at a pinned commit in `Packages/CefSwift` with a small message-pump patch. `scripts/embed-cef.sh` runs after each build: it caches the CEF distribution in `~/Library/Caches/Tako/cef` and assembles the framework, the five helper apps Chromium needs, and the app that runs cloud agents' browsers in a process of their own. Agents' browser tools need Node.js (`npx chrome-devtools-mcp`).

## Project layout

```
Sources/Tako/Ghostty  libghostty bridge: runtime callbacks, action router, surface view (input/IME/mouse)
Sources/Tako/Model    LaunchSpec, TerminalSession, SessionSurface, SessionStore (+Hooks, +Approvals, +Browser)
Sources/Tako/Status   StatusReducer, ProcessInspector (identity, ports), Git, Review, Checkpoints, CommitWriter,
                      AgentOptions, ProjectActions, Editors, Workspaces, notifications
Sources/Tako/IPC      control socket server and request handler (permissions)
Sources/Tako/Launch   agent wrappers, per-launch hooks/statusLine/MCP config
Sources/Tako/Steward  resource sampling, background priority, launch admission, heavy-job slots, sleep, warnings
Sources/Tako/Browser  Chromium runtime (lazy start, DevTools port), browser surface and bar, Chrome logins import
Sources/Tako/Link     Tako Link: Bonjour discovery, pairing codes, encrypted channel, Sumi-to-Sumi messages
Sources/Tako/UI       Design (tokens + components), LayoutTree, sidebar, sumi, tiles, inspector, switcher, sheets
Sources/TakoHelper    Chromium helper process (renderer, GPU, utility)
Sources/TakoBrowser   the Chromium of cloud agents' browsers, a process of its own; Sources/BrowserWire is how Tako talks to it
Sources/ht            CLI, hook/permission/statusline entry points, stdio MCP server, browser MCP proxy
Tests/TakoTests       state machine, layout tree, checkpoints (real Git), agent options, project actions, naming,
                      safety, diff parsing, recap
```

## Status

Tako is young and moves fast. On macOS 26 with Claude Code 2.1, it builds from source and passes its 1,241 tests (pure logic, the status state machine, the layout tree, checkpoints against real Git, Codex log parsing, accounts, process lifecycle, the Link protocol, real libghostty teardown), and `scripts/smoke.sh` passes all 54 of its end-to-end checks. These paths are verified live:
- labels and messaging
- hook status
- approvals from cards, notifications and `ht` (Allow / Always / Deny with reason)
- review and diffs
- dispatch into worktrees
- usage telemetry
- channels
- accounts (`ht new --account`)
- the security boundary, tested against key presses, double-fork escapes, environment stripping and shell injection

Browsers are verified by driving `ht browser-mcp` directly: lazy start, per-agent default page, labeled `list_pages`, cross-browser access, `new_page` opening an owned tab, and `close_page` refusing anything but tabs the agent opened. Importing Chrome logins is implemented but not yet verified end to end.

Codex is integrated throughout, but its live paths have had less hands-on time than Claude's. Issues and pull requests are very welcome.

Input handling in `TerminalSurfaceView.swift` and `GhosttyInput.swift` is adapted from Ghostty's macOS app (MIT).
