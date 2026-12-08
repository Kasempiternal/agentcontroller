"""Registry contract: exact schema, name, and annotation parity with contracts/desktop-tools.json."""

from __future__ import annotations

import json
from pathlib import Path
import unittest

from agentcontroller_linux.registry import DESTRUCTIVE_TOOLS, READ_ONLY_TOOLS, ToolRegistry

CONTRACT_PATH = Path(__file__).resolve().parents[2] / "contracts" / "desktop-tools.json"


class RegistryTests(unittest.TestCase):
    def setUp(self) -> None:
        self.registry = ToolRegistry()
        self.contract = json.loads(CONTRACT_PATH.read_text(encoding="utf-8"))

    def test_fifty_two_v4_names(self) -> None:
        names = self.registry.names()
        expected = {tool["name"] for tool in self.contract["tools"]}
        self.assertEqual(len(names), 52)
        self.assertEqual(names, expected)
        self.assertNotIn("describe_screen", names)
        self.assertNotIn("drag_drop", names)
        self.assertIn("list_tabs", names)
        self.assertIn("close_tab", names)

    def test_annotations_match_contract(self) -> None:
        self.assertEqual(READ_ONLY_TOOLS, frozenset(self.contract["annotations"]["readOnlyTools"]))
        self.assertEqual(DESTRUCTIVE_TOOLS, frozenset(self.contract["annotations"]["destructiveTools"]))
        listed = {tool["name"]: tool["annotations"] for tool in self.registry.list_tools()}
        for spec in self.contract["tools"]:
            self.assertEqual(listed[spec["name"]], spec["annotations"], msg=spec["name"])

    def test_input_schemas_match_contract(self) -> None:
        listed = {tool["name"]: tool["inputSchema"] for tool in self.registry.list_tools()}
        for spec in self.contract["tools"]:
            name = spec["name"]
            actual = listed[name]
            expected = spec["inputSchema"]
            self.assertEqual(
                sorted(actual.get("required", [])),
                sorted(expected.get("required", [])),
                msg=f"{name} required mismatch",
            )
            actual_props = actual.get("properties", {})
            expected_props = expected.get("properties", {})
            self.assertEqual(
                set(actual_props.keys()),
                set(expected_props.keys()),
                msg=f"{name} properties mismatch",
            )
            for prop_name, expected_prop in expected_props.items():
                self.assertEqual(
                    actual_props[prop_name].get("type"),
                    expected_prop.get("type"),
                    msg=f"{name}.{prop_name} type mismatch",
                )


if __name__ == "__main__":
    unittest.main()
