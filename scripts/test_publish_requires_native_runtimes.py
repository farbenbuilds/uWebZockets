"""Ensure release and PR event restrictions cannot silently remove native tests."""

from unittest.mock import patch

import publish_requires_native_runtimes as policy


def test_native_events():
    cases = (
        ("publish", {"workflow_dispatch": ""}),
        ("publish", {"push": {"tags": ["other-*"]}}),
        ("macos", {"pull_request": {"types": ["closed"]}}),
        ("macos", {"pull_request": {"paths": ["docs/**"]}}),
        ("windows", {"pull_request": {"branches": ["other"]}}),
    )
    missed = []
    for name, events in cases:
        workflows = {key: policy.workflow(key) for key in ("publish", "windows", "macos")}
        if name == "publish":
            workflows[name]["on"] = events
        else:
            workflows[name]["on"].update(events)
        with patch.object(policy, "workflow", workflows.__getitem__):
            try:
                policy.publish_requires_native_runtimes()
            except SystemExit as error:
                if not str(error).startswith(f"publish_requires_native_runtimes: {name} "):
                    raise
                continue
        missed.append((name, events))
    if missed:
        raise SystemExit(f"accepted invalid native triggers {missed}")
    print(f"rejected {len(cases)} invalid native triggers")


if __name__ == "__main__":
    test_native_events()
