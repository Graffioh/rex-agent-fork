import json
import os
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
CLI_BIN = REPO_ROOT / "bin" / "rex-agent-fork"


class TestInstaller(unittest.TestCase):
    def run_cli(self, args: list[str], home_dir: Path):
        env = os.environ.copy()
        for key in list(env.keys()):
            if key.startswith("REX_AGENT_FORK_"):
                env.pop(key, None)
        env["HOME"] = str(home_dir)
        env["XDG_CONFIG_HOME"] = str(home_dir / ".config")
        env["XDG_STATE_HOME"] = str(home_dir / ".local" / "state")
        return subprocess.run(
            ["python3", str(CLI_BIN), *args],
            text=True,
            capture_output=True,
            env=env,
            check=False,
        )

    def test_install_preserves_symlinks_modes_and_uninstall_cleans_up(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)

            init_lua = home / ".config" / "rex" / "init.lua"
            init_lua.parent.mkdir(parents=True, exist_ok=True)
            init_lua.write_text('rex.bind("cmd+e", "pane.zoom")\n', encoding="utf-8")

            # Seed ~/.claude/settings.json as a symlink with 0600 permissions.
            dotfiles = home / "dotfiles"
            dotfiles.mkdir()
            real_claude = dotfiles / "claude_settings.json"
            real_claude.write_text(
                json.dumps(
                    {
                        "theme": "dark",
                        "hooks": {
                            "SessionStart": [
                                {"hooks": [{"type": "command", "command": "echo existing"}]}
                            ]
                        },
                    }
                ),
                encoding="utf-8",
            )
            os.chmod(real_claude, 0o600)
            claude_cfg = home / ".claude" / "settings.json"
            claude_cfg.parent.mkdir(parents=True, exist_ok=True)
            os.symlink(real_claude, claude_cfg)

            agy_hooks = home / ".gemini" / "config" / "hooks.json"
            agy_hooks.parent.mkdir(parents=True, exist_ok=True)
            agy_hooks.write_text(
                json.dumps({"other-hook": {"enabled": True, "SessionStart": []}}),
                encoding="utf-8",
            )

            # First & second install (idempotent)
            r1 = self.run_cli(["install", "--no-reload", "--all-hooks"], home)
            self.assertEqual(r1.returncode, 0, msg=r1.stderr)
            r2 = self.run_cli(["install", "--no-reload", "--all-hooks"], home)
            self.assertEqual(r2.returncode, 0, msg=r2.stderr)

            # Single installed CLI binary
            self.assertTrue((home / ".local" / "bin" / "rex-agent-fork").exists())

            # Symlink & 0600 mode preserved on Claude settings
            self.assertTrue(claude_cfg.is_symlink())
            self.assertEqual(stat.S_IMODE(real_claude.stat().st_mode), 0o600)

            init_text = init_lua.read_text(encoding="utf-8")
            self.assertIn('rex.bind("cmd+e", "pane.zoom")', init_text)
            self.assertEqual(init_text.count("-- >>> rex-agent-fork >>>"), 1)
            self.assertIn("cli_bin =", init_text)

            claude_data = json.loads(real_claude.read_text(encoding="utf-8"))
            self.assertEqual(claude_data["theme"], "dark")
            self.assertEqual(len(claude_data["hooks"]["SessionStart"]), 2)

            agy_data = json.loads(agy_hooks.read_text(encoding="utf-8"))
            self.assertIn("other-hook", agy_data)
            self.assertIn("rex-agent-fork", agy_data)

            # Create a state file to verify uninstall removes state dir.
            sdir = home / ".local" / "state" / "rex-agent-fork"
            sdir.mkdir(parents=True, exist_ok=True)
            (sdir / "last_host").write_text("remote-box\n", encoding="utf-8")

            ru = self.run_cli(["uninstall", "--no-reload"], home)
            self.assertEqual(ru.returncode, 0, msg=ru.stderr)

            self.assertEqual(init_lua.read_text(encoding="utf-8"), 'rex.bind("cmd+e", "pane.zoom")\n')
            self.assertFalse(sdir.exists())
            claude_after = json.loads(real_claude.read_text(encoding="utf-8"))
            self.assertEqual(len(claude_after["hooks"]["SessionStart"]), 1)
            self.assertEqual(
                claude_after["hooks"]["SessionStart"][0]["hooks"][0]["command"], "echo existing"
            )
            agy_after = json.loads(agy_hooks.read_text(encoding="utf-8"))
            self.assertIn("other-hook", agy_after)
            self.assertNotIn("rex-agent-fork", agy_after)

    def test_refuses_corrupt_init_lua_without_end_marker(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            init_lua = home / ".config" / "rex" / "init.lua"
            init_lua.parent.mkdir(parents=True, exist_ok=True)
            original = '-- >>> rex-agent-fork >>>\nrex.bind("cmd+k", "pane.clear")\n'
            init_lua.write_text(original, encoding="utf-8")

            res = self.run_cli(["install", "--no-reload"], home)
            self.assertNotEqual(res.returncode, 0)
            self.assertEqual(init_lua.read_text(encoding="utf-8"), original)


if __name__ == "__main__":
    unittest.main()
