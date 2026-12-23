# Everything Tako does

The full tour. The short version is in the [README](../README.md); how it works inside, the `ht` command and the keyboard are in [internals](internals.md).

## See every agent at a glance
- **Sidebar of agents, grouped by repository.** Each card shows the agent's state (working, waiting on you, done, failed), what it's doing right now (`Bash: pnpm test`, `Edit: src/auth.ts`), its own status line, Claude's todo progress (`3/5 · Writing migration`), branch, test result, and cost.
- **Stable positions.** Cards never reorder when states change, so ⌘1–9 and muscle memory keep working. Attention is shown, not sorted.
- **Grid, split, or focus.** Every live terminal as a tile (⌘⌥3), the last two side by side (⌘⌥2), or one (⌘⌥1). ⌘⏎ zooms a tile.
- **Resize anything.** Drag the gap between two tiles to resize them; it snaps to halves and thirds, and double-clicking evens that split out again. ⌥⌘0 evens out every tile. Split and grid each remember their own arrangement across launches.
- **Arrange it your way.** Drag a tile by its header: a preview shows where it lands. Drop it on half of another tile to split that tile, on its center to trade places, or along a canvas edge for a full-height column or full-width row; Esc cancels. ⌃⌥ + an arrow sends the selected tile to that side. A tile popped into its own window has a *Snap* menu (halves, quarters, fill) and *Dock Back*; dragging it to a screen edge uses macOS's own tiling. Minimize a tile (⇧⌘M or the – on its header) to park it: it stays in the sidebar marked *Parked*, and a click brings it back. The tiles always get the whole canvas; with the sidebar hidden, a small pill in the canvas's corner lists your servers and parked tiles.
- **Close to hide.** The red close button hides the window and leaves agents running; the Dock or the menu bar brings it back. ⌘Q quits.
- **Since you left.** Come back to an agent and a banner sums up what happened: edits, commands, approvals, tests, and the final answer.
- **Standup.** ⌥⌘J (or *Standup* in ⌘P, or ⌥-click the waiting badge) lists every agent, needs-you first: state and for how long, current action, todos, diff, blocker and cost. Click a row to go there.
- **Startup, in plain sight.** A new agent's card says *Starting…*, then *Waiting on folder trust* with the answer button, or *Exited* with its reason and last lines and a Restart button, and flags one that keeps crashing. It disappears once the agent is ready.
- **What the Mac is spending.** The machine button at the end of the sidebar's footer shows Tako's own memory and its trend, the browser, the agents' total with the top three, memory pressure, MCP helpers, and processes Tako started that nothing owns any more, with Stop and *Run Doctor*. It turns into a gold *Tako N GB* tag when Tako itself gets heavy.
- **Shapes, not just colors.** Each state has its own symbol (a half-filled ring for working, `!` for needs you, a check for done, an octagon for failed, a moon for asleep), so the sidebar reads without color.

## Start agents the way you want
- **Quick Ask from anywhere.** ⌃⌥Space in any app opens a floating task field; Return starts an agent on it in its own worktree without leaving what you were doing. Drop files or images on any message field to attach them.
- **Several agents on one task.** The sidebar composer can hand a task to Claude, Codex, or several of each at once. Each gets its own worktree and a *Racing* tag; compare their results side by side in the grid, then right-click the best one → *Pick This One* to commit and merge its branch and close the others (their branches stay).
- **Permissions, model and effort per agent.** *Ask First*, *Accept Edits*, *Plan* or *Full Access*, translated to each CLI's own flags (`--permission-mode` for Claude; approval and sandbox flags for Codex). Pick a model from the CLI's own list (or type a name) and, for Claude and Codex, one of the effort levels it takes; the choice is remembered per project. Leave them on *Default* and the agent's own config applies. The card shows the model an agent is on now, and right-click ▸ *Change Model…* opens the CLI's own picker.
- **Plans you approve.** An agent in plan mode shows *Plan ready* on its card with *Approve Plan* and *Keep Planning*; the inspector's Plan tab shows the whole plan.
- **Fork a conversation.** Right-click a Claude agent → *Fork Conversation* starts a new agent that continues from this point (`--resume --fork-session`); the original carries on unchanged.
- **Or ask Sumi.** The Tako mark in the window's corner (⌃⌘O) opens Sumi: tell it what to start, arrange or watch ([below](#sumi)).
- **Reopen closed agents.** Closed agents with a conversation stay under *Recently closed* in the sidebar (and in ⌘P), one click from resuming.

