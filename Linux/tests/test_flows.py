"""Flows persist under AGENTCONTROLLER_FLOW_DIR (XDG override) and return unified {ran, failedAt?, results}."""

from __future__ import annotations

import json
import os
import tempfile
import unittest
from pathlib import Path

from agentcontroller_linux.registry import ToolRegistry
from agentcontroller_linux.tools.flows import _within_budget


class FlowTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmpdir = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmpdir.cleanup)
        os.environ["AGENTCONTROLLER_FLOW_DIR"] = self.tmpdir.name
        self.addCleanup(os.environ.pop, "AGENTCONTROLLER_FLOW_DIR", None)
        self.registry = ToolRegistry()

    def test_save_list_run(self) -> None:
        steps = [{"tool": "check_permissions", "args": {}}]
        saved = self.registry.call("save_flow", {"name": "perm-check", "steps": steps})
        self.assertFalse(saved["isError"])
        payload = json.loads(saved["content"][0]["text"])
        self.assertTrue(payload["saved"])
        self.assertTrue(Path(payload["path"]).is_file())

        listed = self.registry.call("list_flows", {})
        self.assertFalse(listed["isError"])
        names = json.loads(listed["content"][0]["text"])["flows"]
        self.assertIn("perm-check", names)

        ran = self.registry.call("run_saved_flow", {"name": "perm-check", "includeNestedMedia": False})
        self.assertFalse(ran["isError"])
        body = json.loads(ran["content"][0]["text"])
        self.assertEqual(body["ran"], 1)
        self.assertNotIn("failedAt", body)
        self.assertFalse(body["results"][0]["isError"])

    def test_failed_at_reported(self) -> None:
        result = self.registry.call(
            "run_steps",
            {
                "steps": [
                    {"tool": "check_permissions", "args": {}},
                    {"tool": "list_tabs", "args": {}},
                ]
            },
        )
        self.assertFalse(result["isError"])
        body = json.loads(result["content"][0]["text"])
        self.assertEqual(body["ran"], 2)
        self.assertEqual(body["failedAt"], 1)

    def test_recursive_flows_rejected(self) -> None:
        result = self.registry.call(
            "run_steps",
            {"steps": [{"tool": "run_steps", "args": {"steps": []}}]},
        )
        self.assertTrue(result["isError"])
        self.assertIn("Recursive", result["content"][0]["text"])

    def test_missing_flow(self) -> None:
        result = self.registry.call("run_saved_flow", {"name": "no-such-flow"})
        self.assertTrue(result["isError"])
        self.assertIn("Flow not found", result["content"][0]["text"])

    def test_within_budget_caps_many_small_steps(self) -> None:
        entries = [
            {"tool": "snapshot", "isError": False, "result": {"data": "x" * 1500}}
            for _ in range(50)
        ]
        trimmed = _within_budget(entries, budget=20_000)
        total_chars = sum(len(json.dumps(e, separators=(",", ":"))) for e in trimmed)
        self.assertLessEqual(total_chars, 20_000)


if __name__ == "__main__":
    unittest.main()
