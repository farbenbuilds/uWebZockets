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


def test_native_commands():
    suite = "zig build test --summary all"
    windows = f"{suite} --test-timeout 120s"
    cases = (
        ("windows", {"run": suite}),
        ("windows", {"run": f"{suite} --test-timeout 121s"}),
        ("windows", {"run": f"{windows} -Dtest-filter=smoke"}),
        ("windows", {"run": windows, "if": "false"}),
        ("windows", {"run": windows, "continue-on-error": "true"}),
        ("windows", {"run": "zig build test-compile --summary all"}),
        ("macos", {"run": windows}),
        ("macos", {"run": f"{suite} -Dtest-filter=smoke"}),
    )
    missed = []
    for name, step in cases:
        workflows = {key: policy.workflow(key) for key in ("publish", "windows", "macos")}
        workflows[name]["jobs"]["runtime_tests"]["steps"] = [step]
        with patch.object(policy, "workflow", workflows.__getitem__):
            try:
                policy.publish_requires_native_runtimes()
            except SystemExit as error:
                if str(error) != f"publish_requires_native_runtimes: {name} must run the full test suite":
                    raise
                continue
        missed.append((name, step))
    if missed:
        raise SystemExit(f"accepted invalid native commands {missed}")
    print(f"rejected {len(cases)} invalid native commands")


if __name__ == "__main__":
    test_native_events()
    test_native_commands()
    policy.publish_requires_native_runtimes()