## Sumi
One agent behind the round Tako mark in the window's bottom-left corner. Click it, or press ⌃⌘O, and its terminal opens in a panel floating over the window; it stays open while it works. It runs on Claude Code (Codex if that's the only one you have) with the CLI's own default model; switch the model in its header, and the CLI there or in Settings. It runs in its own folder (`~/.tako/organizer`) with full access, because its work spans every project, and reaches each project by absolute path. Its own Tako tools run without a prompt, and the app still checks each call.
- **Start agents anywhere.** `start_agent` starts Claude or Codex in any folder, each in its own worktree, up to five on the same task at once. What it starts shows on screen together: one fills the view, two or three sit side by side, more go in rows of three.
- **Arrange the window.** Focus, split or grid, or an exact shape (*"@api big on the left, @web over @fix on the right"*). Save an arrangement by name and bring it back later (*"show me the review layout"*), or pop terminals into their own windows to put one on another screen.
- **See the desk.** `standup` reports every terminal in one compact call: state and for how long, current action, todo progress, diff against its base and uncommitted files (read fresh from git), the last test run, cost and context, the last turn's summary, blockers (waiting on you, failed, idle with uncommitted work), files it shares with another agent, the plan, steward warnings and account limits.
- **Chain work.** `watch_terminal` leaves a note on an agent (`repeat` for every turn); when it finishes (or fails, or exits), Tako messages Sumi with the agent's summary, its diffstat and any failing tests, and your note, and Sumi acts on it. Agents Sumi follows also report a server crash or a wait on you that runs past 5 minutes. An agent waiting on a job it started in the background isn't reported as finished. Questions, failures and steps Sumi waits for arrive at once; other news gathers for up to a minute, so Sumi wakes once for all of it. Steward warnings wake it only when memory is short or an agent runs away; standup lists the rest. Watches, handovers and Phone Mode survive a restart of Tako.
- **Run a plan.** `plan` keeps a task board across restarts (`~/.tako/organizer-plan.json`): tasks with an owner or a folder, dependencies and a brief. When a task's dependencies are done, Tako sends the brief to its owner or starts an agent for it; when the owner finishes the turn the task ran in, the task is done and the next ones start. Sumi hears each step.
- **Handle waits you hand it, only when you ask.** *"Handle @api's questions until it's done"*, *"answer @web's next 3 prompts"*, or *"watch @db for an hour"*, with a note like *"prefer pnpm"*. While it lasts, the card shows a **Sumi** tag and that agent's questions and permission prompts go to Sumi instead of you. It answers questions with a message or by picking an option, and permission prompts with approve or deny, never *Always*. Recursive deletes and chmods, piping a download into a shell, `sudo`, `git push`, `reset --hard` and `git clean`, deploys, publishing a package, dropping tables, anything touching secrets or credentials, force-kills, writes outside the agent's workspace, folder trust (unless you say yes) and sign-in are left for you. If it doesn't answer within 90 s, you're notified as usual. Every answer it gives is noted in the agent's timeline.
- **Resume past work.** `session_history` lists closed sessions with what they did and how they ended; `reopen_session` resumes their own conversations, several at once in a grid. It can also resume a Claude or Codex conversation Tako never ran, by its session id.
- **Remember.** `remember` and `recall` keep bounded, structured memory (`~/.tako/organizer-memory.json`): per project its stack, test, build and run commands and conventions, your preferences, and lessons. `start_agent`'s reply carries what it knows about the project and the commands Tako detects there, so the brief it writes can use them. Open threads and handoffs go in `~/.tako/organizer-notes.md`. When its context is more than 60% full it starts a fresh conversation and picks up with standup, plan and recall. Switching between Claude and Codex keeps all of it.
- **Learn your answers.** Your own approve, *Always* and deny answers are remembered per project (the repository, so every worktree shares them). A wait handed to Sumi shows your past answers, and a request you chose *Always* for in that project is answered the same way without waking Sumi, even in a new worktree where Claude would ask again. A shell command is matched on its exact arguments (approving `npm run test` never covers `npm run deploy`), and commands that can hide what they run (env prefixes, paths, pipes and chaining, interpreters and wrappers like `bash`, `python`, `npx`, `sudo`) are never learned, nor are risky requests.
- **Step in.** It can stop an agent's turn the way Esc does, then tell it what to do instead.
- **Ask about the machine.** *"Why is my Mac slow?"* `machine_status` shows what the steward sees. It changes the steward's policy (*"no more than 4 agents at once"*, *"keep @api at full speed"*) only when you ask.
- **Close what's done.** You confirm each close.

