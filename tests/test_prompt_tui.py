import json
import os
import pty
import select
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
CLI_BIN = REPO_ROOT / "bin" / "rex-agent-fork"


class TestPromptTUI(unittest.TestCase):
    def drain(self, master: int) -> None:
        while select.select([master], [], [], 0.01)[0]:
            try:
                if not os.read(master, 4096):
                    break
            except OSError:
                break

    def run_in_pty(self, req: dict, keystrokes: list[tuple[float, bytes]]) -> dict:
        with tempfile.TemporaryDirectory() as tmp:
            req_path = Path(tmp) / "req.json"
            res_path = Path(tmp) / "res.json"
            req_path.write_text(json.dumps(req), encoding="utf-8")

            master, slave = pty.openpty()
            proc = subprocess.Popen(
                ["python3", str(CLI_BIN), "prompt", "--request", str(req_path), "--result", str(res_path)],
                stdin=slave,
                stdout=slave,
                stderr=slave,
                close_fds=True,
            )
            os.close(slave)

            try:
                time.sleep(0.15)
                self.drain(master)
                for delay, data in keystrokes:
                    os.write(master, data)
                    time.sleep(delay)
                    self.drain(master)
                deadline = time.time() + 3.0
                while proc.poll() is None and time.time() < deadline:
                    self.drain(master)
                    time.sleep(0.02)
                proc.wait(timeout=1)
            finally:
                try:
                    os.close(master)
                except OSError:
                    pass

            self.assertEqual(proc.returncode, 0)
            self.assertTrue(res_path.exists(), "result json was not written")
            return json.loads(res_path.read_text(encoding="utf-8"))

    def test_esc_cancels_to_copy_only(self):
        res = self.run_in_pty(
            {"agent": "claude", "agent_name": "Claude Code", "excerpt": "boom", "default_split": "right"},
            [(0.1, b"\x1b")],
        )
        self.assertEqual(res["action"], "copy_only")

    def test_kitty_ctrl_c_cancels(self):
        res = self.run_in_pty(
            {"agent": "claude", "agent_name": "Claude Code", "excerpt": "boom", "default_split": "right"},
            [(0.1, b"\x1b[99;5u")],  # Kitty CSI-u Ctrl+C
        )
        self.assertEqual(res["action"], "copy_only")

    def test_empty_enter_forks_right_immediately(self):
        res = self.run_in_pty(
            {"agent": "codex", "agent_name": "Codex", "excerpt": "stack trace", "default_split": "right"},
            [(0.1, b"\r")],
        )
        self.assertEqual(
            res,
            {"action": "fork", "split_dir": "right", "instruction": "", "excerpt": "stack trace"},
        )

    def test_multiline_kitty_keys_toggle_split_and_paste(self):
        res = self.run_in_pty(
            {"agent": "agy", "agent_name": "Antigravity", "excerpt": "line1\nline2", "default_split": "right"},
            [
                (0.05, b"\t"),                          # toggle right -> down
                (0.05, b"fix bug typo"),                # type text
                (0.05, b"\x1b[119;5u"),                 # Kitty Ctrl+W -> delete "typo"
                (0.05, b"\x1b[106;5u"),                 # Kitty Ctrl+J -> newline
                (0.05, b"\x1b[200~add tests\x1b[201~"), # bracketed paste
                (0.05, b"\x1b[13;2u"),                  # Kitty Shift+Enter -> newline
                (0.05, b"keep it small"),
                (0.1, b"\r"),                           # Enter -> submit
            ],
        )
        self.assertEqual(res["action"], "fork")
        self.assertEqual(res["split_dir"], "down")
        self.assertEqual(res["instruction"], "fix bug \nadd tests\nkeep it small")

    def test_read_paste_captures_clipboard_into_excerpt(self):
        with tempfile.TemporaryDirectory() as tmp:
            req_path = Path(tmp) / "req.json"
            res_path = Path(tmp) / "res.json"
            ready_path = Path(tmp) / "ready"
            req_path.write_text(
                json.dumps(
                    {"agent": "claude", "agent_name": "Claude Code", "excerpt": "", "default_split": "right"}
                ),
                encoding="utf-8",
            )
            master, slave = pty.openpty()
            proc = subprocess.Popen(
                [
                    "python3",
                    str(CLI_BIN),
                    "prompt",
                    "--request",
                    str(req_path),
                    "--result",
                    str(res_path),
                    "--read-paste",
                    "--ready",
                    str(ready_path),
                ],
                stdin=slave,
                stdout=slave,
                stderr=slave,
                close_fds=True,
            )
            os.close(slave)
            try:
                for _ in range(40):
                    self.drain(master)
                    if ready_path.exists():
                        break
                    time.sleep(0.05)
                self.assertTrue(ready_path.exists(), "ready marker not written")
                os.write(master, b"\x1b[200~copied from desktop\nline 2\x1b[201~")
                time.sleep(0.1)
                self.drain(master)
                os.write(master, b"explain this\r")
                deadline = time.time() + 3.0
                while proc.poll() is None and time.time() < deadline:
                    self.drain(master)
                    time.sleep(0.02)
                proc.wait(timeout=1)
            finally:
                try:
                    os.close(master)
                except OSError:
                    pass
            res = json.loads(res_path.read_text(encoding="utf-8"))
            self.assertEqual(res["action"], "fork")
            self.assertEqual(res["split_dir"], "right")
            self.assertEqual(res["excerpt"], "copied from desktop\nline 2")
            self.assertEqual(res["instruction"], "explain this")


if __name__ == "__main__":
    unittest.main()
