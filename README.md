# rex-agent-fork

Highlight text in **Claude Code**, **Codex**, or **agy** inside [Superlogical Rex](https://www.superlogical.com/rex/docs/what-is-rex), then keep the copy or fork the session into a right split.

## How it works

No background daemon, LaunchAgent, or systemd service runs. Everything triggers on demand from Rex's own `init.lua`.

Highlight text inside a Rex pane running a supported agent CLI and press **`Cmd+C`** (or **`Alt+Shift+F`** anytime from your current clipboard):

1. Rex copies the selection to your clipboard (`pane.copy`).
2. A **centered floating Rex pane** (`session.new_layer`) pops up over the terminal showing the copied excerpt and a focused multi-line prompt box:
   ```text
   ╭─ Fork Claude Code (session 8f3a1c…) ─────── Split: RIGHT [Tab] ─╮
   │ Copied to clipboard:                                            │
   │ > Error: connection refused on 127.0.0.1:8080                   │
   ├─────────────────────────────────────────────────────────────────┤
   │ Fork prompt (optional — press Enter to fork immediately):       │
   │ Investigate why port 8080 isn't listening█                      │
   ├─────────────────────────────────────────────────────────────────┤
   │ [Enter] Fork right   [Shift/Alt+Enter] New line   [Esc] Copy    │
   ╰─────────────────────────────────────────────────────────────────╯
   ```
   - **`Esc`** (or `Ctrl+C`) -> Closes the floating pane, keeps your clipboard copy, and returns focus to the agent pane.
   - **`Enter`** -> Natively forks the active agent session into a **new split right pane** with the excerpt (plus your optional instruction).
   - **`Shift+Enter` / `Alt+Enter` / `Ctrl+J`** -> Inserts a new line in the prompt.
   - **`Tab`** -> Toggles split direction (`RIGHT` <-> `DOWN`).

Outside agent panes (normal shells, `vim`, logs, etc.), **`Cmd+C` behaves identically to normal copy** — zero popups, and clipboard text is never sent to non-agent remote panes.

## Supported Agents

| Agent CLI | Session Detection | Native Fork Command |
| --- | --- | --- |
| **Claude Code** (`claude`) | `SessionStart` hook (`~/.claude/settings.json`) + open FD fallback | `claude --resume <id> --fork-session -- "<prompt>"` (fallback `--continue --fork-session`) |
| **Codex CLI** (`codex`) | Live PID open FD lookup (`/proc/<pid>/fd` / `lsof`) + optional `--codex-hook` | `codex fork -- <id> "<prompt>"` (fallback `codex fork --last`) |
| **Antigravity** (`agy`) | Live PID open FD lookup (`presence/<id>.lock` / `conversations/<id>.db`) + `SessionStart` hook | Opens `agy --resume <id>` in the split, waits for TUI readiness, runs native `/fork`, confirms fork output (aborts paste if unconfirmed), and pastes the sanitized prompt via bracketed paste |

## Requirements

- [Superlogical Rex](https://www.superlogical.com/rex/docs/what-is-rex)
- Python **3.9+** (standard library only — zero third-party packages)

## Install

### Single machine (macOS or Linux)

```bash
git clone https://github.com/Graffioh/rex-agent-fork.git ~/rex-agent-fork
~/rex-agent-fork/bin/rex-agent-fork install
```

### Multi-host (Mac Rex app -> remote Linux servers over Tailscale / SSH)

Rex loads keyboard shortcuts (`init.lua`) from your **home server** (your Mac by default), while agent CLIs run on your remote hosts. Install the same one-liner on **both**:

1. **On your Mac:**
   ```bash
   git clone https://github.com/Graffioh/rex-agent-fork.git ~/rex-agent-fork
   ~/rex-agent-fork/bin/rex-agent-fork install
   ```
2. **On each remote Linux host running agents:**
   ```bash
   git clone https://github.com/Graffioh/rex-agent-fork.git ~/rex-agent-fork
   ~/rex-agent-fork/bin/rex-agent-fork install
   ```

When you press `Cmd+C` on a remote pane, your Mac probes `rex hosts` in parallel (caching the last-matched host for ~80ms hits), confirms the remote pane runs a supported agent CLI via `agent_fork_check` before reading the clipboard, and streams the text over stdin (`--args -`) to open the floating prompt and native fork on that host.

## Architecture

- **`bin/rex-agent-fork`**: Single CLI handling `install`, `uninstall`, `status`, plus internal subcommands (`prompt` floating TUI, `route` parallel multi-host router, `hook` `SessionStart` recorder).
- **`lua/rex_agent_fork/init.lua`**: Registers keybindings (`cmd+c`, `alt+shift+f`) and Rex actions (`agent_fork_copy`, `agent_fork`, `agent_fork_check`, `agent_fork_text`). Local agent panes spawn `runner.lua` directly; remote panes invoke `rex-agent-fork route`.
- **`lua/rex_agent_fork/runner.lua`**: Local detached one-shot runner that reads the clipboard (macOS `pbpaste`, Linux `wl-paste`/`xclip`/`xsel`, or `client.perform("pane.paste")` fallback) and runs the floating prompt.
- **`lua/rex_agent_fork/fork.lua` & `detect.lua`**: Process detection (`foreground` -> `ancestors` -> `child`), live PID FD session ID lookup, atomic `mkdir` locking, floating layer management, and split launching.
- **`lua/rex_agent_fork/adapters/`**: Native fork adapters for `claude`, `codex`, and `agy` with C0 control-byte sanitization.

## Command Palette Actions

Available in Rex's Command Palette (`Shift+Cmd+P`):

- `Agent Fork: Copy (or Fork in Agent Panes)` (bound to `cmd+c`)
- `Agent Fork: Open Floating Fork Prompt` (bound to `alt+shift+f`)
- `Agent Fork: Check Whether Pane Runs an Agent CLI`
- `Agent Fork: Open Floating Fork Prompt with Text`

## Configuration

`rex-agent-fork install` creates `~/.config/rex/rex_agent_fork_config.lua`:

```lua
return {
  float_bounds = { 0.18, 0.22, 0.64, 0.46 },
  default_split = "right",      -- "right" or "down"
  split_ratio = 0.5,
  prompt_timeout = 60,
  agy_fork_mode = "slash_fork", -- "slash_fork" (native /fork) or "context"
  copy_keys = { "cmd+c" },      -- set to {} or false to disable intercepting Cmd+C
  copy_delay_ms = 120,
  hotkey = "alt+shift+f",       -- set to false to disable
  agents = {
    claude = true,
    codex = true,
    agy = true,
  },
}
```

After editing, apply changes with `rex config reload`.

## Uninstall

```bash
rex-agent-fork uninstall
```

Removes the `~/.local/bin/rex-agent-fork` symlink/binary, `~/.config/rex/lua/rex_agent_fork`, the managed block in `~/.config/rex/init.lua` (backing it up to `init.lua.bak`), installed agent hooks, and `~/.local/state/rex-agent-fork`. Leaves your `~/.config/rex/rex_agent_fork_config.lua` file intact so custom settings aren't lost.

## Tests

```bash
python3 -m unittest discover -s tests -v
rex do tests/test_lua.lua
```