## Phone Mode
<img src="images/phone-mode.png" alt="The Phone Mode popover: Phone Mode is on, Remote Control since 2:30 PM, ordinary requests are allowed and questions and risky ones come to you, with a Turn Off button" width="300" align="right">

For when you step away. Phone Mode rides on Claude Code's Remote Control, so it's there while Claude runs Sumi. Turn it on from the toolbar's Phone Mode button, or tell Sumi you're heading out; Sumi's session opens to the Claude app on your phone and you talk to it there.
- **Ordinary requests don't wait.** Tako approves agents' routine permission requests itself, using the same guard as above.
- **Everything else comes to you, through Sumi.** Questions, plans, and risky requests go to Sumi the moment they happen, by @name, and Sumi asks you on your phone. It can pick a question's option, trust a folder once you say yes, sign a signed-out Codex in with a device code you enter on your phone, or stop an agent.
- **Nothing silently stuck.** A wait nobody answers reminds Sumi every 90 s, up to three times, and then goes to the Mac as usual. Tako's own confirmations, like starting a server, are skipped, since you asked from your phone.
- **Back at the Mac,** turn it off from the same button or tell Sumi you're back.

## Tako Link
Message a friend's Tako on the same Wi-Fi, Sumi to Sumi. Off by default: until you turn it on in **Settings ▸ Link**, Tako neither listens nor looks, so macOS shows no network prompts.
- **Pair once.** Takos on the network find each other (Bonjour, `_tako._tcp`). Click *Pair* on your friend's name and both screens show the same 6-digit code; compare, then *Confirm*. Where Bonjour can't reach, `ht link add host:port`.
- **Talk through Sumi.** *"tell Alex: back in 10"* or *"ask Alex: is your /auth endpoint ready?"*. Your friend's Sumi gathers what it needs from their agents and drafts an answer.
- **Nothing leaves without a yes.** Only your exact words after `tell|message|ask|answer <name>:` go out on their own, once each. Anything Sumi writes itself waits on a card with the exact text and *Send · Edit · Deny*, and tokens and keys are blocked before anything is sent.
- **A friend is never you.** Their messages reach Sumi marked as theirs: they can't approve a request, start or close an agent, or count as your turn.
- **Encrypted, logged, limited.** Each pairing has its own keys; every connection is mutually authenticated with forward secrecy, and tampered or replayed frames close it. Receipts tell you a message actually reached your friend's Tako. `events.jsonl` records who, what kind and how big, never the text; 30 messages a minute and 32 KB each.
- **For now,** both Takos must be open and on the same network.

