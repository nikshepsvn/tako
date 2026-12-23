<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/banner-dark.jpg">
    <img src="docs/images/banner-light.jpg" alt="A clear glass octopus in front of an arched window, holding up a small cloud" width="100%">
  </picture>
</p>

<h1 align="center">Tako</h1>

<p align="center">
  <b>Know which agent needs you.</b><br>
  Run Claude Code, Codex and Antigravity side by side on your Mac.<br>
  Tako watches them all, and shows you the one that’s waiting.
</p>

<p align="center">
  <a href="https://nokeep.ai/tako">Website</a> ·
  <a href="#install">Install</a> ·
  <a href="docs/features.md">Everything it does</a> ·
  <a href="docs/internals.md">Internals</a> ·
  <a href="#how-it-compares">Compare</a>
</p>

<p align="center">
  <img src="docs/images/workspace.png" alt="Tako: three agents in a grid. One waits on an approval with Allow and Deny on its card and a Sumi tag, since its prompts are handed to Sumi; one has finished and is ready for review; a dev server is listed in the sidebar, and the inspector is open" width="100%">
</p>

Running five agents isn't hard. Keeping track of them is: which one is stuck on a question, which one finished, which two are about to edit the same file.

Tako runs the real `claude`, `codex` and `agy` in real terminals, with the settings, skills, MCP servers and logins you already have. Around them it adds what a terminal can't: every agent's state at a glance, answers in one click, and the changes ready to review.

