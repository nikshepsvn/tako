# Tako v3: cloud backend

Status, 2026-12-22: **phases 1 and 2 are built, with limits on cost and loss (see "Limits and recovery as built"); phase 5 is not, of phase 3 the env files, agent setup and local work travel (see "What travels to the box as built"), and of phase 4 only the `ht doctor` checks are.** What was added on 2026-12-22 has been tested offline only (a stand-in for boat's API, stand-in `ssh`, temporary repositories), not yet on a real box. Cloud is **off by default**: every agent runs on this Mac unless its project, or that one agent, is set to Cloud. Sections 1 to 8 are the whole plan, including the parts not built; what exists is under "Phase 2 as built", "Limits and recovery as built" and "What a box may do" at the end.

| Phase | | State |
|---|---|---|
| 1 | Boxes, panes, reconnect, idle stop | Built |
| 2 | Bridge: hooks, status, approvals, messages, Tako's tools | Built |
| 3 | Signing agents in, golden box, syncing skills and `.env` | Env files, agent setup and unpushed work built; signing in and golden box not |
| 4 | Dev ports in the browser, machine popover, `ht doctor` | `ht doctor` built, the rest not (agy's hooks and wrapper came with phase 2) |
| 5 | Local composer, cost in the sidebar | Not built |
| 6 | Move an agent to the cloud and back | Built for Claude; never run against a real box yet. See "Moving an agent" |

## Goal

Tako looks and works exactly like today: same window, sidebar, panes, agent cards, approvals, `send_message`, browser, standup. The difference is where things run. Agents, worktrees, dev servers, builds and tests run on cloud boxes; the Mac only draws terminals and holds secrets.

Done means: you open a project, panes attach in seconds, agents are already signed in, typing feels local, the laptop's memory stays flat no matter how many agents run, and closing the lid does not stop anything.

## What we learned (spikes on 2026-12-17)

- boat.dev box (`default`: 4 vCPU, 8 GB, 79 GB disk, Ubuntu 24.04, $0.036/h per second) comes with `claude`, `codex`, `agy`, `gh`, `git`, `tmux`, Docker.
- Plain `ssh` works (`~/.ssh/ascii_box_ed25519`, endpoint from `boat info`). The host key changes on every resume.
- `tmux` sessions survive disconnects; `ssh -R` works for TCP and for a Unix socket. So the box can reach Tako's hooks and MCP on the Mac without `ht` on Linux.
- Round trip is ~190 ms (boat is Europe only). The box has a public IPv6 address the Mac can reach directly, which is what mosh needs.
- tmux's default 500 ms Escape delay made it feel worse; set to 0.
- Boxes start signed out. boat only signs a box in if credentials are connected to its AI profile or present in the env at `boat new`.
- boat has agent control built in: `boat prompt`, `steer` (message a running turn), `events`, `conversations`, for Claude Code, Codex and Antigravity.
- Trial: 2 boxes at once, auto-stop at most 2 h, 25 compute hours. The $20/month plan lifts that to 100 boxes and allows no auto-stop.

Phase 0 results (same day):
- mosh works Mac → box over IPv6 (ssh on `[v6]:22` for the handshake, UDP 60000–60100 for the session) once the box firewall allows it: `sudo ufw allow 60000:60100/udp` (the box's ip6tables INPUT policy is DROP). Bootstrap must do this.
- `mosh-client` hangs probing colours under `TERM=xterm-ghostty`; the pane command sets `TERM=xterm-256color` for mosh. (Follow-up: ship Ghostty's terminfo to the box and keep `xterm-ghostty` inside tmux.)
- mosh and ssh panes attach to the same tmux session, so a pane can switch transport without losing the agent.
- Fallback when the Mac has no IPv6 route: `ssh -tt` through boat's IPv4 endpoint (`sshEndpoint`), plus the send-keys path for messages.
- Still open: `boat fork` time from a golden box (phase 3), `setup-token` login on a box (needs the owner's token).

## Architecture

```
Mac (Tako.app)                                   boat box (one per project)
┌──────────────────────────────┐                 ┌───────────────────────────────────┐
│ UI: sidebar, panes, approvals│                 │ ~/work/<repo>        (main clone) │
│ libghostty pane ──mosh/ssh───┼── per pane ────►│ ~/work/<repo>/.tako/worktrees/<n> │
│                              │                 │ tmux session per agent            │
│ BoxManager ── boat HTTP API ─┼── lifecycle ───►│   tako-claude / codex / agy wrappers│
│ Control link (1 ssh per box):│                 │   hooks  → curl 127.0.0.1:BRIDGE  │
│   -R BRIDGE  (hooks, MCP)  ◄─┼─────────────────┤   MCP    → http://127.0.0.1:BRIDGE│
│   -L dev ports → browser     │                 │ dev servers, builds, tests        │
│   exec: tmux send-keys, ps   │                 └───────────────────────────────────┘
│ Vault (Keychain): tokens ────┼── env at attach
└──────────────────────────────┘
```

### 1. Boxes (`Cloud/BoatClient.swift`, `Cloud/BoxManager.swift`)
- `BoxProvider` protocol: create, fork, resume, stop, delete, info, extend. `BoatProvider` implements it over `https://boat.dev/api/v1` with the API key from the Keychain (`tako-boat-api-key`). The protocol keeps a second provider possible (Hetzner/Fly in Asia) if latency demands it.
- One box per project (repo). Agents in that project share it: one clone, a git worktree per agent, a tmux session per agent. This is today's model (a worktree per agent) moved onto the box, and it lets dev servers and caches be shared.
- Golden box: one stopped box with logins, dotfiles, mosh, tmux.conf and Tako's wrappers. New projects `fork` it, so they start signed in.
- Lifecycle: opening a project resumes its box. Tako extends the box while any agent is working and stops it after N idle minutes (setting, default 20). Stopped boxes cost nothing; disk is kept 14 days, longer with a named snapshot.

### 2. Bootstrap (`Cloud/BoxBootstrap.swift`)
Idempotent script pushed and run on create, fork and Tako update:
- `~/.tmux.conf` (escape-time 0, status off, mouse, 256-color), `mosh` installed.
- Linux wrappers `~/.tako/bin/{claude,codex,agy}`: plain shell, generated by the same adapters that write the Mac wrappers today, pointing hooks at `curl http://127.0.0.1:$TAKO_BRIDGE_PORT/hook/<kind>` and MCP at `http://127.0.0.1:$TAKO_BRIDGE_PORT/mcp`.
- Sync of the user's agent setup: `~/.claude/{CLAUDE.md,skills,agents,commands}` and the same for Codex and agy, never settings or credentials (built, see "What travels to the box as built").
- Repo: `git clone` once, then `git worktree add` per agent (same paths and names as today's worktrees).

### 3. Panes and latency (`Cloud/CloudTransport.swift`)
- Each pane runs `mosh --ssh="ssh -i … -p …" user@[ipv6] -- tmux new -A -s <session> <wrapper>`; if UDP fails, `ssh -tt` with the same tmux line. libghostty is unchanged; the pane's command is the only difference.
- mosh echoes keystrokes locally and repaints from the server, so typing feels instant at 190 ms. It also survives Wi-Fi changes and sleep.
- Reconnect: when the pane's process exits unexpectedly, Tako reattaches; tmux keeps the agent alive in between.
- Messages and quick asks go through `tmux send-keys -l` over the control link, not keystroke by keystroke, so they never feel the lag.
- If mosh is not enough, phase 5 adds a local composer (designed with the design-options flow first).

### 4. Bridge (`Cloud/Bridge.swift`, `ht` HTTP MCP)
- One control `ssh` per box (ControlMaster) carries `-R <bridge>` back to the Mac and `-L` for dev ports.
- Tako's `HookServer` is already HTTP; it gains the MCP endpoint. `ht mcp` gets a Streamable HTTP transport, served by Tako on the bridge port. (As built, a box gets a short list of tools: see "What a box may do".)
- Identity: today the control socket trusts local process trees. Remote calls carry the per-session `HT_HOOK_TOKEN` as a bearer token; Tako maps token to session. Nothing on the bridge answers without a valid token.

### 5. State, messaging, approvals
- State comes from hooks (all three agents), as it mostly does today. `ProcessInspector` gets a remote twin that reads `tmux list-panes -F '#{pane_pid} #{pane_current_command}'` and `ps` over the control link every few seconds.
- Screen reading (`readViewport`) keeps working: it reads the local libghostty surface, which mirrors the remote screen.
- `send_message`: Claude channels work over the bridge as they do locally. The typed path becomes `tmux send-keys`, which works even when no pane is attached.
- Approvals: Claude `PermissionRequest`, agy `PreToolUse`, Codex hooks all post through the bridge to the same approval UI. Codex app-server runs on the box and its port is forwarded with `-L` (the loopback check stays true on the Mac side).
- Transcripts and usage: read over the control link on demand (`cat` the transcript path the hook reported).

### 6. Signed in without asking (`Cloud/Vault.swift`, Accounts view)
- Claude: `claude setup-token` once. Accounts → Cloud → "Connect Claude" opens a local pane running it, then a secure field takes the token into the Keychain. Tako passes `CLAUDE_CODE_OAUTH_TOKEN` in the env when it attaches. Nothing on disk.
- Codex: copy `~/.codex/auth.json` to the golden box once (or an `OPENAI_API_KEY`); forks inherit it.
- agy: `boat ai sign-in` on the golden box once; forks inherit it.
- GitHub (built): `gh auth token` from the Mac, passed as `GH_TOKEN` at attach, so agents can push and open PRs. Only when "Let Cloud Agents Use My GitHub Sign-In" is on (Run menu, off by default).
- Project secrets (`.env`): sent per project after the user agrees, since dev servers need them on disk (built, over standard input instead of `boat env set-file`, so boat's account doesn't keep them).
- Accounts view gets a "Cloud" row per agent: signed in / not, with one button to fix it.

### 7. Browser, ports, tools
- Dev servers run on the box. Tako forwards each listening port (`ss -ltn` over the control link) with `-L`, so `http://localhost:5173` in Tako's browser works as today, as do the portless `*.localhost` URLs.
- Tako's browser MCP works for remote agents through the bridge (the browser itself stays on the Mac).
- Not available to remote agents: Claude in Chrome (it talks to the Mac's Chrome over native messaging) and computer use (Mac apps). Remote agents use Tako's browser tools or headless Playwright on the box instead.
- User MCP servers: HTTP ones carry over; `npx` stdio ones run on the box (the lazy-MCP config already lists them); Mac-only ones are left out and named in `ht doctor`.
- Machine popover shows the box's CPU, memory and cost instead of the Mac's.

### 8. Local mode
The default. Cloud is a per-project switch (Run menu, "Run New Agents in the Cloud") and a choice per agent in New Terminal ("Runs On"), which starts on the project's setting and doesn't change it. The choice is saved with the agent, so a restart or reattach keeps it. Both show only when a boat key is in the Keychain. Local is for offline work and for things that need the Mac (Claude in Chrome, computer use, iOS builds). Same code path below the transport.

## Code map
New: `Sources/Tako/Cloud/{BoxProvider,BoatProvider,BoxManager,BoxBootstrap,CloudTransport,ControlLink,Bridge,RemoteProcessInspector,Vault}.swift`, `Sources/ht` HTTP MCP transport.
Touched: `AgentIntegration.surfaceLaunch` (pane command), `TerminalSession.deliver` (send-keys path), `ProcessInspector` (remote twin), `ControlServer`/`HookServer` (token auth, MCP route), adapters (`install()` also emits Linux wrappers), `AccountsView`, `MachinePopover`, project settings (Local/Cloud).
Unchanged: UI layout, design system, libghostty, sidebar, status reducer, approval UI.

## Phases (each ends with something you can use)
0. Spikes, half a day: mosh over IPv6 to a boat box; HTTP MCP and hooks from the box through `-R`; `setup-token` login on the box; `boat fork` time from a golden box.
1. (Built) Boxes and panes: open a project, its box resumes, panes attach through mosh/tmux, reconnect after sleep, idle stop. Agents run but Tako tools are not wired yet.
2. (Built) Bridge: hooks, status, approvals, `send_message`, Tako MCP tools for Claude and Codex on the box.
3. (Env files, skills/CLAUDE.md and unpushed work built, the rest not) Signed in and synced: vault, golden box, skills/CLAUDE.md sync, `GH_TOKEN`, project `.env`.
4. (`ht doctor` built, the rest not) agy on cloud (merge `feat/agy`), dev ports into the browser, machine popover, `ht doctor` checks.
5. (Not built) Polish: local composer if still needed, cost in the sidebar, tests for token auth and remote launch, README.

Each phase is built by Opus subagents from a brief, reviewed and checked by the lead session.
Parallel tracks now: phase 1 on `feat/cloud` (`~/Code/tako-cloud`), and the bridge core of phase 2 (HTTP MCP transport in `ht`, token-auth MCP route in Tako) on `feat/cloud-bridge` (`~/Code/tako-bridge`), since it touches different files. agy continues on `feat/agy`. Merge order: agy → bridge → cloud.

## Costs
- Trial is enough for phases 0 to 2 (2 boxes). Daily use needs the $20/month plan (100 boxes, no forced auto-stop, ~555 box-hours included).
- Usage: 3 projects × 8 h/day × $0.036 ≈ $0.86/day, inside the included hours.

## Risks
- mosh needs UDP to the box's IPv6. If boat filters it, fall back to ssh plus the local composer, or a closer provider behind `BoxProvider`.
- `setup-token` tokens cannot use Remote Control or claude.ai connectors.
- Codex `auth.json` on a box: OpenAI says trusted machines only. The box is single-tenant and yours; an API key is the alternative.
- boat is a young service in Europe only; the provider protocol keeps us portable.
- Host keys change on resume; we pin by fetching the key from `boat info` rather than disabling checks.

## Decisions taken (change any)
- Provider: boat first, behind a provider protocol.
- One box per project, worktree per agent on the box. (As built, the Mac makes no worktree for a cloud agent.)
- mosh first for latency; local composer only if needed.
- Local is the default everywhere; Cloud is chosen per project or per agent.
- Secrets live in the Mac Keychain and reach boxes as env at attach; only Codex/agy logins and project `.env` sit on box disk.

## Phase 2 as built: bridge, status, lid closed

- **Bridge on the box.** Every attach rewrites the bridge's files on the box (`RemoteAgentConfig`: the
  `ht` shim, the claude/codex/agy wrappers, their settings, agy's hooks plugin) and starts agents
  through `~/.tako/bin/<cli>`. Each session's RAM env file adds `HT_SESSION_ID`, `HT_HOOK_TOKEN`,
  `HT_LABEL`, `TAKO_BRIDGE_PORT` and, for Claude with channels on, `HT_CHANNELS=1`.
- **ControlLink** (`Cloud/ControlLink.swift`): one `ssh -N -R 127.0.0.1:47830:127.0.0.1:<Bridge.port>`
  per box, reconnecting with backoff (1 s to 30 s, switching IPv6/IPv4 when a try dies early) and at
  once when the Mac wakes. It ends an ssh left by a Tako that crashed (through its control socket), and
  when something on the box holds the port it ends that and dials again. It is
  also the ControlMaster for a poll every 15 s: which tmux sessions live, when each last printed, the
  CPU time of each agent's process tree, and every five minutes how many commits and files on the box
  are nowhere else. Two polls without an answer end the link and dial again. Boxes get sshd keepalives
  (`/etc/ssh/sshd_config.d/tako.conf`) so a tunnel left by a Mac that vanished frees port 47830 within
  a minute.
- **Tokens survive restarts.** The secret for cloud sessions' tokens is created at the first cloud launch and kept in the Keychain
  (service `tako-hook-secret`, account = the Tako home folder), so agents already running on a box
  keep a valid `HT_HOOK_TOKEN` after Tako restarts. Local agents' tokens use another secret, new each launch and only in memory.
- **Status.** A cloud agent's state comes from its hooks only. Whether it still runs comes from the
  poll: once its tmux session has been seen, its absence means the agent exited. An agent marked as
  working whose screen and processes have been still for two minutes is set to idle: Esc sends no
  hook. agy's approval card
  shows only as OSC 9, which tmux swallows, so Tako reads the card off the pane (the box's screen) and
  marks needs-input; agy's next tool hook clears it. agy's hooks arrive raw and are translated on the
  Mac (`RemoteHooks`); its last reply isn't shown, since the transcript stays on the box.
  agy's MCP is Tako's entry in `~/.gemini/config/mcp_config.json` on the box (added only where agy is
  set up), served by the shim as a stdio-to-HTTP loop, one call at a time.
- **Hooks wait for the tunnel.** Every hook on the box, Claude's included, goes through the `ht` shim,
  which writes it to a queue in RAM and sends the queue in order; what finds no tunnel goes out when it
  is back (the poll asks for that too). A permission request is asked live or not at all, and a
  waiting "needs permission" notice that has been overtaken is dropped. At most 200 events per
  session are kept. The session's token is read by curl from a file only the box's user can read, never
  from an argument.
- **Lid closed.** The box TTL stays at the idle minutes. While an agent is working, the
  heartbeat extends it. On `NSWorkspace.willSleep` with an agent working, Tako raises that box's TTL
  to the 2 h ceiling. On every link reconnect (wake, new network, restart) Tako extends it again.
  The boat API key never leaves the Mac.

- **Live check.** `TAKO_TEST_BOX=<box> Tests/CloudHarness/run.sh bridge <repo>` runs all of this against a real box
  with the generated `ht` standing in for an agent: hooks (Claude's and agy's), an approval, MCP
  calls, the sleep TTL, a killed link, a taken port, and a crash and relaunch of Tako. Not yet seen
  with a signed-in Claude, Codex or agy on the box (phase 3 signs them in). boat's `default` box
  checked here had no `agy` installed.

**Limits (lid closed):**

- An agent keeps working at most 2 h after the Mac sleeps (the trial's TTL ceiling). After that the
  box stops. A quick resume keeps processes; a cold resume doesn't.
- The willSleep extension is best effort. It is one HTTPS request in the moment before sleep. If
  it doesn't land, or the Mac loses its network without sleeping, the box lives until its idle-minutes
  TTL runs out from the last heartbeat.
- While the Mac is away nothing reaches it. Approvals and tool calls fail within about a
  minute and never fail the agent, so an agent that needs an approval waits for it on the box. Hooks
  are kept on the box and arrive in order after reconnect.

## Limits and recovery as built

**What a box may cost** (`BoxManager`, `BoxLedger`). Every decision to stop comes from Tako's own clock
and `cloud/usage.json`, which is written before boat is asked for time, so it holds while boat's API
is down. If that file or `boxes.json` can't be read, or can't be written, no box starts.

| Limit | Default | Setting (`defaults write`) |
|---|---|---|
| All boxes of this Mac together, per day | $1, about 27 hours of one box | `cloudDailyDollars` |
| No agent working | 20 min | `cloudIdleMinutes` |
| An agent marked as working, but nothing on the box moves (no output, hook or CPU time) | 60 min | `cloudSilentMinutes` |
| No pane of the project open | 2 min | none |

- boat is never asked for more time than today's limit has left after what other boxes were already
  promised, so its auto-stop enforces the limit too, also with the Mac asleep. Prices are boat's
  $0.036 an hour times the machine's multiplier; Tako doesn't read boat's bill.
- An agent whose processes work or print is never stopped below the daily limit. A stop is announced
  5 to 10 minutes ahead on the agent's timeline, and as a notification unless the box is idle with
  nobody waiting. A stop boat refuses is tried again every minute.
- Boxes carry this Mac's id as a label (a hash). At launch and every ten minutes Tako lists that label
  only, watches again a box it knows and stops one it doesn't. Another Mac's box is never touched.

**What a box is given.** Create, resume and fork send `noEnv: true`, so none of the boat account's
variables, secret files or sign-ins reach a box. It gets the Claude token if one is in the Keychain,
and the GitHub sign-in only when the Run menu says so. Users, addresses and host keys from boat are
checked before they become lines of an ssh config.

**When something fails.**

- boat's "ask again shortly" answers are retried for up to 90 seconds of waiting; limits and refusals
  are not. A create is written down with its idempotency key and repeated as it was after a lost
  answer, so it makes one box.
- Setup runs under one lock on the box; agents started together wait for the first. A clone is made
  beside its final place and counts only once it is complete; a broken one is kept under another name.
  A failed fetch or a missing branch is said in the pane.
- A box that boat deleted, expired (14 days stopped) or cancelled is named in the pane with the work
  last seen on it. Only Return replaces it.

**What stays on the Mac.** An agent the user started gets this Mac's unpushed work (next section). For
any other, the pane and timeline say which commits and files the box doesn't have. A cloud agent makes no worktree on the Mac, and Tako runs no
`git status` or diff for it here.

**`ht doctor`** reports, without asking boat or opening the Keychain's items: what is missing for a box
to start, which sign-ins boxes get, today's cost against the limit, and stopped boxes with work on
them that boat may delete within five days.

## What travels to the box as built

`CloudCarry` decides and sends, `BoxCarry` is the box's side. Each kind is one parcel (a tar whose
entries Tako names itself), sent as base64 in standard input in parts of 2.25 MB, since boat takes 5 MB
a command and keeps neither standard input nor variables in its history. Parts wait in the box's RAM
until the setup script checks the parcel's hash and puts it in place, under its lock, before the agent
starts. Every failure is a line in the pane, and the agent starts without that parcel.
Agents that start together share one question, one reading of the Mac and one upload per box; the box
keeps shared commits in RAM for an hour. What the user agreed to counts for the project, on all its boxes.
A box prepared for reuse by other projects must not contain `~/.tako/carry` or the files put from it.

**Env files** (`EnvFiles`). Files such as `.env`, `.env.local` or `apps/web/.env.development` that git
doesn't track; not samples, not in `node_modules` or build output, not over 256 KB.

- The first time the user starts a cloud agent in a project, a sheet lists them by path and number of
  variables. Production ones are unticked. The answer is kept per project (`cloud/carry.json`, names
  and hashes only) and changed under "Env Files for Cloud Agents…" in the Run menu.
- The box starts meanwhile. With no answer in two minutes the agent starts without; a later yes still
  sends the files. A new file asks again, by name, and never holds a start.
- Nobody is asked when Sumi, another agent, `ht` or Phone Mode starts the agent, or Tako restores it.
  What was agreed before is sent; the rest is named in the pane and on the timeline.
- They go into the clone and each of its worktrees, mode 0600, after git there ignores them (the
  clone's `.git/info/exclude` if its own rules don't), and again only when their content changed.
- A file changed on the box is kept and named; so is one git tracks there. A file no longer agreed to
  is removed from the box, unless it was changed there. Any code on the box can read them (the
  sheet says so), and a stopped box keeps them on its disk.

**Agent setup** (`AgentSetup`). `~/.claude/CLAUDE.md` and the files it imports from `~/.claude`, skills,
agents and commands; Codex's `AGENTS.md`, `AGENTS.override.md` and prompts; `~/.agents/skills`; agy's
`GEMINI.md`, `AGENTS.md` and skills. On by default, said in the pane the first time, with a switch in the
Run menu that also takes it back from the box. Never settings, hooks, sign-ins, history or sessions.
Left out and named: anything that looks like a secret, skills and agents with hooks, what is too big, and
links, except a skill that links to a plain skill folder outside the folders that hold credentials. A
file of the same name that the box already has is kept.

**Unpushed work** (`LocalWork`). When the user starts an agent, its branch on the box begins with what
their checkout holds: a `git bundle` of the commits GitHub lacks, and one binary diff for changed and new
files. It is built with a temporary index and object folder, so nothing in the Mac's `.git` changes. The
box applies it only to a folder with no work in it, compares the commit and the id of the resulting tree
with the Mac's, and goes back to where it was if either differs.

- Left out and named: files over 5 MB, files that look like secrets by name or gained one by content,
  submodules and repositories inside the project. Nothing goes if an unpushed commit holds a secret, if a
  merge or rebase is in progress, or above 25 MB in all.
- Claude's worktree is made by Tako at the path Claude would use, so the work and env files are in it
  before Claude starts.

Known gaps: what was staged arrives unstaged. Git LFS content isn't sent. Carried commits count as work
that exists only on the box, until they are pushed. `~/.claude/rules`, plugins and MCP servers stay on
the Mac. Checked against real git and `/bin/sh` on a Mac with stand-ins for `tmux`, `flock` and boat, not
yet on a real box.

## Moving an agent

"Move to Cloud…" and "Move to This Mac…" on a Claude agent's card menu. Only a click starts a move. The
code is `CloudMove` (the order), `MoveRecord` (what a crash finds), `MoveParcel` and `MoveLanding` (this
Mac's side), `MoveScripts` (the box's) and `SessionStore+CloudMove` (card, question, restart).

1. **Ask.** The sheet names the branch, unpushed commits, changed and new files, what stays because it
   looks like a secret or is too big, that the conversation can hold secrets the agent has read, what
   the move ends, who shares the folder, and the price.
2. **Rest.** Waits for the turn to end, or presses Esc if the user picks that. Messages queue from the
   yes on; keys are kept from the packing on.
3. **Pack.** `LocalWork` for commits and changes, plus what was staged, plus the transcript with its
   subagent files, file history and tasks.
4. **Send and prove.** The work goes the way a new agent's does (`BoxCarry`), with the setup script held
   before it starts anything (`TAKO_HOLD`); the conversation goes over ssh, never through boat's API.
   The box answers with its commit, the id of the tree on its disk, the id of its index and the hash of
   the transcript. All four must be this Mac's.
5. **Start there, with nothing to do.** The copy must send its `SessionStart` for the same conversation.
   Then both sides are compared again with what was packed.
6. **Switch.** Writing `switched` to `cloud/moves/<session>.json` is the moment the agent lives there.
   Only after it does the old process end. Every earlier failure ends the copy instead.
7. **Tell it.** One message with the new folder and branch and what was left out, ahead of the queue.

The way back is the same in reverse, always into a new worktree on a new branch. The folder an agent
left here is locked in git with the reason, so nothing cleans it up. An earlier copy of the conversation
is renamed, not deleted: with two under one id, Claude resumes neither.

After a crash the record decides before any session starts: earlier than `switched` the agent is where it
was, from it on where it was going. The other copy is ended on the box, at its next setup if it is off.

Not offered: Codex (it finds a copied rollout, but asks which folder to use) and agy (unknown). Refused in
words: a merge or rebase in progress, changed submodules, files under a git filter such as LFS, a secret in
an unpushed commit, work over the limits of `LocalWork`.

Tested offline with real repositories, scripts and files, ssh and tmux played by stand-ins. Open: one
signed-in round trip on a real box.

## What a box may do

A box runs whatever its repository and packages bring along, so Tako trusts it less than an agent on
this Mac.

- **No shell behind the pane.** The attach loop replaces the pane's shell (`exec`) and never ends on
  its own: when the agent ends or tmux is detached it waits for Return. Tako types into the pane only
  while mosh or ssh holds it (`<id>.attached`); otherwise messages wait in the queue.
- **Cloud never turns into local.** If a cloud agent can't be launched, its pane says why and nothing
  starts.
- **Only the user starts a box.** Launching, restarting or reopening an agent, or pressing Return in
  its pane, may start or create one. Restoring Tako, reattaching and the bridge link never do.
  When an agent wants to start another, the question names the price and what today's limit has left.
  In Phone Mode, and whenever Sumi starts agents, a box that isn't running takes the user's own yes
  (`Cloud/CloudStart.swift`); a running one is joined without a question. Agents Sumi reopens,
  restarts or starts from its plan only join a running box, or wait in their pane for Return.
- **The bridge serves live cloud sessions only**, never Sumi. A local agent's token opens one route,
  `POST /hook/claude`.
- **Its own project's cloud agents, and no more** (`IPC/BridgeScope.swift`). Tools: `list_terminals`,
  `send_message`, `read_terminal`, `wait_for` (no pattern), `set_status`, `rename_terminal`,
  `notify_user`. Everything else is refused until it is added there. `agent_changes` is out because it
  reads the Mac's checkout, not the box's.
- **Nothing it sends is looked up on this Mac.** Hook kinds and fields are allowlisted
  (`RemoteHooks`), so paths are dropped, and its conversation ids are never used to find transcripts,
  usage or checkpoints here. Its rate limits stay on its own card.
- **It can't stall Tako.** Bodies are capped at 1 MB, JSON-RPC ids at 256 bytes, and answers are
  written off the main thread with a timeout.

Known gaps: a box can still hold many connections open at once (each is bounded, their number isn't).
Code on a box that keeps it busy on purpose runs until the daily limit. Boxes made before 2026-12-22
carry no Mac label, so the clean-up doesn't see them if Tako's record of them is lost.