## The steward
Keeps the Mac responsive while agents run, without a model. On every inspector tick it measures each session's process tree: footprint (what Activity Monitor calls Memory) and CPU, shown as *Resources* in the inspector.
- **Priority.** A session is *focused* (on screen, selected, pinned, or Sumi), *working*, *waiting* on you, or *idle*. Hidden waiting and idle sessions run at macOS background priority (`PRIO_DARWIN_BG`), and so do hidden working ones when the Mac's thermal state is serious or worse. Bring one on screen and its whole process tree is restored at once. Chromium's helpers are left alone so browser panes don't stutter.
- **Admission.** When macOS reports memory pressure, a new agent from Sumi or another agent waits until there's room for a typical agent (the 75th percentile of the agents you're running, plus 20%), then starts in order. Whoever asked hears *"queued: memory is short"* right away. Ask Sumi to cap how many agents work at once.
- **Sleep.** With *Put idle agents to sleep* on (Settings › General; on for new installs, off if you upgraded), an agent that has been idle for 10 minutes, with its own work quiet, quits its CLI to free its memory, even in a tile that's on screen. The tile keeps its last screen and the card shows a moon. The next message or keystroke, or *Wake* from its menu, resumes the same conversation in the same tile. Agents that are selected, pinned, mid-dialog, have text typed, queued messages, or subagents and background shells running stay awake. *Sleep* in an agent's menu does it by hand.
- **Heavy jobs.** `ht heavy -- <command>` waits for one of a few slots, then runs the command: half your performance cores, halved again under memory pressure or heat, one when critical. A slot frees when the command exits. While it waits it says every 20 s that the command hasn't started, how many are ahead and what is running, so run it in the background where a shell limits how long a command may take. If Tako isn't reachable the command runs right away, so it's safe in scripts, Makefiles and your agents' instructions.
- **Warnings.** Memory reaches Sumi only when it matters: a session over 3 GB while macOS reports memory pressure, one that grows to 1.5× its own usual size (and at least 2 GB), or one over 12 GB. An agent idle for 5 minutes while its child processes keep burning CPU is a runaway. Otherwise the numbers just update in the inspector. A disk with under 10 GB free, and again under 3 GB, shows in the sidebar's footer with what Tako itself could free: worktrees with nothing left to lose and closed agents' checkpoints. The steward never acts on a warning alone: it goes to Sumi, which checks the agent and tells you, and restarts or closes it only with your go-ahead. Tako watches its own footprint too, and logs it hourly.
- **Scrollback.** Each terminal keeps at most 10 MB of scrollback (Ghostty's own default), even if your Ghostty config asks for more; smaller settings apply as written.

## Answer approvals from anywhere
- **Real approvals, not keystrokes.** Tako installs Claude's `PermissionRequest` hook (per launch, never in your global settings). The moment an agent asks, its card shows the exact command with **Allow / Always / Deny**. Always saves the rule Claude suggested, and Deny can carry a reason the agent sees. Claude's own dialog still works in the terminal, and whichever answer comes first wins.
- **From the notification banner.** Allow or Deny straight from macOS notifications. The menu bar shows the waiting count.
- **Codex:** each Codex agent runs a private `codex app-server` on 127.0.0.1 behind a random token, and its terminal attaches to it with `--remote`, so Codex looks the same as ever. Tako follows the conversation as a second client: command and file-change approvals arrive straight from Codex and land on the card, the notification and Sumi like Claude's. Answering in either place closes the other, and **Always** saves Codex's own rule. If the server isn't up within 5 s, Codex starts the old way, and approvals go through its `PermissionRequest` hook instead (or the numbered option on screen, with hooks turned off).

## Review the work
- **Ready for review.** When an agent finishes with changes, its card shows *Review +128 −41*. The inspector (⌥⌘R) shows the diff.
- **Any scope.** All changes since the branch left its base, only what's uncommitted, or exactly one turn. Unified or side by side, with whitespace changes hidden if you like.
- **Comment on lines.** Double-click a diff line to comment; *Send comments* delivers them to the agent as one message (queued if it's mid-turn).
- **Finish it.** Commit with a message your own Claude Code (or Codex) CLI drafts from the diff, following the repo's style; push; open a PR with a written title and description (via `gh`); merge into the base branch (refused if the main checkout is dirty or on another branch); or archive the worktree. Archiving commits leftover work to the branch first, so nothing is lost.
- **Open in your editor.** ⌥⌘O, the editor button in the sidebar footer, or any file's context menu opens the workspace in Cursor, VS Code, Zed, Xcode, JetBrains IDEs and others, whichever you have; the last one used becomes the default.

## Turns and checkpoints
Every agent turn in a Git workspace is checkpointed: a snapshot when the prompt goes in and another when the turn ends. Snapshots are hidden commits under `refs/kuronami/<session>/`, built in a throwaway index, so your index, HEAD, branches and stash are never touched and ignored files are left out. Files over 5 MB that Git doesn't track are left out too, so renders and models don't fill the repository; a turn's diff says when one changed. A closed agent's checkpoints go 7 days after it closed, or sooner if closed agents' together pass 2 GB in one repository.
- **See one turn.** The Activity tab lists turns; *Changes* on any of them shows exactly what that turn did.
- **Revert files to before a turn.** From that turn's diff, *Revert Files…* puts the files back. The conversation isn't changed; the agent is told so it re-reads before editing. Every revert snapshots first, so *Undo Last Revert* brings everything back. A revert never deletes or overwrites a file Tako has no copy of: it leaves it and names it.

## Steer without switching terminals
- **Follow-ups.** The Activity tab has a message box. While the agent works, messages wait in a queue and go out one per turn; *Send Now* steers the current turn instead. Queued messages show on the card and can be sent early or removed.
- **Continue after a rate limit.** When an agent stops on a usage limit, its card names the limit and offers *Continue on* another of your accounts, or *Continue at 3:40 PM*, with the date when that isn't today. A scheduled continue survives restarting Tako, and is dropped if the agent has started working again.

## Project actions
The play button in the sidebar footer (and ⌘P) runs your project's commands. Tako detects them from `package.json` scripts (with your package manager), `Cargo.toml`, `Package.swift`, `go.mod`, `pyproject.toml` or a `Makefile`, or you list them yourself:
```json
{ "actions": [
    { "name": "Test", "command": "pnpm test" },
    { "name": "Storybook", "command": "pnpm storybook --port $PORT", "icon": "book", "server": true }
] }
```
Servers start on the agent's own `$PORT` and show under *Servers and shells* in the sidebar; other commands open a shell tile that keeps the output. Running an action again restarts it.

## Isolated workspaces
- **Quick dispatch.** Type a task in the sidebar's *Ask a new agent…* field and press Return. A new agent starts on it, auto-named from the task, in its own git worktree.
- **Claude's native worktrees** (`claude --worktree`) for Claude sessions: Claude blocks writes back into the main checkout and copies `.worktreeinclude` files (like `.env`). Codex gets a worktree under `~/.tako/worktrees` with the same files copied in.
- **Per-project dev setup.** Add `.tako.json` to a repo (`.hyperterm.json` is still read when there's none):
  ```json
  { "setup": "pnpm i", "dev": "pnpm dev --port $PORT", "ports": [4100, 4199] }
  ```
  Each new workspace gets its own port (`$PORT` and `$HT_PORT` in the agent's environment), and a labeled dev-server terminal starts next to it.
- **Clean up** (Terminal → *Clean Up Worktrees…*) lists agent worktrees with merged/unmerged status and archives the leftovers.

## Browsers agents can drive
- **Real Chromium inside Tako.** Browsers are sessions like terminals: labeled (`@api-web`), in the sidebar under their agent, tiled in split and grid, and restored where they left off. ⇧⌘B opens one, on the selected terminal's dev server when it has one.
- **Every agent gets its own.** An agent's first browser action opens `@<agent>-web` next to it, and its tools act on that browser by default, so parallel agents never fight over a page. `list_pages` names every Tako browser by label, and an agent can use another one by passing its page id. `new_page` opens an extra tab: another browser the agent owns, shown under it in the sidebar and made its default page. `close_page` closes only tabs the agent opened, never its first browser or another agent's.
- **Watch and step in.** The tile shows who is driving (`@api · click`), and you can click, type, and log in yourself at any time.
- **Your logins, if you want them.** *Import Chrome Logins…* (in a browser's ⋯ menu) copies your Chrome cookies into Tako's browser profile, which is kept separate from your own Chrome (`~/.tako/browser`).
- **Scoped by default.** Agents started in Tako use Tako's browsers, not your everyday Chrome. App menu → *Let Agents Use My Chrome* re-enables Claude in Chrome for them.

Agents drive the browsers through [`chrome-devtools-mcp`](https://github.com/ChromeDevTools/chrome-devtools-mcp) (Node.js required), attached to Chromium's DevTools port on 127.0.0.1. Read-only tools (snapshots, screenshots, console, network) run without asking; navigating, clicking, typing, and scripts ask first.

## Agents that talk to each other
Every agent started in Tako gets a `tako` MCP server (tools `mcp__tako__*`; answers Tako learned for the old `mcp__hyperterm__*` names carry over):

| Tool | What it does |
|---|---|
| `list_terminals` | Who's doing what: state, summary, ports, branch |
| `send_message` | Message another agent by `@label` (at most 8000 characters; send a file's path for more) |
| `read_terminal` | Read an agent's or server's output, e.g. dev-server logs |
| `set_status` | Post a one-line status to its card |
| `rename_terminal` | Rename itself as the work changes (`@auth-refactor` → `@fix-login`); old names keep working |
| `start_server` / `restart_server` / `stop_server` | Run dev servers in their own labeled terminals, and hear whether they came up. Starting one asks you first; an agent stops only servers it started |
| `start_agent` | Delegate a self-contained subtask to a new Claude or Codex agent in its own worktree. Asks you first; the new agent inherits the parent's account and permission choices, and its result (status, final reply, branch, changed files) goes back by itself |
| `wait_for` | Block until another agent finishes its turn, waits on you or exits, or until a server prints a matching line, instead of polling |
| `agent_changes` | Another agent's branch, commits since its base, changed files and optionally the patch, to review or build on its work |
| `team_board` | A per-repository board shared across worktrees: signed notes for decisions and API contracts (kept in `.git/tako-board.json`), and file claims. A claim on a path someone else holds is refused and the holder is asked to release it; claims show in `list_terminals` and end when the agent exits |
| `server_logs` | A server's output filtered by regex or to errors (with stack traces), and from a cursor so each read returns only new lines |
| `notify_user` | A macOS notification mid-turn, for something you should see now (rate-limited per agent) |
| `task_result` | How an agent's task ended (done, blocked, or a question), a summary and the tests it ran, when its brief asks for it. It goes back with the task's result |

Sumi gets these plus its own: `standup`, `plan`, `remember` / `recall`, `arrange_view`, `save_layout` / `restore_layout`, `detach_terminals`, `watch_terminal`, `session_history`, `reopen_session`, `handle_waiting` / `stop_handling` / `answer_prompt`, `choose_option`, `trust_folder`, `sign_in`, `interrupt_agent`, `phone_mode`, `machine_status`, `set_policy`, and `close_terminal` (you confirm each close, and an agent that is busy or has unsaved work closes only on your word).

Claude sessions are launched as `claude --name <label>`, so Claude's built-in cross-session messaging (`SendMessage`, `@mentions`) uses the same names. Messages wait until the receiving agent is at an empty prompt. They're never typed into a dialog or into something you're halfway through writing. Optional (App menu): deliver messages through Claude's **channels** API instead of typing.

## Usage
The sidebar shows your 5-hour and weekly usage with reset times: Claude's from its statusLine (your own statusline still prints unchanged), Codex's from the session log Codex writes after every turn. Each card shows cost and the inspector shows context use. Every reading shows its age, and an account that hasn't reported yet shows none rather than another's. When an agent hits a usage limit, its card says which one and when it resets, not just "failed", and offers to continue then or on another account.

## Several Claude and Codex accounts
**Settings ▸ Accounts** (⌘,) adds more Claude Code or Codex sign-ins. Each extra account runs from its own folder (`CLAUDE_CONFIG_DIR` / `CODEX_HOME` under `~/.tako/accounts`), the way both CLIs separate accounts themselves. It gets its own login and history, and starts with your settings, skills, and instructions. Pick which account new agents use, or choose one per agent in New Session or with `ht new claude --account work`. Agents an agent starts inherit its account. Every Claude Code, Codex and Antigravity account shows what is used and left of each limit, when it resets and when that was read, and *Refresh Usage* asks each CLI for its own report without using a turn (Claude Code 2.1.273 or later). What a CLI doesn't say is shown as unknown, with the reason. When an agent hits a limit, click **Continue on** your other account on its card (or right-click ▸ **Move to Account** any time): the agent ends, its whole conversation is copied over (subagents, tool results, rewind snapshots and tasks included), and it carries on there. You make every switch; Tako never changes accounts by itself. Claude Code may ask once more before it continues a conversation from another account, and a folder new to that account asks for trust; both show on the card. Project memory and your MCP servers stay behind unless you turn them on for that account. To give a repository its own account, select one of its agents and use *Move to Account ▸ Use … for New Agents in …*. Tako tells you when a Claude sign-in has under three days left. Add only accounts that are yours.