Free, open source, and made by [nokeep](https://nokeep.ai). **蛸 (tako)** is Japanese for octopus.

## From task to merge

**Hand it over.** Tell **Sumi**, an agent that runs your other agents, what you want: *"Split the orders feature across two agents"*, *"When @api is done, tell @web"*. It starts them, connects their work and answers routine questions when you ask it to. Pushes, deploys, deletes and anything with secrets still come to you.

**Answer in one click.** When an agent wants to run something, the exact command appears on its card with **Allow · Always · Deny**. Answer there, from the notification, or with `ht approve @api` in any shell.

**Keep working.** Hidden agents drop to background speed, idle ones can sleep until you message them, and big builds wait their turn, so your Mac stays quick.

**Check the work.** Read the diff for a branch, or for a single turn. Comment on lines, undo just that turn, then commit, open a pull request and merge.

**Go past your Mac.** Move an agent to a cloud box on your own [boat.dev](https://boat.dev) account and bring it back later, with its unsaved work. It's off until you set it up, with a daily limit you choose ($1 to start).

<p align="center">
  <img src="docs/images/panels.png" alt="Three panels: the sidebar with each agent's state and an inline approval; the inspector's Activity tab with a recap and timeline; and its Info tab with tasks, usage and actions" width="100%">
</p>

## Everything within reach

| | |
|---|---|
| **All your accounts** | Add each Claude and Codex account and see what's left on it. When one runs out, carry on with another. |
| **A browser for every agent** | Real Chromium beside the terminal, one per agent. It clicks, types, takes screenshots and reads the console while you watch, and you can take over. Your everyday Chrome stays out of it unless you say so. |
| **A copy of the code each** | Every agent can work on its own branch in its own folder. |
| **Agents that talk** | They message each other by name, share a board, and hand over what they finished. |
| **Your phone** | Step away and routine requests carry on. Questions and risky ones reach you in the Claude app. |
| **One shortcut** | **⌃⌥Space** in any app: type a task, and an agent starts on it. |
| **Native and quick** | Swift and AppKit, with terminals drawn by Ghostty's own Metal engine. Your Ghostty config just works. |

The [full tour](docs/features.md) covers all of it.

## Private by design

- **No account, no tracking, no server of ours.** Your agents talk to their own makers, as they do in any terminal.
- **Your Claude Code and Codex settings stay as they are.** Tako adds its hooks and tools each time it starts an agent. Antigravity only reads tools from its own config file, so Tako adds two entries there, which do nothing outside Tako. [How that works](docs/internals.md#nothing-global-is-modified).
- **Agents can't approve each other.** Tako tells you and your agents apart by what macOS says about the process, not by what it claims. [The security model](docs/internals.md#security-model), and its limits.
- **The cloud is your choice.** Code on a box can read what you send there. Tako asks before it copies env files, and never copies Claude's sign-in from your Mac.

## Install

There's no download yet, so you build it from source. You need macOS 15 or later, Xcode 16 or later, and [Homebrew](https://brew.sh).

```sh
brew install xcodegen zig@0.15
git clone https://github.com/nokeepai/tako && cd tako
scripts/build-ghosttykit.sh   # once: builds the terminal engine
scripts/install.sh            # builds Tako, puts it in Applications and opens it
```

You also need at least one of [Claude Code](https://docs.anthropic.com/en/docs/claude-code), [Codex](https://github.com/openai/codex) and [Antigravity](https://antigravity.google) (`agy`), installed and signed in. Agents' browsers need Node.js.

### Your first minute

1. Type a task into *Ask a new agent…* and press Return. The agent gets a name and its own copy of the code.
2. When its card turns amber, it needs you. Press **Allow**, or **⌘J** to jump there.
3. When it says ***Review +n −m***, press **⌥⌘R** to read the changes, comment, commit or merge.

Or do it from any shell (Tako menu ▸ *Use ht in Your Shell…*):

```sh
ht new claude --worktree --task "fix the flaky auth test"
ht send @api "users.name is now display_name"
ht approve @api
ht ls
```

## Use nokeep's models

Claude Code agents in Tako can run on the [nokeep API](https://nokeep.ai/api) instead of a Claude plan. Save this as `.claude/settings.local.json` in a project, and every Claude agent you start there uses it:

```json
{
  "env": {
    "ANTHROPIC_BASE_URL": "https://nokeep.ai",
    "ANTHROPIC_AUTH_TOKEN": "your nokeep key",
    "ANTHROPIC_API_KEY": "",
    "ANTHROPIC_MODEL": "deepseek-v4.1-flash-1214-uncensored",
    "ANTHROPIC_DEFAULT_OPUS_MODEL": "deepseek-v4.1-flash-1214-uncensored",
    "ANTHROPIC_DEFAULT_SONNET_MODEL": "deepseek-v4.1-flash-1214-uncensored",
    "ANTHROPIC_DEFAULT_HAIKU_MODEL": "deepseek-v4.1-flash-1214-uncensored",
    "CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS": "1"
  }
}
```

Keep that file out of Git, since it holds your key. Don't pass it with `claude --settings`: that replaces the settings Tako adds, and the agent's state stops updating. This works for Claude Code agents only for now. More in the [Claude Code guide](https://nokeep.ai/claude-code-api).

## How it compares

There are three kinds of tools for running agents in parallel. Tako takes the best of each:

| | **Tako** | tmux managers<br><sub>Claude Squad, dmux</sub> | Workspace apps<br><sub>Conductor, Emdash, Paradev</sub> | Agent terminals<br><sub>cmux</sub> |
|---|:-:|:-:|:-:|:-:|
| Real agent CLI in a real terminal (your config, skills, MCP) | ✅ | ✅ | ◐ often a chat UI | ✅ |
| Native app, GPU terminal | ✅ Swift + libghostty | — terminal UI | ◐ mostly Electron | ✅ |
| Live state from the agents' own hooks | ✅ | ◐ | ✅ | ✅ |
| Approve the exact command from a card, notification or CLI | ✅ | ✗ | ◐ | ✅ |
| A git worktree per agent | ✅ | ✅ | ✅ | ✗ |
| Agents message each other by name and delegate subtasks | ✅ | ✗ | ◐ | ◐ |
| A real browser per agent that you can watch and take over | ✅ | ✗ | ◐ | ✅ |
| Diff review, line comments, PR, merge | ✅ | ◐ | ✅ | ◐ diff and comments |
| Per-turn checkpoints with revert | ✅ | ✗ | ◐ | ◐ conversation only |
| Several Claude and Codex accounts, move an agent across | ✅ | ✗ | ◐ Paradev | ◐ hosted router |
| Open source | ✅ MIT | ✅ | ◐ varies | ✅ GPL |

<sub>✅ yes · ◐ partly, or only some tools in the group · ✗ not offered or not documented. Each tool's own README and site, as of December 2026. Something out of date? Open an issue and we'll fix it.</sub>

**When something else fits better.** On Linux or Windows, or living entirely in tmux over SSH: Claude Squad or Emdash. If you mostly use agents other than Claude Code, Codex and Antigravity (Gemini, Amp, OpenCode), the workspace apps cover more of them today. If you want agents in containers, look at Sculptor. Tako is for the person on a Mac running Claude Code, Codex and Antigravity hard, who wants one fast, native place to steer all of it.

## Contributing

Issues, ideas and pull requests are welcome. Build with `scripts/run.sh`. Before you open a pull request, run the tests (`xcodebuild … test`) and `scripts/lint-design.sh`, which keeps the interface on one design system. Changes to how agents are launched or identified need tests, since that's the security boundary. [Internals](docs/internals.md) has the build commands and a map of the code.

## Credits

Built on [libghostty](https://github.com/ghostty-org/ghostty) (MIT), [CefSwift](https://github.com/Rajaniraiyn/CefSwift) (MIT) and [chrome-devtools-mcp](https://github.com/ChromeDevTools/chrome-devtools-mcp) (Apache-2.0). Made for Claude Code, Codex and Antigravity; not affiliated with Anthropic, OpenAI or Google.

[MIT license](LICENSE)
