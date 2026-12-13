"""Check Dependabot coverage and immutable action references from the repository root."""

import re
from pathlib import Path

import yaml


def require(condition, message):
    if not condition:
        raise SystemExit(f"actions_inventory_complete: {message}")


def check_coverage(actions):
    config = Path(".github/dependabot.yml")
    require(config.exists(), f"missing {config} for workflows and local actions")
    data = yaml.safe_load(config.read_text())
    require(data["version"] == 2, "expected Dependabot version 2")
    expected = {
        "github-actions": {"/", *("/" + str(path.parent) for path in actions)},
        "docker": {"/.clusterfuzzlite", "/oss-fuzz"},
        "nix": {"/", "/scripts/http3_compliance"},
        "pre-commit": {"/"},
    }
    for update in data["updates"]:
        ecosystem = update["package-ecosystem"]
        require(ecosystem in expected, f"unexpected or duplicate ecosystem {ecosystem}")
        directories = update.get("directories", [update.get("directory")])
        required = expected.pop(ecosystem)
        require(set(directories) == required, f"{ecosystem} must cover {sorted(required)}")
        require(update["schedule"]["interval"] == "weekly", f"{ecosystem} must run weekly")
        if "open-pull-requests-limit" in update:
            limit = update["open-pull-requests-limit"]
            require(type(limit) is int and limit > 0,
                    f"{ecosystem} open-pull-requests-limit must be a positive integer")
        require(update["assignees"] == ["Coder-Blue"], f"wrong {ecosystem} assignee")
        require(update["labels"] == ["enhancement"], f"wrong {ecosystem} label")
    require(not expected, f"missing coverage for {sorted(expected)}")


def uses_nodes(node):
    if isinstance(node, yaml.SequenceNode):
        for item in node.value:
            yield from uses_nodes(item)
    if isinstance(node, yaml.MappingNode):
        for key, value in node.value:
            if key.value == "uses":
                yield value
            else:
                yield from uses_nodes(value)


def actions_inventory_complete():
    actions = sorted(Path(".github/actions").rglob("action.y*ml"))
    check_coverage(actions)
    workflows = sorted(Path(".github/workflows").glob("*.y*ml"))
    count = 0
    for path in workflows + actions:
        source = path.read_text()
        for node in uses_nodes(yaml.compose(source)):
            if node.value.startswith("./"):
                continue
            line = node.start_mark.line + 1
            tag = r"v1" if node.value.startswith("google/clusterfuzzlite/") else r"v\d+\.\d+\.\d+"
            require(re.fullmatch(r"[^@\s]+@[0-9a-f]{40}", node.value)
                    and re.search(r"\s+# " + tag + r"$", source.splitlines()[line - 1]),
                    f"{path}:{line} requires a commit SHA and exact release comment")
            count += 1
    print(f"actions_inventory_complete: {count} external uses checked")


if __name__ == "__main__":
    actions_inventory_complete()
