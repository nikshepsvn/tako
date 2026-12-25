# Tako v3: cloud backend

Status, 2026-12-22: **phases 1 and 2 are built, with limits on cost and loss (see "Limits and recovery as built"); phase 5 is not, of phase 3 the env files, agent setup and local work travel (see "What travels to the box as built"), and of phase 4 only the `ht doctor` checks are.** What was added on 2026-12-22 has been tested offline only (a stand-in for boat's API, stand-in `ssh`, temporary repositories), not yet on a real box. Cloud is **off by default**: every agent runs on this Mac unless its project, or that one agent, is set to Cloud. Sections 1 to 8 are the whole plan, including the parts not built; what exists is under "Phase 2 as built", "Limits and recovery as built" and "What a box may do" at the end.

| Phase | | State |
|---|---|---|
| 1 | Boxes, panes, reconnect, idle stop | Built |
| 2 | Bridge: hooks, status, approvals, messages, Tako's tools | Built |
| 3 | Signing agents in, golden box, syncing skills and `.env` | Built: the setup screen, sign-ins, env files, agent setup, unpushed work and the golden box ("Fast starts as built") |
| 4 | Dev ports in the browser, machine popover, `ht doctor` | Dev ports and `ht doctor` built, the machine popover not (agy's hooks and wrapper came with phase 2) |
| 5 | Local composer, cost in the sidebar | Not built |
| 6 | Move an agent to the cloud and back | Implemented for Claude Code, Codex and Antigravity. Authenticated round trips still need testing. See "Moving an agent" |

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
Mac (Tako.app)                                   boat box (one or more per project)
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
- One box per project (repo) until it is full, then more (see "Several boxes per project"). Agents on a box share it: one clone, a git worktree per agent, a tmux session per agent. This is today's model (a worktree per agent) moved onto the box, and it lets dev servers and caches be shared.
- Golden box: one stopped box with mosh, tmux.conf and Tako's wrappers, which new boxes are copied from (`fork`). (As built it holds no sign-ins or dotfiles.)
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
- Claude: signs in on each box after startup with its own sign-in; see "Sign-ins as built".
- Codex and agy: see "Sign-ins as built". No sign-in is on a golden box, and none is inherited by a fork.
- GitHub (built): `gh auth token` from the Mac, passed as `GH_TOKEN` at attach, so agents can push and open PRs. Only when "Let Cloud Agents Use My GitHub Sign-In" is on (Run menu, off by default).
- Project secrets (`.env`): sent per project after the user agrees, since dev servers need them on disk (built, over standard input instead of `boat env set-file`, so boat's account doesn't keep them).
- Accounts view gets a "Cloud" row per agent: signed in / not, with one button to fix it.

### 7. Browser, ports, tools
- Dev servers run on the box. The agent's card shows each port that listens there (`ss -ltn` over the control link); a click, or the agent opening the page in Tako's browser, forwards it with `-L`. Nothing is forwarded by itself. (See "Dev servers as built".)
- Tako's browser MCP works for remote agents through the bridge (the browser itself stays on the Mac).
- Not available to remote agents: Claude in Chrome itself (it needs a full claude.ai sign-in and the Mac's Chrome; a box has a setup token) and computer use (Mac apps). Remote agents use Tako's browser tools or headless Playwright on the box instead, or ask a Chrome helper on the Mac: see "The user's own Chrome".
- User MCP servers: HTTP ones carry over; `npx` stdio ones run on the box (the lazy-MCP config already lists them); Mac-only ones are left out and named in `ht doctor`.
- Machine popover shows the box's CPU, memory and cost instead of the Mac's.

### 8. Local mode
The default. Cloud is a per-project switch (Run menu, "Run New Agents in the Cloud") and a choice per agent in New Terminal ("Runs On"), which starts on the project's setting and doesn't change it. The choice is saved with the agent, so a restart or reattach keeps it. Until a boat key and an SSH key are there, both lead to Settings › Cloud ("Set Up Cloud…"). Local is for offline work and for things that need the Mac (Claude in Chrome, computer use, iOS builds). Same code path below the transport.

## Code map
New: `Sources/Tako/Cloud/{BoxProvider,BoatProvider,BoxManager,BoxBootstrap,CloudTransport,ControlLink,Bridge,RemoteProcessInspector,Vault}.swift`, `Sources/ht` HTTP MCP transport.
Touched: `AgentIntegration.surfaceLaunch` (pane command), `TerminalSession.deliver` (send-keys path), `ProcessInspector` (remote twin), `ControlServer`/`HookServer` (token auth, MCP route), adapters (`install()` also emits Linux wrappers), `AccountsView`, `MachinePopover`, project settings (Local/Cloud).
Unchanged: UI layout, design system, libghostty, sidebar, status reducer, approval UI.

## Phases (each ends with something you can use)
0. Spikes, half a day: mosh over IPv6 to a boat box; HTTP MCP and hooks from the box through `-R`; `setup-token` login on the box; `boat fork` time from a golden box.
1. (Built) Boxes and panes: open a project, its box resumes, panes attach through mosh/tmux, reconnect after sleep, idle stop. Agents run but Tako tools are not wired yet.
2. (Built) Bridge: hooks, status, approvals, `send_message`, Tako MCP tools for Claude and Codex on the box.
3. (Built) Signed in and synced: vault, golden box, skills/CLAUDE.md sync, `GH_TOKEN`, project `.env`.
4. (Dev ports and `ht doctor` built, the machine popover not) agy on cloud (merge `feat/agy`), dev ports into the browser, machine popover, `ht doctor` checks.
5. (Not built) Polish: local composer if still needed, cost in the sidebar, tests for token auth and remote launch, README.

Each phase is built by Opus subagents from a brief, reviewed and checked by the lead session.
Parallel tracks now: phase 1 on `feat/cloud` (`~/Code/tako-cloud`), and the bridge core of phase 2 (HTTP MCP transport in `ht`, token-auth MCP route in Tako) on `feat/cloud-bridge` (`~/Code/tako-bridge`), since it touches different files. agy continues on `feat/agy`. Merge order: agy → bridge → cloud.

## Costs
- Trial is enough for phases 0 to 2 (2 boxes). Daily use needs the $20/month plan (100 boxes, no forced auto-stop, ~555 box-hours included).
- Usage: 3 projects × 8 h/day × $0.036 ≈ $0.86/day, inside the included hours.

## Risks
- mosh needs UDP to the box's IPv6. If boat filters it, fall back to ssh plus the local composer, or a closer provider behind `BoxProvider`.
- `setup-token` tokens cannot use Remote Control or claude.ai connectors.
- Codex on a box runs on an access token this Mac renews. That uses `getAuthStatus`, which Codex marks as deprecated, and an `auth.json` without a refresh token, which works (0.178.0) but isn't documented. If either stops working, Codex signs in on each box after startup.
- boat is a young service in Europe only; the provider protocol keeps us portable.
- Host keys change on resume; we pin by fetching the key from `boat info` rather than disabling checks.

## Decisions taken (change any)
- Provider: boat first, behind a provider protocol.
- One box per project at first, worktree per agent on the box. (As built, the Mac makes no worktree for a cloud agent.)
- mosh first for latency; local composer only if needed.
- Local is the default everywhere; Cloud is chosen per project or per agent.
- Secrets live in the Mac Keychain and reach boxes as env at attach; only sign-ins the user makes on a box, and project `.env`, sit on box disk.

## Phase 2 as built: bridge, status, lid closed

- **Bridge on the box.** Every attach rewrites the bridge's files on the box (`RemoteAgentConfig`: the
  `ht` shim, the claude/codex/agy wrappers, their settings, agy's hooks plugin) and starts agents
  through `~/.tako/bin/<cli>`. Each session's RAM env file adds `HT_SESSION_ID`, `HT_HOOK_TOKEN`,
  `HT_LABEL`, `TAKO_BRIDGE_PORT` and, for Claude with channels on, `HT_CHANNELS=1`. A channel works with
  the HTTP server from `--mcp-config` alone (checked with 2.1.356), but Claude then says "no MCP server
  configured with that name", so the wrapper once adds the server to the box's own Claude config, with the
  names of the token's variables and not their values.
- **ControlLink** (`Cloud/ControlLink.swift`): one `ssh -N -R 127.0.0.1:47830:127.0.0.1:<Bridge.port>`
  per box, reconnecting with backoff (1 s to 30 s, switching IPv6/IPv4 when a try dies early; which of
  the two answers is found out beside the dial, see **Routes** below) and at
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

- **Routes** (`Cloud/BoxRoutes.swift`): boat's boxes don't always have an IPv6 address this Mac can reach
  (on 22 December 2026 new ones got private `fdb0:` addresses, which swallow everything), and ssh takes 10 s to
  give up on one. So a plain TCP connect goes to both addresses while ssh dials IPv6: if IPv6 hasn't answered
  after 500 ms and IPv4 has, the link starts over on IPv4. The answer is kept for 10 minutes for that
  box, and forgotten when a link fails or ends, the network changes or the Mac wakes. A pane is given mosh only if
  IPv6 answers; otherwise it says why it uses ssh, and the next attach asks again. Where IPv6 answers but UDP doesn't
  get through, mosh gives up after about 20 s and the pane changes to ssh.
- **Checked on a real box** once, with the generated `ht` standing in for an agent: hooks (Claude's and agy's),
  an approval, MCP calls, the sleep TTL, a killed link, a taken port, and a crash and relaunch of Tako.
  `LIVE_LINK=1 Tests/CloudHarness/run.sh features <repo>` checks all of these again (see the live
  check of several boxes, below), and that a new box's first pane changes from ssh to mosh when it attaches
  again and comes back after mosh is killed; the mosh part hasn't passed on a real box yet. Not yet seen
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

## Setting cloud up as built

Settings › Cloud (`UI/CloudSettingsView.swift`, logic in `Cloud/CloudSetup.swift`) takes a new user to
a first cloud agent without a terminal command. Opening it reads no secret, only whether one is there.

- **boat key.** A secure field. Tako asks boat for this Mac's boxes and the account's limits (two reads,
  free) and saves the key only when boat takes it; otherwise boat's own answer is shown. Text that
  doesn't look like a boat key is never sent. Removing it while a box runs says until when boat keeps
  that box up, since Tako can no longer stop it.
- **SSH key.** `Cloud/BoxSSHKey.swift` makes `~/.ssh/ascii_box_ed25519` (the pair boat's CLI also uses)
  when it is missing, and writes a missing public half from the private one. It never replaces a file.
  A box isn't started with half a pair.
- **Claude.** Nothing to do here; see "Sign-ins as built".
- **Codex and agy.** Nothing to do here; see "Sign-ins as built".
- **Limits.** Dollars a day ($0.10 to $50) and idle minutes (5 to 120, what boat's auto-stop can hold),
  with today's cost from `usage.json`. The sentence on cost and stopping is built from `BoxLimits`.
- **Keychain.** All reads and writes go through `SecretStore`. `Vault` remembers a value for the run and
  forgets it when it is saved over or removed; `CloudAvailability` is looked up again after each change.
  The unit-test host gets a store in memory.
- **Until it is set up** New Terminal offers "Set Up Cloud…", and an agent whose project is set to Cloud
  can't be created there; it is not started on the Mac instead. "New Cloud Agent…" on the screen brings
  back what was being filled in.

## Sign-ins as built

A cloud agent starts signed in as the account picked for it, on any number of boxes
(`Cloud/CloudSignIns.swift`; the box's side is `Cloud/BoxSignIn.swift`). Tako asks once per account,
when the user first starts a cloud agent on it and before the box starts, and says that code on a box
can use the sign-in. A no is kept. Settings › Accounts has a line per account to share it or stop.
Agents started by Sumi, another agent, or in Phone Mode never cause the question: without an earlier
yes nothing is sent, and the pane says so.

| | What a box gets | Lasts | Renewed by | If not shared |
|---|---|---|---|---|
| Codex, ChatGPT plan | the access token, never the refresh token | as the token says | this Mac, with half its life or 4 hours left | device-code sign-in, after a cold start |
| Codex, API key | the key; the question says it is billed by use | until deleted at OpenAI | nobody | the same |
| Claude | nothing: `claude auth login` on the box, per account until shutdown | until the login's end date | the box's Claude | |
| agy | nothing: its sign-in is in the Mac's Keychain only | | | `agy login --no-browser`, after a cold start |

- **Codex on this Mac.** Tako asks the account's own Codex (`getAuthStatus` on its app-server) and never
  opens the sign-in file; the answer has no refresh token. Only this Mac's Codex refreshes, under its own
  lock. Tako looks at the file's date once a minute per account in use, asks again when it changed or
  the token is due, and sends the new token to each box once, not per agent.
- **Codex on the box.** `CODEX_HOME` is `~/.tako/accounts/codex/<account>`: `auth.json` links to a 0600
  file in `/dev/shm`, everything else (config, skills, conversations) to `~/.codex`. The file has the
  access token and an empty refresh token. Codex 0.178.0 reads the file again before its token ends and
  when one is refused, so a running agent goes on with the new one (tried with made-up tokens and a
  stub server). An account that isn't sent and isn't the default has its own folder on the box's disk.
- **Claude tokens are off** (`CloudSettings.usesClaudeToken`). On, an account can have a `claude setup-token`
  token in the Keychain, passed in that agent's environment; without one it signs in on the box as below.
  The setup screen, Settings and the texts follow the constant. A token saved before stays removable.
- **Claude** signs in with its own `claude auth login`: the card opens the page and the
  user pastes the code it gives into the pane. The login lives on the running box, in `~/.claude` or, for
  other accounts, `~/.tako/accounts/claude-box/<account>`, whose conversations, skills and settings are
  `~/.claude`'s. That Claude renews it by itself until the login's end date (`claude auth status --text`).
- **Many boxes, few clicks.** Agents that start together on one box wait for the first one's sign-in.
  Across boxes there is one notification, and one more that says there are others; the button on any card
  opens its page, and the next box's page follows when that one is done (`Cloud/SignInQueue.swift`).
- **This Mac's own Claude login is never read or sent.** Anthropic's [legal page](https://code.claude.com/docs/en/legal-and-compliance)
  says developers "may not collect, store, or intermediate Claude.ai credentials or session tokens", and
  allows a user "signing in to the unmodified Claude Code binary with their own Claude subscription",
  also on a machine a platform hosts. Keeping a `setup-token` token for the user is close to that line.
- **Shutdown checks.** Before a Tako-initiated stop, Tako removes the managed Claude and
  Codex credential files for default and named accounts, checks Antigravity login status and
  requests logout when signed in. It checks the files again and requires a successful response.
  A failure or timeout leaves the sign-in status unverified in Cloud Boxes. Shutdown still
  proceeds to limit costs. A provider-initiated stop can bypass these checks. Older snapshots,
  chat history, files in the repository and credentials outside the managed locations can remain.
- **Shared tokens.** Per-command env to the box, then memory only. The file goes when the account's last
  agent on the box ends. Stopping a box doesn't erase it: boat keeps the machine for about 10 minutes, and
  a box started again in that time has its memory and its agents (seen on a real box). So Tako takes the
  tokens off before it stops a box (idle, limit, the user's click, a stray), waiting 12 seconds at most; the
  stop goes on either way. An agent that outlives it gets the newest token before its pane attaches, or
  with a renewal: Codex 0.178.0 works on while the file is gone and picks up the new one (tried with the
  stub). Quitting Tako stops no box. One that boat stops at its time limit keeps the token for that time. `BoxSignIn.scrubScript` clears a box that is to be
  copied, and fails if a sign-in is on its disk.
- **Moving an agent** ends it on the box and starts it on the other account; the conversation is shared on
  the box. An account that isn't signed in there asks first.
- **Usage.** An agent on a sent sign-in shows its account's limits; Codex accounts in use are read again
  every ten minutes on this Mac. What a box reports stays on its own card and steers nothing.
- **On the card.** A sign-in that is missing, refused or can't be renewed shows one button: open the
  sign-in page with its code copied, sign in on this Mac, send again, or add a token. Only pages of
  OpenAI and Google are opened. A Mac that can't renew is said while the old token still works.
- **Stopping.** Tako takes the token off boxes that run and sends no more. A box that doesn't answer is named
  in Settings and told when it does, also after Tako was restarted, and so is a stopped one, which may
  still have it: Tako keeps a list of the boxes each token went to, until it is taken off or ends. A copy
  already made works until it ends or is revoked, and Tako says so.
  The grant is looked at again right before a start sends anything (`CloudSignIns.lastCheck`), and once the
  agent runs: a no said while a box starts takes the token off that box again.
- **No answer.** A start waits 120 seconds for the sign-in question, then goes on and the CLI signs in on
  the box; the pane says so. The question stays open, and a yes counts from the next start.

## Limits and recovery as built

**What a box may cost** (`BoxManager`, `BoxLedger`). Every decision to stop comes from Tako's own clock
and `cloud/usage.json`, which is written before boat is asked for time, so it holds while boat's API
is down. If that file or `boxes.json` can't be read, or can't be written, no box starts.

| Limit | Default | Setting (the first two are in Settings › Cloud) |
|---|---|---|
| All boxes of this Mac together, per day | $1, about 27 hours of one default box. The Run menu can raise it until midnight | `cloudDailyDollars` |
| No agent working | 20 min | `cloudIdleMinutes` |
| An agent marked as working, but nothing on the box moves (no output, hook or CPU time) | 60 min | `cloudSilentMinutes` |
| No pane of the project open | 2 min | none |
| The project's boxes, once its agents were given a yes for helpers | $0.50, set in the question | none: it is part of each yes |

- boat is never asked for more time than today's limit has left after what other boxes were already
  promised, so its auto-stop enforces the limit too, also with the Mac asleep. Prices are boat's
  $0.036 an hour times the machine's multiplier; Tako doesn't read boat's bill.
- An agent whose processes work or print is never stopped below the daily limit. A stop is announced
  5 to 10 minutes ahead on the agent's timeline, and as a notification unless the box is idle with
  nobody waiting. A stop boat refuses is tried again every minute.
- Boxes carry this Mac's id as a label (a hash). At launch and every ten minutes Tako lists that label
  only, watches again a box it knows and stops one it doesn't. Another Mac's box is never touched.

**What a box is given.** Create, resume and fork send `noEnv: true`, so none of the boat account's
variables, secret files or sign-ins reach a box. It gets a Codex token only for an account the user agreed
to share, no Claude sign-in, and the GitHub sign-in only when the Run menu says so. Before a box starts for
a project it has no clone of, Tako asks GitHub as somebody without an account whether the project can be read
(`GitHubAccess`, at most 3 seconds; no answer counts as yes). If not, Tako's window asks for the sign-in then,
and a yes turns the setting on and lets the same start go on. A no, Phone Mode or a helper nobody watches ends
the start with the reason, and no box is started. Settings › Cloud names the projects that need it. Users, addresses and host keys from boat are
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
any other, which Sumi or another agent started, the pane and timeline say which commits and files the box
doesn't have, and so does start_agent's reply to an agent, so that it can push first. A cloud agent makes no worktree on the Mac, and Tako runs no
`git status` or diff for it here.

**`ht doctor`** reports, without asking boat or opening the Keychain's items: what is missing for a box
to start, which sign-ins boxes get, today's cost against the limit, and stopped boxes with work on
them that boat may delete within five days.

## Fast starts as built

Targets: click to prompt in about 5 s on a running box and 20 s or less from a prepared one. Measured on
real boxes on 2026-12-22, click to an attached pane: 13 to 15 s on a new box and 6.5 to 7 s for three at once on a
running one. 2.5 s of each were the live check's own (its plain shell never says that it is ready) and 1 s was the pane
waiting for its notes to be read. Both are gone since, which hasn't been measured. A prepared box hasn't been either.

**Order** (`BoxStart`). A start begins at the click, not when the pane's shell is ready; what it has to
say is kept until the pane asks (`PaneFeed`). Steps that don't need each other overlap:

    sign-ins (Keychain, gh) ---------------+
    box up --+-- files to carry -----------+-- setup --+
             +-- ssh key -- config -- link ------------+-- attach

- The files (`CloudCarry`) are read and asked about from the click on, sent once the box is up, and put in place
  after the agent's worktree is there and before it starts. A question about a sign-in comes before the box.
- Waits poll quickly at first, then back off. A box that answered in the last 30 s isn't asked for again.
- Notes don't hold the pane up: the agent's timeline keeps them.
- The pane shows the step it is on, with seconds. It opens over ssh as soon as ssh answers. Mosh is
  installed by its own job on the box, and the pane uses it from its next connect.
- A box with the current setup (`BoxBootstrap.stamp`) runs a short script: only the agent's worktree and
  tmux session.

**Many agents** (`SetupGate`, `BoxBootstrap`). Agents that start together on a box share one full setup;
the others wait, then run the short script. `git worktree add` holds the lock only while it registers
the worktree, and files are checked out side by side. There is one ssh link and one poll per box. The
box's sshd takes 40 sessions per connection instead of 10.

**boat's limit on starts.** When boat refuses a start because there were too many (12 a minute on the $20
plan), Tako waits as long as boat says and the panes show it: "boat allows 12 starts a minute; next try in
20 s". It waits 3 minutes at most, so an hour's or a day's limit ends the start with that sentence. By default
boat doesn't refuse at 12: it takes $0.03 or more per extra start from the account's wallet. So Tako reads
`GET /limits` before every create, copy and resume (`ExtraStarts.swift`), beside the look for the box:

- Only the minute is used up: it waits as above, and pays nothing.
- The hour or the day is used up: the user is asked, with the price. After the yes the price is written to today's
  spend, then boat is asked, so today's limit and the numbers shown cover it. A start by an agent or Sumi, or
  in Phone Mode, is refused in words, and the base box is never paid for this way.
- Starts of Tako's own that boat may not have counted yet are waited for when they could use up what is left.
- A slow answer holds a start up for 10 s at most, counted from when Tako asked. An error is asked about once more in that time.
  It is 2 s when nobody has to be asked: an answer from the last 10 minutes showed clear room (no price, and more
  starts left in every window than Tako has made since), or the user has already said yes. With clear room the start goes ahead.
- Without an answer or clear room the user is asked: "boat hasn't said whether this start costs extra. It can be up to
  $0.07. Start anyway?" The price is the highest in boat's last answer, or $0.07. A yes covers all starts on this Mac, by
  agents too, until boat answers, for 10 minutes at most. A no, nobody to ask (a start by an agent or Sumi, or Phone
  Mode) or no answer in 9 minutes starts nothing, and the pane says why. Agents that start together share the question.
- Tako asks boat again every 15 s while the question is open. When boat answers, the question goes away: an included start
  goes ahead, and one with a price is asked about with that price.
- Until boat has said the price of a start agreed to this way, today's limit keeps room for the highest one. The real price
  then goes on that day's spend, with a note in the pane. If boat's answer to the first request never comes, Tako reads the price
  from boat's counts, for up to an hour, and otherwise says in the pane that it isn't counted. Tako forgets such a price when it quits.
- A boat key for boxes only can't read the numbers. The user is asked once a day, and the yes covers that day's starts, also after a
  restart. Their price isn't counted, and the question says so. `boat billing extra-starts fail` makes boat refuse extra starts instead.
- The base box is never started without a price, so a key that can't read the numbers gets none.
- Between Tako's look and its start, a start made elsewhere can take the last included one. Tako doesn't see that price.

**A pane closed while its agent starts.** Tako looks before the box, the files, the link and each setup
script, and starts or sends nothing more for it. A setup that is already on its way runs to its end, and its agent is
ended then. Until that is certain the box's record keeps the note (`ended`), and a poll that sees such an
agent ends it. A box others wait for goes on.

A box that isn't running is started only while an agent that asked for that start is still there. Another open pane of
the same box asked for nothing and doesn't count (`BoxManager.checkWanted`).

**Questions don't keep a box on.** A start counts as work only once its questions are answered.

**After a stop** boat may bring a box back with its agents still running. The setup looks for the agent's
tmux session first, and again under the agent's own lock, and attaches to it instead of starting a second one.

**The prepared box** (`GoldenBox`) is a stopped box with mosh, the firewall rule and Tako's wrappers, which
new boxes are copied from. Nobody waits for it: while there is none, or it is being made, boxes start from scratch.

- It is made in the background after a start has finished, one at a time, and only when the question before
  that start named it and its cost (about $0.001). Today that is one question: the user's own agent needs
  another box because the project's boxes are full. A start by Sumi or an agent, or in Phone Mode, never
  makes it, and neither does one when today's limit is nearly used.
- It counts towards today's limit, on its own line and not towards what a swarm may spend. The Boxes list
  shows it as "Base box for new boxes", with "Being prepared" while it runs.
- Before it is stopped, a script removes clones, env files, carried agent setup, launchers, hook tokens and
  conversations, though no agent ever ran there. A second one then looks for sign-ins, tokens and keys, and
  prints paths and names only. A box with any of them is never copied, and none is tried for a week.
- One that Tako didn't finish (it quit) isn't copied. boat stops it after 15 minutes at the latest.
- It is made anew when what Tako installs changes, or after 12 days (boat deletes disks after 14).
- It saves the setup, not the clone. boat installs `claude` and `codex` itself, so Tako doesn't.
- If a copy fails, a normal box is created and the pane says so.
- `defaults write` with `cloudPreparedBox -bool NO` turns all of it off (`GoldenBox.isOn`). Whether a copy
  beats a new box has not been measured.

**Box size** (`BoxSize`). "Cloud Box Size" in the Run menu, per project and for all its boxes, with the price. It counts from the
box's next start, because boat resizes stopped boxes only, and goes through the same limit. When less than
a twelfth of a box's memory is free, its cards say so with the numbers. Tako never picks a bigger box.

**The daily limit** (`DailyLimit`). Tako warns when about 60 and about 10 minutes are left at the current
number of boxes. "Raise for Today" on the notification, or the Run menu, adds one more daily limit until
midnight. When the limit stops boxes, one notification says so for all of them, with the same button. No tool, `ht` command or agent can do it.

**A slow setup says why.** Things that used to be waited for in silence are now shown in the pane:

- A clone that fails is tried 4 times: "The clone failed, trying again (2 of 4)". A try that has heard nothing from
  the server after 10 s is ended, with git's helper processes. One that has had its first answer is left to
  git's own limit, a minute without data. The fetch on a box that has its clone works the same, with 2 tries.
- Without an answer to the fetch the agent starts from the box's copy, and a note says how old that is and how to update it
  (`git pull --rebase origin main`). Agents that start within the next minute don't wait for GitHub again. The agent isn't started,
  and the pane says why, when it was asked to start from a branch or commit that the box doesn't have, or when
  its carried work builds on a commit that the box can't get.
- When boat asks Tako to come back later the panes say "boat is busy, trying again", or that the box is still starting,
  or that boat can't be reached. Sending carried files is retried without words.
- A box that is set up gets its script in one request, which has no output until it is over. After 3 s Tako looks
  beside it, every 3 s, at the step the script wrote down in RAM. A faster setup costs no extra request.
- The firewall rule and sshd's new settings get 10 s each. If they don't make it, the agent starts and a note says so.
- The script prints how long each part took and how often the clone was tried. `timings.json` keeps both, and
  `ht doctor` shows them for the last start: "In its setup: clone 19.0 s in 3 tries, boat and waiting 3.8 s". "boat and waiting" is
  what the script didn't see: boat's own time and another agent's setup.

**Times** (`StartTimes`). `cloud/timings.json` keeps the last 50 starts: step names, milliseconds, and
whether the box was running, stopped, copied or new. `ht doctor` shows the last start with its slowest
step, and the median of each kind.

## Dev servers as built

An agent on a box starts a dev server; within one poll (15 s) its port is on the agent's card. Nothing on
this Mac leads to it until somebody opens it: the user with a click, or an agent by opening the page in
Tako's browser. Were every port opened by itself, a box could stand in for this Mac's own database and be
sent its password, and a local server that starts later would find its number taken. Nothing is public
either: a forward listens on this Mac's 127.0.0.1.

- **Found** in the poll that already runs (`BoxSnapshot`, `ss -ltnp`). A port counts when its process is
  in an agent's tree, or carries the agent's `HT_SESSION_ID` after leaving it (`nohup`). `ss` names only
  the box user's processes, so sshd, DNS, Docker's published ports and the bridge are left out. Only
  plain numbers from 1024 up, on an address the box's `localhost` reaches, are taken from the box.
- **Opened** by a click on the chip, *Open Preview* or *New Browser* on that agent (`BoxPort.open`). Tako asks the bridge link's ssh (`ssh -O forward -L
  127.0.0.1:<here>:127.0.0.1:<there>`, or `[::1]` for a server on IPv6 only). A grey chip is not open, a
  coloured one is.
- **For a cloud agent's browser** a port is opened apart from those (`CloudPorts.browse`), on a random number that
  only the browser's proxy is told: the page still sees `localhost:3000`, but nothing of this Mac's 3000 is taken,
  and the user's own browser doesn't find the box's page there. It is on no chip, and closes with the box's last browser.
- **Closed** (`-O cancel`) when the port closes, its agent or the box ends, or the user picks *Close on This
  Mac*. A server that starts again later needs a new click. Forwards end with the link; the poll after a
  reconnect puts back those that were open, on the same numbers. At most 32 open per box.
- **The number** is the box's own when nothing on this Mac holds it and it isn't one where local programs
  look for a service (`LocalPorts.isWellKnown`: databases, caches, queues, Docker, Ollama, debuggers, SSH,
  anything under 1024). Else it is the next free one, and the chip says ":5173 → 5174". Tako looks at
  127.0.0.1, 0.0.0.0, ::1 and :: itself, since ssh takes 127.0.0.1 beside a server on 0.0.0.0 and answers in
  its place. A local server that arrives on 0.0.0.0 or ::1 later gets the number: the forward moves at the
  next poll. One that wants 127.0.0.1 while the port is open here still finds it taken. Ports given to local
  agents and the DevTools ports of Tako's browser are never used.
- **Less trust than a local page.** Pages open as `http://<project>-box.localhost:<port>`, because
  browsers keep cookies by host and not by port: as `localhost` a box would be sent the cookies of every
  dev server here. The preview window keeps `localhost` with a cookie store per project instead. The
  hook listener refuses requests from a forwarded page. Cloud agents see their own port numbers.
- **Cost.** A listening port is not work: the idle rules never see it.

Known gaps: an address typed as `localhost:<port>`, or opened that way by an agent, works but shares
`localhost`'s cookies. A page from a box can send requests to other servers on this Mac, as any page on
`localhost` can. A server that works all the time (a polling file
watcher) counts as CPU use, as before.

## Swarms: many helpers from one yes

An agent (on this Mac or on a box) or Sumi can hand parts of a task to many cloud helpers. `start_agent`
takes `where`: `mac`, `cloud`, or nothing for the project's setting.

- **One yes per task** (`Cloud/Swarm.swift`, `Cloud/SwarmStart.swift`). The first cloud helper raises one
  question with numbers the user sets: helpers in all, boxes, dollars today. Later helpers of the same
  agent in the same project, and helpers of those, start under it unasked. One past the numbers asks
  again. Closing a helper makes no room. At most 50 per yes.
- **Boxes full, helpers left.** One question allows one more box; the helpers and dollars stay as they were.
  In Phone Mode the start is refused, and Sumi can bring a new yes that names more boxes, which adds to the
  earlier one.
- **It ends** when everyone in it has rested for two minutes, when the agent that got it is closed (its
  helpers finish, and start no more), at midnight, or when the dollars are spent. After a restart of Tako
  the next helper asks again, while the dollars still hold (`cloud/swarms.json`).
- **The dollars** count everything the project's boxes cost from the yes on, whoever uses them, and stop
  the project's boxes when spent (`BoxLimits.caps`). Today's limit always holds on top. boat's own
  auto-stop is set within both.
- **Phone Mode.** Nobody at the Mac can answer, so a helper without an earlier yes is refused, except that
  a local agent may still add one to a running box of a Cloud project, up to five agents there. Sumi
  names helpers, boxes and dollars, asks the user in chat, and gets exactly that batch
  (`consentRefusal`, forgotten once used).
- **Results** come back as for local helpers. Hooks wait on the box while the link is down. When the box
  stops under a working helper, or a helper never comes up, whoever gave it the task is told once with the
  reason; if it goes on later, that result comes too. An agent whose screen merely went quiet counts as
  interrupted, not finished. The result names the branch, its changed files, and
  what of it is not on GitHub, read with one command over the box's open link when the result is due
  (`Cloud/BoxWorkFacts.swift`). With the link down it names the branch alone.
- **Which box** is `BoxPlacing.place` (`Cloud/BoxPlacing.swift`), asked once per helper before it starts. Today
  every helper goes to the project's one box; `LaunchSpec.cloudBox` holds another choice.
- **This Mac short of memory.** Cloud helpers under a yes don't wait for room here and don't count towards
  the agent cap. When a local start has to wait and there is a boat key, the reply says the cloud wouldn't.
  In New Terminal the user gets a "Run in the Cloud Instead" button, which only changes where the agent will
  run. Nothing goes there by itself.

## The Boxes list

"Cloud Boxes…" in the Run menu, or "Boxes…" in Settings › Cloud (`UI/BoxListView.swift`, `Cloud/BoxList.swift`):
each box with its project, state, agents, dollars today and what isn't pushed. It is made from Tako's own
records, so opening it asks boat nothing. **Stop** asks first only when an agent is at work. **Delete** is
for a stopped box whose agents are closed; it always asks, says what Tako last saw there that exists
nowhere else, and does nothing if that has changed since, if boat says the box runs, or if it belongs to
another Mac. This button is the only thing in Tako that deletes a box.

Tako looks for work twice (`BoxSnapshot`). The poll every five minutes counts commits, files, stashes, submodules and
repositories inside the project, but passes over folders of installed packages (`node_modules`, `.venv`, `target`, `Pods`,
`.next` and others). The full search goes in there too. It runs right before Tako stops a box, because a stopped one
can't be looked at. It has 40 s on the box, and the stop goes ahead after 45 s. Where it didn't run (boat stopped the box
by itself, or gave no answer) and the poll had passed something over, the list says "Not fully known" and the question names
those folders. "Unread" counts as work in both.

Project names are kept in `cloud/projects.json`, since a box's record holds only a key.

## What travels to the box as built

`CloudCarry` decides and sends, `BoxCarry` is the box's side. Each kind is one parcel (a tar whose
entries Tako names itself), sent as base64 in standard input in parts of 2.25 MB, since boat takes 5 MB
a command and keeps neither standard input nor variables in its history. Parts wait in the box's RAM
until the setup script checks the parcel's hash and puts it in place, under its lock, before the agent
starts. Every failure is a line in the pane, and the agent starts without that parcel.
Agents that start together share one question, one reading of the Mac and one upload per box; the box
keeps shared commits in RAM for an hour. What the user agreed to counts for the project, on all its boxes.
None of these agents depends on another: a failed upload, or one whose parts are gone, is made again by the
next, and env files or setup the box didn't find whole follow the agent a moment after it starts.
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
- The box makes its clone meanwhile: its own part of the setup is a script of its own for a box Tako hasn't
  set up yet, and the agent's part, which puts the work in place, runs once both are done.
- What was too much is remembered until the commits, `git status` or a changed file's size or time differ, so
  another try or another agent in the folder hears it at once. One refused for taking too long is looked at
  again after ten minutes. Edits git is told to ignore aren't in `git status`, so they are looked up each time
  and named beside a remembered refusal too.
- Too much is refused by its size alone, before a file is read: over 25 MB or 10,000 changed files by
  `git status` and their sizes, or unpushed commits that take over 100 MB in `.git` (a bundle of them is
  often far smaller, so between 25 and 100 MB they are packed to find out).
- All of it ends after 15 seconds, git included. The agent then starts from GitHub's version, and the pane
  says so and that pushing brings the rest.
- The pane has one line: what the box is doing, or what this Mac is (env files, agent setup, unpushed work,
  sending) while the box has nothing to do, or that the user is asked something. "Setting up the agent on the
  box" comes only once that has begun, and Return after a failure says "Trying again". A clone says how big the project is on GitHub.
- Files are read 4 MB at a time. The patterns for secrets take time that grows with a file and no faster:
  each starts at something files have few of, and no two starts read the same run of characters.
- Claude's worktree is made by Tako at the path Claude would use, so the work and env files are in it
  before Claude starts.

Known gaps: what was staged arrives unstaged. Git LFS content isn't sent. Carried commits count as work
that exists only on the box, until they are pushed. `~/.claude/rules`, plugins and MCP servers stay on
the Mac. Checked against real git and `/bin/sh` on a Mac with stand-ins for `tmux`, `flock` and boat, and on two
real boxes by the features live check below.

## Moving an agent

Use **Move to Cloud…** and **Move to This Mac…** on the card of a Claude Code, Codex or Antigravity
agent with a saved conversation. Only a click starts a move. The
code is `CloudMove` (the order), `MoveRecord` (what a crash finds), `MoveParcel` and `MoveLanding` (this
Mac's side), `MoveScripts` (the box's) and `SessionStore+CloudMove` (card, question, restart).

1. **Ask.** The sheet names the branch, unpushed commits, changed and new files, what stays because it
   looks like a secret, is too big, or is an edit git is told to ignore (`--assume-unchanged`,
   `--skip-worktree`; on the way back those come along), that the conversation can hold secrets the agent has read, what
   the move ends, who shares the folder, and the price. The place on a box is settled first, so the
   price is that box's.
2. **Rest.** Waits for the turn to end, or presses Esc if the user picks that. Messages queue from the
   yes on; keys are kept from the packing on. The yes (`MoveYes`) holds for 10 minutes and for its price:
   if the turn ends later, the box costs more or has stopped since, the same question comes again. In
   Phone Mode, where nobody can answer it, the move ends instead. The questions that come later, with the box up
   and paid for (its files, the CLI's own in the new pane), are a no after 10 minutes, and the card says so.
3. **Pack.** Tako includes Git work and the index. Claude Code brings its transcript and related files.
   Codex brings the dated rollout for the selected thread. Antigravity brings a SQLite snapshot
   including committed WAL changes. Codex and Antigravity returns require Python 3 with SQLite on the box.
4. **Send and prove.** The work goes the way a new agent's does (`BoxCarry`), with the setup script held
   before it starts anything (`TAKO_HOLD`); the conversation goes over ssh, never through boat's API.
   The box answers with its commit, the id of the tree on its disk, the id of its index and the hash of
   the transcript. All four must be this Mac's.
5. **Start there.** Check the conversation ID from the startup hook. Antigravity receives a
   verification prompt and can also report that exact prompt with the same ID. Recheck the source
   and the cloud worktree before switching.
6. **Switch.** Writing `switched` to `cloud/moves/<session>.json` is the moment the agent lives there.
   Only after it does the old process end. Every earlier failure ends the copy instead.
7. **Tell it.** One message with the new folder and branch and what was left out, ahead of the queue.

The way back is the same in reverse, always into a new worktree on a new branch. A box's clone is shared
by its agents, so stashes and other local branches with commits GitHub lacks come too, each as a branch
here under a name that is free (`MoveNames`: nothing git finds something else by, such as `origin/main`, a tag or
`HEAD`, nor one GitHub has a branch of, also one that this move is the first to hear of; the card names every new one); never as stashes, where the user's own next `git stash pop` would take
one. Those of a branch that another folder on the box has checked out stay there and are named. The folder an agent
left here is locked in git with the reason, so nothing cleans it up. An earlier copy of the conversation
is renamed, not deleted: with two under one id, Claude resumes neither.

**Repeat moves.** For Codex and Antigravity, Tako checks the local history against its departure
fingerprint, preserves the original beside the returned file, and records how to undo an interrupted
replacement. A later move back to the same box sets the last cloud copy aside only if its contents
still match. If either side changed independently, preserve the copies and investigate before retrying.

**Credentials and dependencies.** Moved tabs approve their own env files. A failed move remembers
the selected paths for up to ten minutes for a retry in the same tab and box slot. Tako attempts
to remove temporary copies on close and before a managed stop. Unexpected stops can retain memory.
Other processes in the same box account, including package installation scripts, can access secrets.
Only move trusted repositories. Separate CLI logins and history may persist.

**The box's end** (`MoveBoxes`) decides what is started, filled, checked and ended there; `CloudSessions`
only lends it connections, so the tests run it as it is, on the real `BoxManager`.

- *Which box.* The one a new agent would get, with the same question when all are full. It is in the
  session (`cloudBox`) and in the record of the move, so a crash ends the copy on the right one.
- *Money.* Only the click on a question that names the price may start a box. If it stops during the
  move, that is a failure; nothing starts it again, and neither does the pane that opens after the move.
- *GitHub.* A move to a box without the clone asks what a new agent's start asks (`GitHubConsent`), before
  anything is packed or a box starts, and again when another box is chosen. A no, or nobody there to ask, ends
  the move; "Stop Moving" takes the question down. The price is looked at after it.
- *A clone under way.* The box's part of a new agent's setup may still clone in a script of its own. The
  move's setup waits for the same lock, so nothing is put into a clone that isn't whole.
- *Sign-in.* An agent keeps its account; its file history goes to that account's folder on the box
  (`BoxSignIn.claudeHome`). After the local move preview and price confirmation, Tako checks a
  box-owned login before packing the conversation or uploading project files. Shared Codex
  credentials are checked after local packing and before upload, using a temporary RAM folder.
  If the box needs its own login, the original session stays on the Mac.
  Choose the provider's **Sign In** button on its row to open a terminal on that same running box.
  **Show Sign-In** returns to the existing pane. While that pane is selected, Tako can open the
  provider's recognized sign-in link once in the Mac's default browser. If it doesn't open, follow
  the link printed in the pane. Enter the Codex device code in the browser. For Claude Code and
  Antigravity, follow the provider's instructions to paste the result in the sign-in pane.
  You may need to sign in again after a stop. A sign-in pane counts as an open pane for up to five
  minutes, subject to the usual limits. The **Signed in** card is a UI hint. Choose **Retry Move**
  on the original row to check the login again and resume the transfer.
  Placement prefers that box while it is running and has room. If the box stopped, use **Retry Move**
  to review the cost of starting it again.
- *Progress.* The row and tile show the direction and current step while moving. The Cloud badge
  stays on the session while remote. A failed move leaves the reason on the row until retry,
  dismissal or app exit.
- *Startup.* Local packing overlaps remote worktree discovery. The work and approved setup
  uploads can run together. npm, pnpm and Yarn Classic prefer cached downloads on the Linux
  box. The move still runs the locked install and verifies the checkout before switching.
  Claude must resume its existing conversation. While waiting for the matching startup hook,
  Tako checks for a missing agent, startup errors and common prompts. Only a status code
  comes back from the diagnostic. A folder approval is tied to the exact pane and prompt.
- *Whose start.* A move asks for its box under an id of its own, and only that keeps the start going:
  an idle pane on the same box doesn't, nor does the moving agent's own on the way home.
- *Nothing left over.* What a move packs lies in `~/.tako/moves/<tmux session>` on the box. It goes once it
  is here, after a failure, with the copy that is ended, and at the agent's next start there after a crash.
- *How much comes home.* At most 200 MB zipped, 1 GB unpacked and 200,000 files, and it must fit on this Mac's disk with
  500 MB to spare (`MoveLimits`). What the box says is checked before anything is fetched; the limits are
  then kept here too, whatever it said.
  What the agent's folder will take is measured by this Mac before a file of it is written (`MoveMeasure`): its
  commit's files, counted only up to the room there is, and what the patches make, read from the patches. A patch
  in any form but the one the box's git writes is refused. Then git puts it all together in an index of its own, and each
  file counts as large as `.gitattributes` may make it (`ident`, `working-tree-encoding`, line ends). What can't be
  taken away again after a failure is named on the card. Not measured: what LFS fetches after the yes.
- *Ending copies.* A copy to be ended is written down first. It is off the list only after a run that
  was asked to end it and worked. When the box never answered a start, the copy may still appear: it
  stays on the list, and `endStragglers` ends it when it shows.
- *Chrome.* A helper in the user's Chrome never moves, and one an agent has closes when it comes home.

**Git's own programs** (`GitPrograms`). Filters, text converters, diff and merge drivers can be scripts of the
project, so git runs none of them in the new folder until the user has been asked. The folder is made in
`.git/tako-landing`, where Tako's clean-up, the janitor and new agents don't look, and gets its place among the agents'
only after that (`MoveLanding.settle`); a crash meanwhile leaves it there, named on the card. The project's files
they name are compared like a hook's, and a filter Tako doesn't know is asked about. Files that go through a filter, such as LFS, lie there as pointers until
then; after it git makes them again with the filter on.

**What may run on this Mac** (`MoveTrust`). On the way back, before anything starts, all of `.claude`, `.codex`,
`.agent`, `.agents`, `.gemini`, `.antigravity`, `.mcp.json`, every `CLAUDE.md`, `CLAUDE.local.md`,
`AGENTS.md`, `AGENTS.override.md` and `GEMINI.md` with what they take in by `@path`, and the
files that settings name, and the folder of git's hooks if `core.hooksPath` puts it in the project, are compared by content with GitHub's default
branch as this Mac had it before the move, and with the commit the agent left with. Anything else is named
and asked about, what can run something first and all of it at the end; a no leaves the agent on its box. Commands of hooks, helpers and MCP servers, in the project's
settings and in the user's own, are followed to the files they run (`MoveCommands`) only when each is one
plain call of a script by its full name. With any file of the project changed, every other command is named
and asked about: `npm run lint`, `node ./server`, `npx`, anything with `&&`. There is no list of dangerous
ones to keep up. A program in a `bin` folder is known by its name only where no box can have put it: in the project
(`.venv/bin/python`), or where a link leads through it, it is one more file to compare, and in the folders of agents
that came home before it is asked about. What a script loads in turn isn't followed: an unchanged one of the project,
one that is given a file of it, and git's hooks in it are named as soon as any file there differs that isn't plainly a
text, a picture or the like (`isCode`). So are the hooks in `.git/hooks`, or wherever else git takes them from: they are
this Mac's, but may call a file of the project (Git LFS's own four don't). Filters are held to more than a hook's command, as they
run on the box's files: Git LFS and git-crypt are known by name, any other is asked about. What skills and plugins do isn't seen: both questions say that, and the first also that code from the box will run here. The permission mode never comes home wider than the agent had
here or the user's own new agents get, and it is always passed: a resumed conversation would otherwise take up
the mode it had on the box.

**Meanwhile, on the card.** Once its work is being packed, what the user types, pastes, drops or dictates is kept
and goes into the prompt after the move; the card says so. A picture is refused with a beep. Text pasted
before that counts as a draft, and the move waits for it; so does a picture pasted with Control-V, for the
seconds until Claude shows it. Kept text is let go of only once it is typed, also over a lost link or a restart; until then it is in
`typed/<session>.txt` too, for the user only to read, so that a crash of Tako doesn't lose it (`KeptText`). When boat
makes the box's start wait, the card says which limit and for how long, and "Stop Moving" then starts no box.
A start that costs extra at boat is asked about, as for a new agent, and a no leaves the agent where it is.

After a crash the record decides before any session starts: earlier than `switched` the agent is where it
was, from it on where it was going. The other copy is ended on the box, at its next setup if it is off.
Where the copy goes is in the record before any of it is there. A copy on a box is taken away again
(`MoveScripts.takeBack`) while the box runs and nothing is in it but what this Mac sent or GitHub has;
otherwise the agent's card names its folder and branch. What had arrived on this Mac is never deleted,
since the box may be gone by then: the card names the folder, the branches and any hidden refs.

Each move keeps the box it reached for itself, so another one that connects, or fails to, changes nothing for
it; the ssh link is one per box. What a failed move couldn't take off the box is written down
(`MoveJournal.leave`), named on the card, and tried again whenever Tako connects to that box, its link comes
back, or a move reaches it (`MoveBoxes.tidy`): with the comparison above, and never ending the agent itself if
it lives on that box by then. A move that fails while Tako runs takes its copy away by the same comparison: the
copy may have run for a moment, or somebody was in its folder. Files git ignores count when they are newer than the
mark that is made once everything has arrived.

Not offered: Codex (it finds a copied rollout, but asks which folder to use) and agy (unknown). Refused in
words, by the same script on both sides (`MoveScripts.refusals`): a repository inside the project, a submodule
with changes or commits that aren't pushed, files under a git filter such as LFS, also in unpushed commits. A filter git can't run
(git-lfs isn't installed, or isn't on the PATH of an app opened from the Finder) is named with its file too.
Besides these a merge or rebase in progress, a secret in an unpushed commit, and work over the limits of
`LocalWork`. A move to the box leaves stashes and other branches on this Mac, and says so.

The isolated tests exercise all three agents with real repositories and files and stand-ins for
the agent processes, SSH and tmux. An authenticated round trip still needs checking for each CLI.

### Trying a round trip

1. Pick a small, trusted GitHub repository with no production keys. Use a fresh test tab and a
   disposable marker such as `TAKO_TEST=ok` in a Git-ignored `.env`. Leave other env files unselected.
2. Send a message with a unique phrase. After the agent replies, use **Move to Cloud…** on its
   card. Leave the original checkout alone. The move may ask to sign in to the box once.
3. In that same tab ask for the phrase, the current folder, and a new file `roundtrip.txt`.
   Ask the agent to check the marker by comparing it with `ok` without printing any secret values.
4. For an HTML preview, serve only a folder of public test files through a dev server. Click
   the port on the agent card to open it in the Mac’s default browser. Stop the server when done.
5. Use **Move to This Mac…**. Verify the phrase, the new file and the new branch in the same tab.
   Confirm the original checkout is unchanged. Repeat once to check that a previous copy doesn’t
   block the next trip. Run the same check with each CLI.

If a move stops, read the card before retrying. Never delete a box that may hold the only copy of
your work. A stopped disk is temporary and an idle stop does not push changes to GitHub.

`LIVE_MOVE=1 Tests/CloudHarness/run.sh features <repo>` is that round trip with a stand-in for Claude on both
sides, for at most one box and $0.25. An agent on this Mac with an unpushed commit and
staged, unstaged and new files first fails to move twice (signed out on the box; a copy that never reports in)
and has to be the same process with the same files and conversation, with nothing left on the box. Then it
moves, works there, is refused on the way back over a repository inside its folder and once more over a file
Claude would load by itself, and comes back into a new folder with its stash, its second branch and an
ignored file that was staged. Commit, files, what is staged and the conversation are compared each time, and every turn
has to be in the conversation once. Until a move counts, both copies exist for some seconds, the new one with
nothing to do; the check doesn't claim otherwise. Not covered: Claude itself, the menu and its question,
moving in the middle of a turn, and a crash of Tako on a real box.

## An agent's browser on the Mac (built; the fence tried in real Chromium, not yet with a real box)
A cloud agent has the browser tools a local agent has. Its browser is a tile under it on the Mac, which
the user can watch and use (`Cloud/Browser/`, `IPC/Bridge+Browser.swift`).
- **Tools**: `POST /browser` on the bridge, an MCP server named `browser`, for Claude, Codex and agy
  (`ht mcp browser`). The list is the local one less uploads, traces, dialogs and every argument that names a
  file: about 10 KB. Listing starts nothing; the first call opens the browser. Off for everyone:
  `defaults write <bundle id> cloudBrowser -bool NO`.
- **Behind a fence.** One empty profile per box, in memory only: none of the user's logins, gone with the
  last agent there that has a browser (below). Everything it connects to goes through a proxy in Tako (`CloudBrowserProxy`) that looks
  the name up, judges the address and dials that address (`CloudBrowserReach`). So a redirect, a subresource or a
  name that changes its answer is judged as a typed address is. Refused: this Mac, private, link-local,
  carrier, multicast and metadata addresses, those inside IPv6 ones (also in a network's own NAT64 prefix), this
  Mac's own networks, the rest of the home's IPv6 /48, and the router's public IPv4 address when the router tells it.
  Names only a local network has (`.local`, `.lan`, `.internal` and the like, and single words) are refused before any
  lookup: how long the answer took told whether there is such a machine.
  The box hears one reason for all of them and never an address; the user's menu shows it. If the fence can't be
  set up, no browser opens.
- **`localhost` is the agent's box**, through the ports Tako forwards from that box and no other. Opening a
  page there opens the port (`ForwardedPorts.lead(to:box:)`) on a random number of this Mac; a no holds for two seconds.
- **Its own pages only.** chrome-devtools-mcp runs on the Mac, in a sandbox that reaches one port: a filter on the
  DevTools protocol (`DevToolsGate`) that knows the agent's tabs by Chromium's ids. Other pages don't exist behind
  it, and commands for cookies, files, downloads or the whole browser are refused. The rules on a page are held by a
  connection of its own (`CloudPageGuard`), so a page that breaks it closes itself and no other.
  The sandbox lets it write no file at all. Its files are checked against a fixed hash before every start
  (`CloudBrowserProgram`), and npx, which downloads them, runs nothing of them and gets none of Tako's environment.
- **It says whose it is.** "Cloud · @api" stands in the address bar, the tile's header and the sidebar (`CloudMark`), outside
  the page, which can't draw over them.
- **Pages can't** open files, download, print, read or write the clipboard, use WebRTC, ask for the user's
  certificates or hold the app up with a dialog.
- **Sizes**: an answer of the browser tools is dropped past 32 MB; text 100 KB, pictures 500 KB (scaled down off the main thread; one too large
  for the helper is taken again as a JPEG), zipped on the way. The way of the tools holds at most 1 MB for a reader that lags and
  then stops reading from Chromium; a connection whose reader takes nothing for 20 seconds ends. Four tabs an
  agent, twelve helpers at once; one unused for five minutes stops.
- **The user can open one refused address** to the agents on a box: "Allow …" in the browser's menu, after a
  question. Never Tako's own ports or a cloud's metadata address.
- **The box's Claude runs with `--no-chrome`**, so it doesn't look for the user's own Chrome.

What code on a box can still do with it: open any public site from this Mac's address (so anything that
trusts that address, or a VPN's public names); act in whatever the user signs in to in one of these browsers;
use the Mac's processor and network within the limits above; show the user a misleading page in the tile; and try a
hole in Chromium itself. Copying is stopped by a script in the page, not by Chromium.

### In a process of its own (built, run with real Chromium on CI)

A page that floods the console, its title or another frame with messages makes Chromium's memory grow by up to
2 GB a second until it ends itself. While that Chromium was Tako's own, Tako ended with it. So the cloud browsers
have another one: `Tako Browser.app` inside Tako.app (`Sources/TakoBrowser`), which paints pages into pictures
that Tako shows in the tiles (`CloudChromium`, `CloudTile`). A page that ends it takes the other cloud browsers
along, with what was signed in to there. Tako, the user's own browsers and all agents go on.

- **Sign-ins last as long as their agents.** What is signed in to in a cloud browser is in this process's memory only.
  A page nobody uses closes ten minutes after it was hidden or last used; the process stays for the sign-ins, with no page, while an agent on that
  box with a browser still runs. They end when the last such agent exits, sleeps, is closed or is on another box, when
  the box stops, or when the user closes those agents' browsers (`CloudBrowsers.endSignIns`, with every process poll).
  With no page it costs 114 to 136 MB and 0.1 to 0.3% of a core (measured on a Mac with the real process, after a still
  page, a canvas, a video and four canvases at once).
  An open page then closes and says so. The empty tile says the same before anybody signs in. A site that keeps its
  sign-in with the page itself (`sessionStorage`) still forgets it when the page closes.
- **Its life.** It starts with the first cloud browser and ends 10 seconds after the last page closed and the last box's
  sign-ins ended; who has none pays nothing. It ends when Tako quits or is killed: its input closes, and it watches Tako's process too. While a page
  is looked at or used it is asked every 5 seconds whether it is there, and ended after three asks without an answer.
- **When it dies** each of its tiles says so and why (it crashed, didn't answer, had grown to so many GB, or was ended
  by something on this Mac) and has Reload. A tile doesn't come back just by being shown, since
  its page may be the one that did it; Reload or the agent's next call opens it.
- **What it gets**: no environment of Tako's, no Keychain, an empty folder that goes with it (it starts in,
  and removes, only a folder with Tako's own name directly in the user's temporary folder). It is not sandboxed:
  it runs as the user, as Tako's own Chromium does, and Chromium's own sandbox holds its pages.
- **The channel** is its input and output, which only Tako holds, in JSON lines (`Sources/BrowserWire`). Pictures come
  over a Mach port under a random name, and only those the kernel says are from this process are taken. What a page
  may not do is decided in that process, beside Chromium.
- **Its DevTools port** is on loopback, as that of the user's browsers is, so any program of the user's can
  reach it. A box can't: the fence refuses Tako's ports, and this process's count as Tako's.
- **Painting.** Chromium paints when a page changes, at most 60 times a second, and pictures come over only
  while the tile can be seen. A page runs while it is seen, and for a minute after an agent's last call.
- **A page's menu** (right click) shows only within two seconds of the user's own click, so an agent's click never
  puts a menu on the screen. It has the commands that stay on the page: back, reload, copy, paste and the like.
- **A refused download** is said in the browser's notes and to the agent.

**Later**: VoiceOver can't read these pages; nothing can be dragged in or out; there is no Developer Tools window.
The user's own browsers have all three.

**Measured with real Chromium** (`Tests/BrowserLive`, run by `browser-live.yml` on a CI Mac, so these are that Mac's
numbers). The first page shows after about 0.6 seconds, a second one after 0.07.

| 12 seconds each, two rounds | Own process | As the user's browsers |
| --- | --- | --- |
| A still page | 1.2-1.3% of a core, 200 MB | 1.6%, 163 MB |
| A small animation | 1.5-1.9%, 193 MB | 1.3%, 152 MB |
| A canvas at 60 frames a second | 37-38%, 248 MB | 25-27%, 214 MB |
| A video | 33-36%, 305 MB | 27-29%, 280 MB |

- Killed or stuck, both tiles say why and Reload brings them back; the user's own page goes on. A stuck process is
  ended after 18 seconds.
- A page that floods the console, its title or a frame is stopped after 0.5 to 2.4 seconds, with that process at
  501 MB at most and Tako's main thread held up for 87 ms at most. The other cloud page goes on.
- Dropdowns, right click, dead keys, Japanese, the Mac's Command and Control keys, copy and paste, scroll, zoom and a refused download work, and a click
  shows after 20 ms (the middle one). The fence holds: no other port of the Mac, no file and no DevTools.
- On macOS 15 and 26: the same from workers of each kind and over QUIC; no clipboard, camera, new window or other program;
  the marks. A flood through the tools' own way: Tako grew by 8 MB, and another agent's tools answered within 8 ms.
- Written, not run yet: a `mailto:` link leaves the page where it is, the page before an error page opens again, and a
  dropdown past the page's top edge doesn't cover the address bar.
- Its processes and its folder are gone within seconds of Tako's end, also when Tako is killed. A small shell that starts
  before Chromium does removes the folder: one started as the process ended left it behind in about half the runs, and
  why isn't known.

**Not checked on CI**: a trackpad's phases, momentum and pinching, the user's own keyboard layouts and input methods, two
screens, and the camera of a Mac that has one.

## Several boxes per project

Code: `Cloud/ProjectBoxes.swift` (who goes where), `Model/SessionStore+Boxes.swift` (the question), and
the box's number in `CloudProject`. Tests: `ProjectBoxesTests`.

- **Keys.** A box's key is the project's key for the first box, as before, then `<key>-2`, `<key>-3`.
  It keys `boxes.json`, create requests, links, stops and the `tako-project` label at boat, so each box
  has its own idle clock, setup, warnings and lost-work notes. `BoxLedger.Run.project`, the bridge's
  registry, env-file answers and sizes use the project's key, `CloudProject.projectKey`. Old files load unchanged.
- **An agent stays on its box.** Chosen once, before it is among the sessions, and saved
  (`LaunchSpec.cloudBox`, `CloudSessionPlan.box`). Restart, reattach and reopen go back to it.
- **Full** is one agent for each CPU: 4 on the default box, 2, 8 or 16 on the others. Running boxes fill
  first, lowest number first, then one that isn't running. Places are handed out one at a time and
  kept for 10 minutes until the agent arrives. At most 10 boxes per project.
- **Another box takes a yes** with the price and what today's limit has left. The user's own agents ask
  when the boxes are full, and that yes holds for the project until midnight or until Tako quits; "Don't
  Allow" puts the agent on the running box with the fewest. A task's helpers use the number of boxes in
  their own yes. When nobody was asked, only running boxes are used.
- **Money is counted for all boxes together**: today's limit and a yes's dollars have one ledger, and a new box gets only
  the time that the others' auto-stops leave.
- **boat's own limit** (`GET /limits`) is asked before a second or later box and said in words; boxes
  about to start count too.
- **One team.** Agents of a project see and message each other across its boxes, through the Mac.
  Branches carry eight characters of the session's id, so two boxes never push to the same one.
- **Live check.** `Tests/CloudHarness/run.sh features <repo>` starts five agents on two real boxes, the way a
  click does, in a clone of its own of a public repo. A small program takes Claude's place on the box, so
  nobody signs in, and every secret is made up. It checks what travels and that no secret stays anywhere it
  shouldn't, one upload for three agents that start together, a second box with its env files and its cost,
  a web server opened on the Mac, and a box stopped and started again. boat may keep a stopped box's memory:
  the check says whether it did, expects the same process and conversation then and a resumed one
  otherwise, types a line into the pane and waits for its hook, and wants a sent sign-in gone from RAM in
  both cases. `LIVE_COLD=1` runs only that part, with one agent and another box size after the stop, so that
  the agent has to resume. `LIVE_TEN=1` starts ten agents at once instead, and checks the boxes they went to,
  one env upload for each box, a folder for each agent and the questions asked, and prints the time until all
  were ready and each box's free memory (with small programs in Claude's place). `LIVE_LINK=1` checks one agent's link instead,
  and `LIVE_MOVE=1` one agent's way from this Mac to the box and back (see "Moving an agent").
  `LIVE_SEARCH=1`, alone or with `LIVE_COLD=1`, also prints how long the poll's look for unpushed work and the full search take
  on the box, cold and warm, without and with a real `node_modules`. Every run prints the setup's own parts, ssh's reload among them. It refuses any box it isn't about, deletes
  the ones it made, also after a failure or Ctrl-C, and asks boat about each. Not covered: Claude,
  Codex and agy themselves, their sign-ins, and Tako's real terminal. CI builds the driver (`cloud-harness` in app.yml); nothing runs it by itself.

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
  `notify_user`, `task_result`, `start_agent`, `close_terminal`, and `ask_chrome`
  once the user turned it on (below). Everything else is refused until it is added there. `agent_changes` is
  out because it reads the Mac's checkout, not the box's.
- **Its helpers are cloud helpers.** `start_agent` from a box is rebuilt from the task, label, model,
  effort and wished-for number alone: same kind, same account, same project, own worktree, always in the
  cloud. A folder, a command, `where: mac` or another kind is refused. It never starts one without a yes
  given at the Mac or covering its parent, puts at most 10 into the question, and after a no the project's
  boxes can't ask for ten minutes. A helper's helper starts none. It closes only helpers it started, and
  besides its project's cloud agents it can write to the agent that gave it its task.
- **Nothing it sends is looked up on this Mac.** Hook kinds and fields are allowlisted
  (`RemoteHooks`), so paths are dropped, and its conversation ids are never used to find transcripts,
  usage or checkpoints here. Its rate limits stay on its own card.
- **It can't stall Tako.** Bodies are capped at 1 MB, JSON-RPC ids at 256 bytes, and answers are
  written off the main thread with a timeout.

Known gaps: a box can still hold many connections open at once (each is bounded, their number isn't).
Code on a box that keeps it busy on purpose runs until the daily limit. Boxes made before 2026-12-22
carry no Mac label, so the clean-up doesn't see them if Tako's record of them is lost.

## The user's own Chrome (built, not yet tried with a real Chrome)
A cloud agent never reaches the user's Chrome. It can ask a helper on the Mac, in words, and gets words back
(`Cloud/ChromeHelper/`, `IPC/AskChrome.swift`, `IPC/ChromeHelperGate.swift`).
- **On by a click at the Mac, per agent**: "Let It Use My Chrome…" in the agent's menu, while "Let agents use my Chrome"
  is on in Settings. The question says what it means: code on the box can ask for anything on the sites the user is
  signed in to, and it isn't limited to certain sites. Phone Mode doesn't skip it. The card shows "Uses your Chrome" and Stop.
- **The helper** is a local Claude session under the agent's row, on the Mac's own sign-in, started with documented flags
  (`--chrome --restricted --strict-mcp-config --tools ""`, default permission mode, auto and bypass modes locked out). A hook
  refuses every tool but the browser ones it needs: no Mac files, no page scripts, no batches, no saved screenshots.
- **Only the user answers its permission requests**, on its card, its banner or in its terminal. Phone Mode and remembered
  answers leave them alone, it can't be handed to Sumi, and the control socket refuses everyone who names it, except
  the user's own list, focus and close.
- **`ask_chrome(task)`**: 2,000 characters in, 8,000 out, one at a time, 6 in 10 minutes, 10 minutes each with the user's
  time to answer included. A task that runs out of time ends the helper. It arrives marked as untrusted text from an agent.
- **It ends** with the agent (a restart too), the link to its box, the setting or Tako. Tasks are dropped then, never asked
  again; the helper is never saved, and Claude keeps no transcript of it. The agent's timeline says that a task was asked
  and how it ended, nothing of what was asked or read.

Known gaps: an agent that listed its tools before the setting was turned on doesn't see `ask_chrome` until it restarts.
What Claude asks about, and how often, is Claude in Chrome's own choice: Tako passes on every request it makes. With
several browsers connected to the account, the helper can't choose between them.
