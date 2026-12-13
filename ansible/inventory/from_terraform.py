#!/usr/bin/env python3
"""Build ansible/inventories/aws/hosts.yml from terraform output.

The script does not create infrastructure and does not call terraform apply.
It reads only `terraform output -json` from a selected environment and writes
the Ansible inventory with the source/replica/client groups.

New terraform environments (terraform/envs/<env>) already emit an Ansible
inventory in `ansible_hosts_yml` / `ansible_inventory`; the script uses it as
is. The legacy `hosts`/`nodes` output shape of the old main.tf is converted
too, so the same command works with both trees.

Examples:
    ansible/inventory/from_terraform.py --env arm-article
    ansible/inventory/from_terraform.py --env fast-x86 --workspace htap-cdc2
    ansible/inventory/from_terraform.py --env arm-article --stdout
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
import tempfile
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parents[2]
REQUIRED_GROUPS = ("source", "replica", "client")


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Generate the AWS Ansible inventory from terraform output.",
        formatter_class=argparse.ArgumentDefaultsHelpFormatter,
    )
    parser.add_argument("--env", default="arm-article",
                        help="terraform environment under terraform/envs/")
    parser.add_argument("--tf-dir", type=Path, default=None,
                        help="terraform directory; overrides --env")
    parser.add_argument("--workspace", default=os.environ.get("TF_WORKSPACE"),
                        help="terraform workspace (sets TF_WORKSPACE)")
    parser.add_argument("--output", type=Path, default=None,
                        help="inventory path (default: ansible/inventories/aws/hosts.yml)")
    parser.add_argument("--stdout", action="store_true",
                        help="print the inventory instead of writing a file")
    parser.add_argument("--ansible-user", default=None,
                        help="override ansible_user in all.vars")
    parser.add_argument("--terraform", default=os.environ.get("TERRAFORM", "terraform"),
                        help="terraform binary")
    parser.add_argument("--allow-missing-groups", action="store_true",
                        help="do not fail when source/replica/client are incomplete")
    return parser


def terraform_outputs(tf_dir: Path, workspace: str | None, terraform: str) -> dict[str, Any]:
    if not tf_dir.is_dir():
        raise SystemExit(f"terraform directory not found: {tf_dir}")
    env = os.environ.copy()
    if workspace:
        env["TF_WORKSPACE"] = workspace
    try:
        proc = __import__("subprocess").run(
            [terraform, f"-chdir={tf_dir}", "output", "-json"],
            capture_output=True, text=True, env=env, check=False,
        )
    except FileNotFoundError as exc:
        raise SystemExit(f"terraform binary not found: {terraform}") from exc
    if proc.returncode != 0:
        raise SystemExit(
            "terraform output failed; run `terraform init` and select the "
            f"workspace first.\n{proc.stderr.strip()}"
        )
    try:
        return json.loads(proc.stdout)
    except json.JSONDecodeError as exc:
        raise SystemExit(f"terraform returned invalid JSON: {exc}") from exc


def value_of(outputs: dict[str, Any], name: str) -> Any:
    item = outputs.get(name)
    if isinstance(item, dict) and "value" in item:
        return item["value"]
    return None


def scalar(value: Any) -> str:
    if value is None:
        return "null"
    if value is True:
        return "true"
    if value is False:
        return "false"
    if isinstance(value, (int, float)):
        return str(value)
    text = str(value)
    if text == "":
        return '\"\"'
    if re.fullmatch(r"[A-Za-z0-9_./:@%+=,~-]+", text):
        lowered = text.lower()
        if lowered not in {"yes", "no", "on", "off", "true", "false", "null", "~"}:
            return text
    return json.dumps(text, ensure_ascii=False)


def key_scalar(value: Any) -> str:
    text = str(value)
    if re.fullmatch(r"[A-Za-z0-9_.-]+", text):
        return text
    return json.dumps(text, ensure_ascii=False)


def emit(value: Any, indent: int = 0) -> list[str]:
    pad = "  " * indent
    if isinstance(value, dict):
        if not value:
            return [pad + "{}"]
        lines: list[str] = []
        for key, item in value.items():
            label = pad + key_scalar(key) + ":"
            if isinstance(item, dict) and item:
                lines.append(label)
                lines.extend(emit(item, indent + 1))
            elif isinstance(item, list) and item:
                lines.append(label)
                lines.extend(emit(item, indent + 1))
            elif isinstance(item, dict):
                lines.append(label + " {}")
            elif isinstance(item, list):
                lines.append(label + " []")
            else:
                lines.append(label + " " + scalar(item))
        return lines
    if isinstance(value, list):
        if not value:
            return [pad + "[]"]
        lines = []
        for item in value:
            if isinstance(item, dict) and item:
                sub = emit(item, indent + 1)
                lines.append(pad + "- " + sub[0].lstrip())
                lines.extend(sub[1:])
            elif isinstance(item, list):
                lines.append(pad + "-")
                lines.extend(emit(item, indent + 1))
            else:
                lines.append(pad + "- " + scalar(item))
        return lines
    return [pad + scalar(value)]


def from_inventory_object(inventory: dict[str, Any]) -> tuple[str, dict[str, Any]]:
    inventory = dict(inventory)
    all_block = inventory.setdefault("all", {})
    if not isinstance(all_block, dict):
        raise SystemExit("ansible_inventory.all is not a mapping")
    return ("\n".join(emit(inventory)) + "\n", inventory)


def from_nodes(nodes: dict[str, Any], ansible_user: str | None) -> tuple[str, dict[str, Any]]:
    if not isinstance(nodes, dict) or not nodes:
        raise SystemExit("terraform output has no nodes to convert")
    children: dict[str, Any] = {}
    for key, node in nodes.items():
        if not isinstance(node, dict):
            raise SystemExit(f"node {key!r} is not a mapping")
        role = str(node.get("role") or "client")
        address = node.get("public_ip") or node.get("private_ip")
        if not address:
            raise SystemExit(f"node {key!r} has neither public_ip nor private_ip")
        host: dict[str, Any] = {"ansible_host": address}
        if node.get("private_ip"):
            host["private_ip"] = node["private_ip"]
        if node.get("instance_id") or node.get("id"):
            host["instance_id"] = node.get("instance_id") or node.get("id")
        host["role"] = role
        children.setdefault(role, {"hosts": {}})["hosts"][str(key)] = host
    vars_block: dict[str, Any] = {}
    if ansible_user:
        vars_block["ansible_user"] = ansible_user
    inventory = {"all": {"children": children}}
    if vars_block:
        inventory["all"]["vars"] = vars_block
    return ("\n".join(emit(inventory)) + "\n", inventory)


def groups_in(inventory: dict[str, Any]) -> dict[str, Any]:
    all_block = inventory.get("all", {})
    children = all_block.get("children", {}) if isinstance(all_block, dict) else {}
    return children if isinstance(children, dict) else {}


def main() -> int:
    args = build_parser().parse_args()
    if args.tf_dir is None:
        tf_dir = REPO_ROOT / "terraform" / "envs" / args.env
    else:
        tf_dir = args.tf_dir.expanduser().resolve()
    outputs = terraform_outputs(tf_dir, args.workspace, args.terraform)

    raw_yaml = value_of(outputs, "ansible_hosts_yml")
    inventory_obj = value_of(outputs, "ansible_inventory")
    nodes = value_of(outputs, "nodes")
    legacy_hosts = value_of(outputs, "hosts")

    if isinstance(raw_yaml, str) and raw_yaml.strip():
        yaml_text = raw_yaml if raw_yaml.endswith("\n") else raw_yaml + "\n"
        inventory = {}
        for group in REQUIRED_GROUPS:
            if not re.search(rf"^\s+{group}:\s*$", yaml_text, re.MULTILINE):
                if not args.allow_missing_groups:
                    raise SystemExit(
                        f"inventory from terraform has no {group!r} group; "
                        "check the roles in terraform/envs/<env>/terraform.tfvars"
                    )
        source = "ansible_hosts_yml"
    else:
        if isinstance(inventory_obj, dict) and inventory_obj:
            yaml_text, inventory = from_inventory_object(inventory_obj)
            source = "ansible_inventory"
        elif isinstance(nodes, dict) and nodes:
            yaml_text, inventory = from_nodes(nodes, args.ansible_user or "ubuntu")
            source = "nodes"
        elif isinstance(legacy_hosts, dict) and legacy_hosts:
            yaml_text, inventory = from_nodes(legacy_hosts, args.ansible_user or "ubuntu")
            source = "hosts"
        else:
            raise SystemExit(
                "terraform output contains none of ansible_hosts_yml, "
                "ansible_inventory, nodes or hosts"
            )

    header = (
        "# Generated by ansible/inventory/from_terraform.py from "
        f"`terraform output` in {tf_dir.name}.\n"
        "# Do not edit; do not commit (ansible/inventories/aws/hosts.yml is ignored).\n"
    )
    rendered = header + yaml_text

    if args.stdout:
        sys.stdout.write(rendered)
        return 0

    output = args.output or (REPO_ROOT / "ansible" / "inventories" / "aws" / "hosts.yml")
    output = output.expanduser()
    output.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=output.name + ".", dir=str(output.parent))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(rendered)
        os.chmod(tmp_name, 0o644)
        os.replace(tmp_name, output)
    finally:
        if os.path.exists(tmp_name):
            os.unlink(tmp_name)

    groups = groups_in(inventory)
    summary = ", ".join(f"{name}={len(value.get('hosts', {}))}" for name, value in groups.items())
    print(f"wrote {output} (source: {source}; {summary or 'groups checked textually'})")
    print("next: ansible-playbook -i " + str(output) + " ansible/playbooks/site.yml --check")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
