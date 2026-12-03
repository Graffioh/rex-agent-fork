import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
CLI_BIN = REPO_ROOT / "bin" / "rex-agent-fork"


class TestHook(unittest.TestCase):
    def run_hook(self, agent: str, stdin_data: str, env_extra: dict[str, str]):
        env = os.environ.copy()
        for key in list(env.keys()):
            if key.startswith(("REX_", "ANTIGRAVITY_", "CLAUDE", "CODEX")):
                env.pop(key, None)
        env.update(env_extra)
        return subprocess.run(
            ["python3", str(CLI_BIN), "hook", agent],
            input=stdin_data,
            text=True,
            capture_output=True,
            env=env,
            check=False,
        )

    def test_noop_outside_rex(self):
        with tempfile.TemporaryDirectory() as tmp:
            res = self.run_hook(
                "claude",
                json.dumps({"session_id": "abc-123", "cwd": "/work/app"}),
                {"REX_AGENT_FORK_STATE_DIR": tmp},
            )
            self.assertEqual(res.returncode, 0)
            self.assertEqual(res.stdout, "")
            self.assertFalse((Path(tmp) / "blocks").exists())

    def test_records_claude_and_agy_separately_in_same_block(self):
        with tempfile.TemporaryDirectory() as tmp:
            block = "block:01a23bb1-a067-7e60-8f07-52d2904d1452"
            r_agy = self.run_hook(
                "agy",
                json.dumps(
                    {
                        "conversationId": "conv-999",
                        "workspacePaths": ["/work/project"],
                        "transcriptPath": "/tmp/conv-999/transcript.jsonl",
                    }
                ),
                {"REX_BLOCK": block, "REX_AGENT_FORK_STATE_DIR": tmp},
            )
            self.assertEqual(r_agy.returncode, 0)
            self.assertEqual(r_agy.stdout, "")

            # A nested `claude -p` tool call in the same Rex block must not clobber agy's record.
            r_claude = self.run_hook(
                "claude",
                json.dumps(
                    {
                        "hook_event_name": "SessionStart",
                        "session_id": "claude-sess-42",
                        "cwd": "/work/project",
                        "transcript_path": "/tmp/claude/t.jsonl",
                    }
                ),
                {"REX_BLOCK": block, "REX_AGENT_FORK_STATE_DIR": tmp},
            )
            self.assertEqual(r_claude.returncode, 0)
            self.assertEqual(r_claude.stdout, "")

            agy_rec = json.loads(
                (Path(tmp) / "blocks" / "block_01a23bb1-a067-7e60-8f07-52d2904d1452__agy.json").read_text(
                    encoding="utf-8"
                )
            )
            claude_rec = json.loads(
                (Path(tmp) / "blocks" / "block_01a23bb1-a067-7e60-8f07-52d2904d1452__claude.json").read_text(
                    encoding="utf-8"
                )
            )
            self.assertEqual(agy_rec["session_id"], "conv-999")
            self.assertEqual(claude_rec["session_id"], "claude-sess-42")

    def test_records_codex_session(self):
        with tempfile.TemporaryDirectory() as tmp:
            res = self.run_hook(
                "codex",
                json.dumps({"session_id": "codex-uuid-1", "cwd": "/work/project"}),
                {"REX_BLOCK": "block:codex-1", "REX_AGENT_FORK_STATE_DIR": tmp},
            )
            self.assertEqual(res.returncode, 0)
            rec = json.loads(
                (Path(tmp) / "blocks" / "block_codex-1__codex.json").read_text(encoding="utf-8")
            )
            self.assertEqual(rec["agent"], "codex")
            self.assertEqual(rec["session_id"], "codex-uuid-1")


if __name__ == "__main__":
    unittest.main()
