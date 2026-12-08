# rex-agent-fork

Highlight text in **Claude Code**, **Codex**, or **agy** inside [Superlogical Rex](https://www.superlogical.com/rex/docs/what-is-rex), then keep the copy or fork the session into a right split.

100% pure Lua + Rex native APIs — zero Python, zero daemons, zero external dependencies.



https://github.com/user-attachments/assets/b88dc520-1a81-40ea-a22b-bc68e9be23e0



## How it works

Everything runs on demand from Rex's own `init.lua`.

Highlight text inside a Rex pane running a supported agent CLI and press **`Cmd+C`** (or **`Alt+Shift+F`** anytime from your current clipboard):

1. Rex copies the selection to your clipboard (`pane.copy`).
2. Rex's **native command-palette popup** (`rex.ui.pick`, inspired by [rex-annotate](https://github.com/alecharmon/rex-annotate)) opens immediately over the terminal with a preview of the copied excerpt:
   - **`Esc`** -> Closes the popup and keeps your clipboard copy only.
   - **Pick a quick prompt** (`Explain this`, `Review this`) -> Natively forks the active agent session into a **new split right pane** with the excerpt and that prompt.
   - **Type any custom prompt + `Enter`** -> Forks into a split right pane with the excerpt plus your instruction.

Outside agent panes (normal shells, `vim`, logs, etc.), **`Cmd+C` behaves identically to normal copy** — zero popups, zero subprocesses, and clipboard text is never sent to non-agent remote panes.

## Supported Agents

| Agent CLI | Session Detection | Native Fork Command |
| --- | --- | --- |
| **Claude Code** (`claude`) | `SessionStart` hook (`~/.claude/settings.json`) + open FD fallback | `claude --resume <id> --fork-session -- "<prompt>"` (fallback `--continue --fork-session`) |
| **Codex CLI** (`codex`) | Live PID open FD lookup (`/proc/<pid>/fd` / `lsof`) + optional `codex_hook=true` | `codex fork -- <id> "<prompt>"` (fallback `codex fork --last`) |
| **Antigravity** (`agy`) | Live PID open FD lookup (`presence/<id>.lock` / `conversations/<id>.db`) + `SessionStart` hook | Opens `agy --resume <id>` in the split, waits for TUI readiness, runs native `/fork`, confirms fork output (aborts paste if unconfirmed), and pastes the sanitized prompt via bracketed paste |

## Install

### Single machine (macOS or Linux)

```sh
git clone https://github.com/Graffioh/rex-agent-fork.git ~/rex-agent-fork
rex do ~/rex-agent-fork/lua/rex_agent_fork/install.lua
```

### Multi-host (Mac Rex app -> remote Linux servers over Tailscale / SSH)

Rex loads keyboard shortcuts (`init.lua`) from your **home server** (your Mac by default), while agent CLIs run on your remote hosts. Run the same two lines on **both**:

1. **On your Mac:**
   ```sh
   git clone https://github.com/Graffioh/rex-agent-fork.git ~/rex-agent-fork
   rex do ~/rex-agent-fork/lua/rex_agent_fork/install.lua
   ```
2. **On each remote Linux host running agents:**
   ```sh
   git clone https://github.com/Graffioh/rex-agent-fork.git ~/rex-agent-fork
   rex do ~/rex-agent-fork/lua/rex_agent_fork/install.lua
   ```

When you press `Cmd+C` on a remote pane, your Mac verifies the remote pane runs a supported agent CLI via `agent_fork_check` (using `ctx.server` directly with `hosts.list` fallback), opens Rex's native `rex.ui.pick` modal locally on your Mac (so pressing `Esc` never sends your clipboard over the network), and only dispatches `agent_fork_execute` over stdin (`--args -`) once you confirm.

## Architecture

- **`lua/rex_agent_fork/init.lua`**: Registers keybindings (`cmd+c`, `alt+shift+f`) and Rex actions (`agent_fork_copy`, `agent_fork`, `agent_fork_check`, `agent_fork_pick`, `agent_fork_execute`).
- **`lua/rex_agent_fork/runner.lua`**: Detached one-shot Lua runner handling local prompts, remote host routing (`ctx.server`), clipboard reads (`pbpaste` / `wl-paste` / `xclip` / `xsel`), and direct fork execution.
- **`lua/rex_agent_fork/fork.lua` & `detect.lua`**: Process detection (`foreground` -> `ancestors` -> `child`), live PID FD session ID lookup, native picker spec/choice helpers, and split launching.
- **`lua/rex_agent_fork/adapters/`**: Native fork adapters for `claude`, `codex`, and `agy` with C0 control-byte sanitization.
- **`lua/rex_agent_fork/hook.lua` & `install.lua`**: Pure-Lua `SessionStart` hook recorder and installer/uninstaller/status script.

## Command Palette Actions

Available in Rex's Command Palette (`Shift+Cmd+P`):

- `Agent Fork: Copy (or Fork in Agent Panes)` (bound to `cmd+c`)
- `Agent Fork: Open Fork Prompt` (bound to `alt+shift+f`)
- `Agent Fork: Show Native Picker`
- `Agent Fork: Check Whether Pane Runs an Agent CLI`
- `Agent Fork: Fork Pane Directly`

## Configuration

The installer creates `~/.config/rex/rex_agent_fork_config.lua`:

```lua
return {
  presets = {
    "Explain this",
    "Review this",
  },
  default_split = "right",      -- "right" or "down"
  split_ratio = 0.5,
  prompt_timeout = 120,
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

Set `presets = {}` to open a plain `rex.ui.input` prompt box with no preset list. After editing, apply changes with `rex config reload`.

## Status & Uninstall

```sh
rex do ~/.config/rex/lua/rex_agent_fork/install.lua action=status
rex do ~/.config/rex/lua/rex_agent_fork/install.lua action=uninstall
```

Uninstall removes `~/.config/rex/lua/rex_agent_fork`, the managed block in `~/.config/rex/init.lua` (backing it up to `init.lua.bak`), installed agent hooks, and `~/.local/state/rex-agent-fork`, while leaving `~/.config/rex/rex_agent_fork_config.lua` intact.

## Tests

```sh
REX_AGENT_FORK_CONFIG=/nonexistent rex do tests/test_lua.lua --json
```
