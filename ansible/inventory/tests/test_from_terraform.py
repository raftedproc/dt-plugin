#!/usr/bin/env python3
"""Tests for ansible/inventory/from_terraform.py.

The AWS inventory is generated from `terraform output ansible_hosts_yml`, and
`yamlencode` quotes every key ("source":). These tests pin the quoted form that
used to fail, the textual fallback (an interpreter without PyYAML) and the
legacy `nodes` output.

Run from the repository root:

    python3 -B -m unittest discover -s ansible/inventory/tests -v

The PyYAML-only assertions are skipped when the interpreter has no yaml module;
the fallback tests run everywhere.
"""

from __future__ import annotations

import importlib.util
import json
import shlex
import subprocess
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path
from unittest import mock

SCRIPT = Path(__file__).resolve().parents[1] / "from_terraform.py"


def load_module():
    spec = importlib.util.spec_from_file_location("from_terraform", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    spec.loader.exec_module(module)
    return module


MODULE = load_module()
HAS_YAML = MODULE.yaml is not None

# What `terraform output -json` holds for yamlencode(local.ansible_inventory):
# every key is quoted (reproduced with terraform console).
QUOTED_INVENTORY = textwrap.dedent(
    """\
    "all":
      "children":
        "client":
          "hosts":
            "cli":
              "ansible_host": "203.0.113.10"
        "replica":
          "hosts":
            "rep":
              "ansible_host": "203.0.113.11"
        "source":
          "hosts":
            "src":
              "ansible_host": "203.0.113.12"
    """
)

# The same inventory without quotes: a hand-written / legacy file.
PLAIN_INVENTORY = textwrap.dedent(
    """\
    all:
      children:
        client:
          hosts:
            cli:
              ansible_host: 203.0.113.10
        replica:
          hosts:
            rep:
              ansible_host: 203.0.113.11
        source:
          hosts:
            src:
              ansible_host: 203.0.113.12
    """
)

# A partial environment (terraform/envs/build, one-node): only one group.
PARTIAL_INVENTORY = textwrap.dedent(
    """\
    "all":
      "children":
        "source":
          "hosts":
            "src":
              "ansible_host": "203.0.113.12"
    """
)

# A host called like a missing group: the parsed check must not accept it.
HOST_NAMED_LIKE_A_GROUP = textwrap.dedent(
    """\
    "all":
      "children":
        "client":
          "hosts":
            "source":
              "ansible_host": "203.0.113.10"
    """
)


class GenerateInventoryTest(unittest.TestCase):
    """Run the real script against a fake terraform that returns fixed JSON."""

    def run_generator(self, outputs, *extra):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        (root / "tf").mkdir()
        payload = root / "outputs.json"
        payload.write_text(json.dumps(outputs), encoding="utf-8")
        fake = root / "terraform"
        fake.write_text("#!/bin/sh\ncat " + shlex.quote(str(payload)) + "\n", encoding="utf-8")
        fake.chmod(0o755)
        out = root / "hosts.yml"
        proc = subprocess.run(
            [sys.executable, "-B", str(SCRIPT),
             "--tf-dir", str(root / "tf"),
             "--terraform", str(fake),
             "--output", str(out),
             *extra],
            capture_output=True,
            text=True,
            check=False,
        )
        return proc, out

    def test_quoted_yaml_output_is_accepted(self):
        proc, out = self.run_generator({"ansible_hosts_yml": {"value": QUOTED_INVENTORY}})
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertTrue(out.exists(), "the inventory was not written")
        self.assertIn("source: ansible_hosts_yml", proc.stdout)
        # The terraform output is copied as is, quotes included.
        self.assertIn('"source":', out.read_text(encoding="utf-8"))

    @unittest.skipUnless(HAS_YAML, "PyYAML is not installed for this interpreter")
    def test_written_inventory_parses_back(self):
        proc, out = self.run_generator({"ansible_hosts_yml": {"value": QUOTED_INVENTORY}})
        self.assertEqual(proc.returncode, 0, proc.stderr)
        parsed = MODULE.yaml.safe_load(out.read_text(encoding="utf-8"))
        self.assertEqual(sorted(parsed["all"]["children"]), ["client", "replica", "source"])
        self.assertEqual(
            parsed["all"]["children"]["source"]["hosts"]["src"]["ansible_host"],
            "203.0.113.12",
        )

    def test_plain_yaml_output_is_still_accepted(self):
        proc, _out = self.run_generator({"ansible_hosts_yml": {"value": PLAIN_INVENTORY}})
        self.assertEqual(proc.returncode, 0, proc.stderr)

    def test_missing_groups_fail_with_a_usable_message(self):
        proc, out = self.run_generator({"ansible_hosts_yml": {"value": PARTIAL_INVENTORY}})
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("replica", proc.stderr)
        self.assertIn("client", proc.stderr)
        self.assertIn("--allow-missing-groups", proc.stderr)
        if HAS_YAML:
            self.assertIn("found: source", proc.stderr)
        self.assertFalse(out.exists(), "a broken inventory must not be written")

    def test_allow_missing_groups_keeps_partial_environments(self):
        proc, out = self.run_generator(
            {"ansible_hosts_yml": {"value": PARTIAL_INVENTORY}}, "--allow-missing-groups")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertTrue(out.exists())

    def test_nodes_output_is_still_converted(self):
        outputs = {"nodes": {"value": {
            "src": {"role": "source", "public_ip": "198.51.100.12", "private_ip": "203.0.113.12"},
        }}}
        proc, out = self.run_generator(outputs)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        text = out.read_text(encoding="utf-8")
        self.assertIn("source:", text)
        self.assertIn("ansible_host: 198.51.100.12", text)


class GroupCheckTest(unittest.TestCase):
    """The textual fallback must accept terraform's quoted keys."""

    def test_textual_fallback_accepts_quoted_keys(self):
        self.assertEqual(MODULE.missing_groups(QUOTED_INVENTORY, {}), [])

    def test_textual_fallback_accepts_plain_keys(self):
        self.assertEqual(MODULE.missing_groups(PLAIN_INVENTORY, {}), [])

    def test_textual_fallback_reports_missing_groups(self):
        self.assertEqual(sorted(MODULE.missing_groups(PARTIAL_INVENTORY, {})), ["client", "replica"])

    def test_fallback_is_used_without_pyyaml(self):
        with mock.patch.object(MODULE, "yaml", None):
            self.assertEqual(MODULE.parse_inventory(QUOTED_INVENTORY), {})
            self.assertEqual(MODULE.missing_groups(QUOTED_INVENTORY, {}), [])

    @unittest.skipUnless(HAS_YAML, "PyYAML is not installed for this interpreter")
    def test_parsed_check_does_not_mistake_a_host_for_a_group(self):
        inventory = MODULE.parse_inventory(HOST_NAMED_LIKE_A_GROUP)
        self.assertEqual(sorted(MODULE.missing_groups(HOST_NAMED_LIKE_A_GROUP, inventory)),
                         ["replica", "source"])

    def test_non_yaml_output_falls_back_to_text(self):
        # Invalid YAML: parse_inventory gives up and the text check decides.
        self.assertEqual(MODULE.parse_inventory("not: [valid"), {})
        self.assertEqual(sorted(MODULE.missing_groups("not: [valid", {})),
                         ["client", "replica", "source"])


if __name__ == "__main__":
    unittest.main()
